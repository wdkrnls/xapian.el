;;; man-search.el --- Xapian search over man pages  -*- lexical-binding: t; -*-

;; Version: 0.1
;; Package-Requires: ((emacs "31.1") (xapian "0.3"))
;; Keywords: man, search, hypermedia

;;; Commentary:

;; A Xapian index over the man pages installed on this system, built the
;; way the Guile `man-index.scm' builds its own: each page is rendered
;; once with `man --nh -Tutf8 -l' at a fixed width, its section headings
;; are found, and the body of each section is indexed under a prefix
;; named after that section.  So `description:' searches within
;; DESCRIPTION sections, `synopsis:' within SYNOPSIS, and a bare word
;; searches the whole page.
;;
;; Two prefixes come from the page's structure rather than its text:
;;
;;   has:      pages containing a given section, e.g. `has:see_also'
;;   section:  pages from a given manual section, e.g. `section:3'
;;
;; Every offset the index records is an offset into the page as rendered
;; at `man-search-width', which is why the width is fixed and why
;; changing it means reindexing.
;;
;;   M-x man-search-reindex   build the index from scratch
;;   M-x man-search-update    re-read only the pages that changed
;;   M-x man-search           search it
;;   M-x man-search-inspect   explain why a page does or does not match
;;
;; Searching puts results in a `tabulated-list-mode' buffer showing the
;; page, its path, its score and a snippet of the matched text.  `RET'
;; on a result opens the page at the match, and `g' runs the search
;; again.
;;
;; Which pages are indexed is `man-search-languages': by default only
;; the untranslated ones, `all' for every translation, or a language tag
;; such as "de" for that language as well.  This is the Guile script's
;; --lang argument.
;;
;; Reading every page means running `man' once per page, which is the
;; slow part of a reindex.  `man-search-update' avoids it for pages whose
;; size and modification time have not changed.  A page that cannot be
;; read is reported rather than skipped silently, and is left out of the
;; manifest so a later update tries it again.

;;; Code:

(require 'xapian)
(require 'tabulated-list)
(require 'seq)
(require 'shell)
(require 'subr-x)

(defgroup man-search nil
  "Search man pages."
  :group 'docs
  :prefix "man-search-")

(defcustom man-search-database-directory
  (expand-file-name "man-search" user-emacs-directory)
  "Directory holding the Xapian index of man pages."
  :type 'directory)

(defcustom man-search-width 80
  "Width man pages are rendered at before being indexed.

Every offset in the index is an offset into text rendered at this
width, so changing it invalidates the index."
  :type 'natnum)

(defcustom man-search-roots nil
  "Directories to look for man pages in.
Nil means `man-search--default-roots'."
  :type '(repeat directory))

(defcustom man-search-languages nil
  "Which translations of a page to index.

Nil indexes only the untranslated pages, which is what `man' shows when
there is no locale-specific version.  The string \"all\" indexes every
translation, and any other string is a language tag such as \"de\" or
\"de_DE\", which indexes that language as well as the untranslated
pages.  This is the Guile script's --lang argument."
  :type '(choice (const :tag "Untranslated pages only" nil)
                 (const :tag "Every translation" "all")
                 string))

(defcustom man-search-default-limit 200
  "Maximum number of search results to retrieve."
  :type 'natnum)

(defcustom man-search-snippet-width 60
  "Width of the match snippet shown in the results buffer."
  :type 'natnum)

(defvar man-search-db nil
  "Handle for the man page search database.")

(defconst man-search--manifest-key "man-search.manifest"
  "Metadata key under which the update manifest is stored.")

(defconst man-search--page-regexp
  "\\`\\(.+\\)\\.\\([0-9][a-zA-Z]*\\)\\(?:\\.\\(?:gz\\|zst\\|bz2\\|xz\\|lzma\\|lz\\|Z\\)\\)?\\'"
  "Regexp matching a man page file name.

Group 1 is the page name and group 2 the manual section, a digit
followed by optional letters, with an optional compression suffix after
it.  The suffix cannot be assumed to be `.gz': Guix ships its pages
zstd-compressed as `.zst', and a pattern that only allowed `.gz' would
silently drop every page in a profile.")

(defconst man-search--reserved-sections '("id" "has" "section")
  "Section names that cannot be used.

`id' would collide with a record's identity and `has' and `section'
with the two structural query prefixes, so a page whose heading
normalises to one of these loses that section and nothing else.")

(defvar man-search--render-errors nil
  "Failures from the last indexing run, as (PATH . MESSAGE) conses.")

(defvar-local man-search--query nil
  "The query string this results buffer was produced for.")

;;; Where the man pages are

(defun man-search--roots ()
  "Return the directories to look for man pages in."
  (or man-search-roots (man-search--default-roots)))

(defun man-search--default-roots ()
  "Return the usual man page directories.

MANPATH and GUIX_ENVIRONMENT are honoured, then manpath(1), then the
usual system directories, so a `guix shell' profile announces its
pages the same way it does to man itself."
  (delete-dups
   (delq nil
         (append
          (and (getenv "MANPATH")
               (split-string (getenv "MANPATH") ":" t))
          (and (getenv "GUIX_ENVIRONMENT")
               (list (expand-file-name "share/man"
                                       (getenv "GUIX_ENVIRONMENT"))))
          (ignore-errors
            (with-temp-buffer
              (when (zerop (call-process "manpath" nil t nil))
                (split-string (string-trim (buffer-string)) ":" t))))
          (list "/usr/share/man"
                "/usr/local/share/man"
                (and (getenv "HOME")
                     (expand-file-name ".guix-profile/share/man"
                                       (getenv "HOME"))))))))

(defun man-search--page-info (path)
  "Return (NAME . SECTION) parsed from the file name of PATH, or nil.

`pthread_create.3.gz' gives (\"pthread_create\" . \"3\"), and so does
`pthread_create.3.zst'."
  (let ((file (file-name-nondirectory path)))
    (when (string-match man-search--page-regexp file)
      (cons (match-string 1 file) (match-string 2 file)))))

(defun man-search--find (root &optional name)
  "Return the files under ROOT, following symlinks.

With NAME, return only the files whose name matches that shell pattern.

`find -L' is used rather than `directory-files-recursively' because a
Guix profile's `share/man' is a farm of symlinks into the store, and its
section directories are frequently symlinks themselves; without `-L'
they are silently skipped along with every page beneath them.  `find'
still reports names under ROOT, so the paths it returns are stable as
long as ROOT is."
  (when (executable-find "find")
    (with-temp-buffer
      (when (ignore-errors
              (zerop (call-process
                      shell-file-name nil t nil shell-command-switch
                      (format "find -L %s %s -type f 2>/dev/null"
                              (shell-quote-argument (expand-file-name root))
                              (if name
                                  (concat "-name "
                                          (shell-quote-argument name))
                                "")))))
        (split-string (buffer-string) "\n" t)))))

(defun man-search--subdirectory (root path)
  "Return the name of the first directory under ROOT that holds PATH."
  (let ((prefix (file-name-as-directory (expand-file-name root)))
        (name (expand-file-name path)))
    (when (and (string-prefix-p prefix name)
               (> (length name) (length prefix)))
      (car (split-string (substring name (length prefix)) "/")))))

(defun man-search--wanted-directory-p (directory)
  "Non-nil if DIRECTORY, the first component under a root, is wanted.

A directory is wanted if its name starts with \"man\", which is where
the pages `man' itself shows live.  With `man-search-languages' set,
the language directories beside them are wanted too."
  (or (string-prefix-p "man" directory)
      (and man-search-languages
           (or (string= man-search-languages "all")
               (string= directory man-search-languages)
               (string-prefix-p (concat man-search-languages ".") directory)
               (string-prefix-p (concat man-search-languages "_") directory)))))

(defun man-search--files-by-root (roots)
  "Return an alist of (ROOT . FILES) for the man pages under ROOTS.

A page is a file in a wanted directory whose name is `NAME.SECTION',
with an optional compression suffix."
  (let ((result nil))
    (dolist (root roots)
      (let ((root (expand-file-name root))
            (files nil))
        (when (file-directory-p root)
          (dolist (path (man-search--find root))
            (let ((directory (man-search--subdirectory root path)))
              (when (and directory
                         (man-search--wanted-directory-p directory)
                         (file-regular-p path)
                         (man-search--page-info path))
                (push path files)))))
        (push (cons root (sort files #'string<)) result)))
    (nreverse result)))

(defun man-search--files (roots)
  "Return the man page files under ROOTS, sorted."
  (sort (delete-dups
         (apply #'append (mapcar #'cdr (man-search--files-by-root roots))))
        #'string<))

;;; Rendering

(defun man-search--read-file (file)
  "Return the contents of FILE as a trimmed string, or nil."
  (when (file-exists-p file)
    (with-temp-buffer
      (insert-file-contents file)
      (string-trim (buffer-string)))))

(defun man-search--deformat (string)
  "Strip terminal escapes and backspace overstrikes from STRING.

Man renders bold and underline as `X\\bX' or `_\\bX' overstrikes and
colour as SGR escape sequences.  Both have to go before the text is
indexed, and every offset in the database is an offset into the
deformed text."
  (replace-regexp-in-string
   ".\b" ""
   (replace-regexp-in-string "\e\\[[0-9;]*[A-Za-z]" "" string)))

(defun man-search--render (path)
  "Return the text of the man page at PATH, or nil if it cannot be read.

The page is rendered by `man --nh -Tutf8 -l' at `man-search-width' and
then deformed, so the result is plain text whose offsets are stable for
a given width.  Man decompresses the file itself, whatever compression
suffix it carries, so `.zst' pages need no special handling here.

Man's standard error is captured rather than left to leak into Emacs's,
both because it would otherwise scribble over the display and because a
page that fails to render is recorded in `man-search--render-errors'
instead of being skipped without trace."
  (when (executable-find "man")
    (let ((errfile (make-temp-file "man-search-err-"))
          (result nil))
      (unwind-protect
          (with-temp-buffer
            (let ((process-environment
                   (cons (format "MANWIDTH=%d" man-search-width)
                         process-environment))
                  (coding-system-for-read 'utf-8-unix)
                  (status (call-process
                           shell-file-name nil t nil shell-command-switch
                           (format "man --nh -Tutf8 -l %s 2>%s"
                                   (shell-quote-argument path)
                                   (shell-quote-argument errfile)))))
              (if (and (integerp status) (zerop status))
                  (let ((text (man-search--deformat (buffer-string))))
                    (unless (string-empty-p (string-trim text))
                      (setq result text)))
                (push (cons path (or (man-search--read-file errfile) ""))
                      man-search--render-errors))))
        (ignore-errors (delete-file errfile)))
      result)))

;;; Finding sections

(defun man-search--lines (text)
  "Return a list of (OFFSET . LINE) for the lines of TEXT."
  (let ((offset 0)
        (result nil))
    (dolist (line (split-string text "\n"))
      (push (cons offset line) result)
      (setq offset (+ offset (length line) 1)))
    (nreverse result)))

(defun man-search--heading-p (line next-line)
  "Non-nil if LINE is a section heading and NEXT-LINE begins its body.

A heading is a line of capitals and spaces, followed by a non-blank
indented line.  The caller checks that a blank line precedes it.  All
three conditions together are what distinguishes a heading from a
shouty sentence inside a paragraph."
  (and (> (length line) 0)
       (let ((c (aref line 0)))
         (and (>= c ?A) (<= c ?Z)))
       (null (string-match-p "[^A-Z ]" line))
       next-line
       (> (length next-line) 0)
       (not (string-empty-p (string-trim next-line)))
       (let ((c (aref next-line 0)))
         (memq c '(?\s ?\t)))))

(defun man-search--headings (text)
  "Return a list of (HEADING . OFFSET) for the headings in TEXT."
  (let ((result nil)
        (prev-blank t)
        (lines (man-search--lines text)))
    (while (consp lines)
      (let* ((this (car lines))
             (next (car (cdr lines)))
             (line (cdr this)))
        (when (and prev-blank
                   (man-search--heading-p line (cdr next)))
          (push (cons line (car this)) result))
        (setq prev-blank (string-empty-p (string-trim line)))
        (setq lines (cdr lines))))
    (nreverse result)))

(defun man-search--normalize-section (heading)
  "Turn HEADING into a field name: lowercase words joined by underscores.

\"SEE ALSO\" becomes \"see_also\"."
  (downcase (mapconcat #'identity
                       (split-string heading "[^[:alnum:]]+" t)
                       "_")))

(defun man-search--sections (text headings)
  "Return an alist of (NAME . BODY) for the sections of TEXT.

HEADINGS is the result of `man-search--headings'.  A section runs from
its heading to the next, and its body is the text after the heading
line, so the heading itself is not part of the body."
  (let ((result nil)
        (n (length text)))
    (while (consp headings)
      (let* ((this (car headings))
             (next (car (cdr headings)))
             (start (cdr this))
             (end (if next (cdr next) n))
             (nl (string-match "\n" text start))
             (body-start (if (and nl (< nl end)) (1+ nl) end))
             (name (man-search--normalize-section (car this))))
        (unless (or (string-empty-p name)
                    (member name man-search--reserved-sections))
          (push (cons name (substring text body-start end)) result))
        (setq headings (cdr headings))))
    (nreverse result)))

(defun man-search--section-terms (section)
  "Return the `section:' filter values for SECTION, a manual section.

\"3p\" yields (\"3p\" \"3\"), so that `section:3' finds the pages of
section 3 and its subsections alike."
  (if (> (length section) 1)
      (list section (substring section 0 1))
    (list section)))

;;; Records

(defun man-search--parse (path)
  "Return a record plist for the man page at PATH, or nil if it is not one.

The record carries one key per section, named after the section, plus:

  :id            PATH, the identity used for replacement and deletion
  :man-text      the whole page, indexed unprefixed
  :man-has       the section names present, for `has:'
  :man-section   the manual section, for `section:'
  :man-offsets   an alist of section name to character offset
  :man-path      PATH, for display
  :man-name      the page name, for display
  :man-number    the manual section, for display"
  (let ((info (man-search--page-info path)))
    (when info
      (let ((text (man-search--render path)))
        (when text
          (let* ((headings (man-search--headings text))
                 (sections (man-search--sections text headings))
                 (record (list :id path
                               :man-text text
                               :man-has (mapcar #'car sections)
                               :man-section (man-search--section-terms (cdr info))
                               :man-offsets
                               (mapcar (lambda (h)
                                         (cons (man-search--normalize-section
                                                (car h))
                                               (cdr h)))
                                       headings)
                               :man-path path
                               :man-name (car info)
                               :man-number (cdr info)
                               :man-width man-search-width)))
            (dolist (section sections)
              (setq record (plist-put record
                                      (intern (concat ":" (car section)))
                                      (cdr section))))
            record))))))

(defun man-search--fields (sections)
  "Return a field spec indexing SECTIONS, a list of section names.

Each section gets a content prefix of its own, so `description:glob'
searches within DESCRIPTION sections and leaves the rest of the page
alone."
  (append
   (mapcar (lambda (name)
             (list :name name
                   :key name
                   :prefix (concat "XS" name)
                   :index 'text))
           (seq-remove (lambda (name)
                         (member name man-search--reserved-sections))
                       (delete-dups (copy-sequence sections))))
   '((:name "text" :key "man-text" :prefix "" :index text :stem t)
     (:name "has" :key "man-has" :prefix "XH" :index exact :query filter)
     (:name "section" :key "man-section" :prefix "XSEC"
             :index exact :query filter))))

;;; The update manifest
;;
;; What is already in the database, so `man-search-update' can tell which
;; pages need reading again.  It lives in the database's metadata rather
;; than a sidecar file, so there is nothing to keep in step with it.  An
;; entry is (PATH . (MTIME SIZE SECTIONS)).

(defun man-search--serialize (object)
  "Serialise OBJECT for storage, ignoring `print-length' and `print-level'."
  (let ((print-length nil)
        (print-level nil)
        (print-circle nil))
    (prin1-to-string object)))

(defun man-search--manifest (db)
  "Return DB's manifest: an alist of PATH to (MTIME SIZE SECTIONS)."
  (let ((raw (xapian-metadata db man-search--manifest-key)))
    (if raw (car (read-from-string raw)) nil)))

(defun man-search--set-manifest (db manifest)
  "Record MANIFEST in DB's metadata."
  (xapian-set-metadata db man-search--manifest-key
                       (man-search--serialize manifest)))

(defun man-search--signature (path)
  "Return (MTIME SIZE) for PATH."
  (let ((attributes (file-attributes path)))
    (list (file-attribute-modification-time attributes)
          (file-attribute-size attributes))))

(defun man-search--entry (path sections)
  "Return a manifest entry for PATH carrying SECTIONS."
  (let ((signature (man-search--signature path)))
    (cons path (list (nth 0 signature) (nth 1 signature) sections))))

;;; Indexing

(defun man-search--index-into (db paths)
  "Read PATHS, index them into DB, and return a manifest.

Every page is read before any is added, because the field spec has to
name every section the pages use and cannot be written until they have
all been seen.  A page that cannot be read is recorded in
`man-search--render-errors' and left out of the manifest, so a later
update tries it again."
  (let ((entries nil)
        (sections nil)
        (records nil)
        (seen 0)
        (total (length paths)))
    (setq man-search--render-errors nil)
    (dolist (path paths)
      (setq seen (1+ seen))
      (when (zerop (% seen 25))
        (message "Reading man pages: %d/%d" seen total))
      (let ((record (man-search--parse path)))
        (when record
          (let ((has (plist-get record :man-has)))
            (push (man-search--entry path has) entries)
            (setq sections (append has sections)))
          (push record records))))
    (message "Reading man pages: %d/%d done" seen total)
    (xapian-set-fields db (man-search--fields sections))
    (dolist (record (nreverse records))
      (xapian-add db record))
    (xapian-flush db)
    (nreverse entries)))

(defun man-search--report (count elapsed)
  "Message a summary of an indexing run of COUNT pages in ELAPSED seconds."
  (if man-search--render-errors
      (message "Man index: %d page(s) indexed in %.0fs; %d could not be read, first: %s %s"
               count elapsed
               (length man-search--render-errors)
               (car (car man-search--render-errors))
               (cdr (car man-search--render-errors)))
    (message "Man index: %d page(s) indexed in %.0fs"
             count elapsed)))

;;;###autoload
(defun man-search-reindex ()
  "Wipe and rebuild the man page index."
  (interactive)
  (when (file-exists-p man-search-database-directory)
    (delete-directory man-search-database-directory t))
  (setq man-search-db (xapian-open man-search-database-directory t))
  (let* ((paths (man-search--files (man-search--roots)))
         (start (float-time))
         (entries (man-search--index-into man-search-db paths)))
    (man-search--set-manifest man-search-db entries)
    (xapian-flush man-search-db)
    (man-search--report (length entries) (- (float-time) start))))

;;;###autoload
(defun man-search-update ()
  "Refresh the man page index, re-reading only the pages that changed.

A page is re-read when its size or modification time differs from the
manifest, and pages that are no longer present are deleted."
  (interactive)
  (unless (file-exists-p man-search-database-directory)
    (user-error "No man page index yet; run M-x man-search-reindex"))
  (let* ((db (man-search--db))
         (old (man-search--manifest db))
         (paths (man-search--files (man-search--roots)))
         (sections nil)
         (records nil)
         (entries nil)
         (changed 0)
         (kept 0)
         (start (float-time)))
    (setq man-search--render-errors nil)
    (dolist (path paths)
      (let* ((signature (man-search--signature path))
             (previous (cdr (assoc path old))))
        (if (and previous
                 (equal (nth 0 previous) (nth 0 signature))
                 (equal (nth 1 previous) (nth 1 signature)))
            ;; Unchanged: its documents stay as they are, but its
            ;; sections still count towards the field spec.
            (progn
              (setq kept (1+ kept))
              (setq sections (append (nth 2 previous) sections))
              (push (cons path previous) entries))
          (let ((record (man-search--parse path)))
            (when record
              (setq changed (1+ changed))
              (let ((has (plist-get record :man-has)))
                (setq sections (append has sections))
                (push (man-search--entry path has) entries))
              (push record records))))))
    (xapian-set-fields db (man-search--fields sections))
    (dolist (record (nreverse records))
      (xapian-add db record))
    (xapian-flush db)
    (let ((stale (seq-difference (xapian-ids db) (mapcar #'car entries))))
      (dolist (id stale)
        (xapian-delete db id))
      (when stale
        (xapian-flush db))
      (man-search--set-manifest db (nreverse entries))
      (xapian-flush db)
      (message "Man index: %d re-read, %d unchanged, %d pruned in %.0fs"
               changed kept (length stale) (- (float-time) start)))))

(defun man-search--db ()
  "Return the search database, or signal if it has not been indexed."
  (cond
   (man-search-db man-search-db)
   ((not (file-exists-p man-search-database-directory))
    (user-error "No man page index yet; run M-x man-search-reindex"))
   (t
    (setq man-search-db (xapian-open man-search-database-directory t))
    (when (zerop (xapian-doccount man-search-db))
      (setq man-search-db nil)
      (user-error "The man page index is empty; run M-x man-search-reindex"))
    man-search-db)))

;;; Searching

;;;###autoload
(defun man-search (query)
  "Search the man pages for QUERY.

QUERY is a Xapian query string.  A bare word searches the whole page.
Each section heading also becomes a prefix, so `description:', `bugs:'
and `see_also:' search within that section, and two more prefixes come
from the page's structure:

  has:      pages containing a section, e.g. `has:see_also'
  section:  pages from a manual section, e.g. `section:3'

Results are collected asynchronously into a buffer named from the
database revision and the query.  Press \\[man-search-view-page] to
open the page at the match, or \\[xapian-revert-search] to search
again."
  (interactive "sSearch man pages: ")
  (let* ((db (man-search--db))
         (buffer (xapian-search db query nil #'man-search-results-mode
                                man-search-default-limit nil "man-search")))
    (with-current-buffer buffer
      (setq-local man-search--query query))
    (pop-to-buffer buffer)))

(defun man-search--query-words (query)
  "Return the searchable words of QUERY, longest first.

Field prefixes are stripped and the boolean operators dropped, so what
is left is the words a reader would look for in the rendered page."
  (let ((words nil))
    (dolist (token (split-string query "[^[:alnum:]_'-]+" t))
      (unless (member token '("AND" "OR" "NOT" "XOR" "NEAR"))
        (let ((word (car (last (split-string token ":" t)))))
          (when (and word (>= (length word) 2))
            (push word words)))))
    (sort (delete-dups words) (lambda (a b) (> (length a) (length b))))))

(defun man-search--flatten (string)
  "Collapse runs of whitespace in STRING to single spaces."
  (string-trim (replace-regexp-in-string "[ \t\n\r]+" " " string)))

(defun man-search--snippet (text words width)
  "Return a WIDTH-character snippet of TEXT around the first match of WORDS.

WORDS is a list of candidate words, longest first.  Each is tried as
written and then as successively shorter prefixes, since the term that
matched may be a stem of the word typed, and a stemmed match leaves no
literal occurrence to find.  When nothing matches literally, the head of
the page is shown instead."
  (if (or (null text) (null words))
      ""
    (let ((position nil))
      (dolist (word words)
        (unless position
          (let ((n (length word))
                (candidates nil))
            (push word candidates)
            (when (> n 6) (push (substring word 0 6) candidates))
            (when (> n 5) (push (substring word 0 5) candidates))
            (dolist (candidate candidates)
              (unless position
                (when (string-match (regexp-quote candidate) text)
                  (setq position (match-beginning 0))))))))
      (if (null position)
          (man-search--flatten (substring text 0 (min width (length text))))
        (let* ((half (/ width 2))
               (start (max 0 (- position half)))
               (end (min (length text) (+ start width))))
          (concat (if (> start 0) "..." "")
                  (man-search--flatten (substring text start end))
                  (if (< end (length text)) "..." "")))))))

(defun man-search--goto-match (query)
  "Move point to the earliest match in the buffer of any word of QUERY."
  (let ((best nil))
    (save-excursion
      (dolist (word (man-search--query-words query))
        (goto-char (point-min))
        (when (search-forward word nil t)
          (let ((position (match-beginning 0)))
            (when (or (not best) (< position best))
              (setq best position))))))
    (goto-char (or best (point-min)))))

(defun man-search-view-page ()
  "Display the man page of the result at point, positioned at the match.

The page is rendered again at `man-search-width', so the text is the
same text the offsets were taken from."
  (interactive)
  (let* ((id (tabulated-list-get-id))
         (result (seq-find (lambda (r) (equal (plist-get r :id) id))
                           xapian-results)))
    (unless result
      (user-error "No man page on this line"))
    (let* ((data (plist-get result :data))
           (path (plist-get data :man-path))
           (text (man-search--render path)))
      (unless text
        (user-error "Could not render %s" path))
      (let ((buffer (get-buffer-create
                     (format "*man: %s(%s)*"
                             (plist-get data :man-name)
                             (plist-get data :man-number)))))
        (with-current-buffer buffer
          (special-mode)
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert text)
            (goto-char (point-min))
            (man-search--goto-match (or man-search--query ""))))
        (pop-to-buffer buffer)))))

;;; Explaining a page's presence or absence

;;;###autoload
(defun man-search-inspect (page word)
  "Report why PAGE does or does not match WORD.

PAGE is a man page name such as \"emacsclient\".  The buffer reports,
in order:

  - every root that was searched and how many pages it contributed,
    which is where a missing root shows up;
  - what `find' can see for PAGE under each root, which is where a
    symlinked or otherwise unreachable directory shows up;
  - for each file the scan did find, whether the index holds it,
    whether it rendered, and whether WORD survives the rendering, with
    man's own error text when it did not render.

Those are the three things that have to be true for a search to find
the page, and the report says which one is false."
  (interactive "sMan page: \nsWord to look for: ")
  (let* ((roots (man-search--roots))
         (by-root (man-search--files-by-root roots))
         (all (apply #'append (mapcar #'cdr by-root)))
         (scanned (seq-filter
                   (lambda (path)
                     (equal (car (man-search--page-info path)) page))
                   all))
         (ids (and (file-exists-p man-search-database-directory)
                   (xapian-ids (man-search--db))))
         (buffer (get-buffer-create "*man-search-inspect*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "Page: %s\nWord: %s\n" page word))
        (insert (format "Languages: %s\n\n"
                        (or man-search-languages "untranslated only")))
        (insert (format "Roots, with the pages each contributed (%d in all):\n"
                        (length all)))
        (dolist (entry by-root)
          (insert (format "  %-50s %d\n" (car entry) (length (cdr entry)))))
        (insert (format "\nWhat `find' sees for %s.* under each root:\n" page))
        (dolist (root roots)
          (let ((found (man-search--find root (concat page ".*"))))
            (insert (format "  %s\n" root))
            (if found
                (dolist (path found)
                  (insert (format "    %s\n" path)))
              (insert "    (nothing)\n"))))
        (insert "\nWhat the scan kept, and what became of it:\n")
        (if (null scanned)
            (insert "  nothing\n")
          (dolist (path scanned)
            (setq man-search--render-errors nil)
            (let* ((text (man-search--render path))
                   (position (and text (string-match (regexp-quote word) text)))
                   (error (cdr (assoc path man-search--render-errors))))
              (insert (format "\n%s\n" path))
              (insert (format "  in index:      %s\n"
                              (cond ((null ids) "unknown, no index built")
                                    ((member path ids) "yes")
                                    (t "NO"))))
              (insert (format "  rendered:      %s\n"
                              (if text "yes"
                                (format "NO: %s" (or error "")))))
              (insert (format "  word in text:  %s\n"
                              (cond ((null text) "n/a")
                                    (position (format "yes, at offset %d" position))
                                    (t "NO"))))
              (when position
                (insert (format "  context:       ...%s...\n"
                                (man-search--flatten
                                 (substring text
                                            (max 0 (- position 30))
                                            (min (length text) (+ position 60))))))))))
        (special-mode))
      (display-buffer buffer))))

;;; Results buffer

(defun man-search--row (result query)
  "Turn RESULT into a `tabulated-list' entry, with a snippet for QUERY."
  (let ((data (plist-get result :data)))
    (list (plist-get result :id)
          (vector (format "%s(%s)"
                          (or (plist-get data :man-name) "")
                          (or (plist-get data :man-number) ""))
                  (or (plist-get data :man-path) "")
                  (format "%.2f" (plist-get result :score))
                  (man-search--snippet (plist-get data :man-text)
                                       (man-search--query-words query)
                                       man-search-snippet-width)))))

(defun man-search-render ()
  "Render `xapian-results' into the current buffer as a table."
  (setq-local tabulated-list-format
              [("Page" 24 t)
               ("Path" 44 t)
               ("Score" 7 t)
               ("Match" 60 nil)])
  (setq-local tabulated-list-entries
              (mapcar (lambda (result)
                        (man-search--row result (or man-search--query "")))
                      xapian-results))
  (tabulated-list-init-header)
  (tabulated-list-print t))

(defvar-keymap man-search-results-mode-map
  :parent xapian-results-mode-map
  "RET" #'man-search-view-page)

(define-derived-mode man-search-results-mode xapian-results-mode "Man-Search"
  "Major mode for `man-search' results.

\\<man-search-results-mode-map>\\
\\[man-search-view-page] opens the page at point.
\\[xapian-revert-search] runs the search again from scratch."
  (setq-local xapian-results-render-function #'man-search-render)
  (setq-local header-line-format
              '(:eval (format " Man search: %s " (or man-search--query "")))))

(provide 'man-search)
;;; man-search.el ends here
