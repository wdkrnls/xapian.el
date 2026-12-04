;;; info-search.el --- Xapian search over Info manuals  -*- lexical-binding: t; -*-

;; Version: 0.1
;; Package-Requires: ((emacs "31.1") (xapian "0.3"))
;; Keywords: info, search, hypermedia

;;; Commentary:

;; A Xapian index over the Info manuals installed on this system, in the
;; style of the Guile `info-index.scm'.  Each node of each manual is one
;; document, holding the node's text, and the manual's hierarchy is
;; flattened into the index so that a prefix can reach down the tree.
;;
;; The prefixes are:
;;
;;   manual:             the manual, by target, label or leaf
;;   node:               a node's name, and every ancestor's
;;   title:              an alias for node:
;;   chapter:            a node's number, and every ancestor's
;;   section:            an alias for chapter:
;;   menu:               a node's menu
;;   body:               a node's text, minus its header line and menus
;;   language:           the manual's language; `lang:' is an alias
;;
;; Because every node carries its ancestors' names and numbers, node: and
;; chapter: reach downwards.  `chapter:6' means "chapter 6 and everything
;; under it"; `node:regexp' means "this node, or any ancestor of it, is
;; about regexps".  A bare word searches the node's own name, title, body
;; and menus and nothing else, so it does not drag in every descendant of
;; a node whose name happens to match.
;;
;; Every translation of every manual is indexed, and the language is a
;; field, so `language:ko' narrows a search to Korean and a query without
;; it sees every language at once.  A manual whose name carries no
;; language suffix is filed under `info-search-default-language', which
;; defaults to \"en\".
;;
;;   M-x info-search-reindex   build the index from scratch
;;   M-x info-search-update    re-read only the manuals that changed
;;   M-x info-search           search it
;;   M-x info-search-inspect   explain why a manual did or did not index
;;
;; Reading every manual means running `info --subnodes' once per manual,
;; which is the slow part of a reindex.  A manual that cannot be read is
;; reported rather than skipped silently.

;;; Code:

(require 'xapian)
(require 'tabulated-list)
(require 'seq)
(require 'subr-x)

(defgroup info-search nil
  "Search Info manuals."
  :group 'docs
  :prefix "info-search-")

(defcustom info-search-database-directory
  (expand-file-name "info-search" user-emacs-directory)
  "Directory holding the Xapian index of Info manuals."
  :type 'directory)

(defcustom info-search-roots nil
  "Directories to look for Info manuals in.
Nil means `info-search--default-roots'."
  :type '(repeat directory))

(defcustom info-search-default-language "en"
  "Language filed for a manual whose name carries no language suffix.

Most unsuffixed manuals are English, so the default makes `language:en'
find them.  Set this to nil if you would rather such manuals carry no
language at all: they then match no `language:' query, and are found
only by a search that does not name one."
  :type '(choice (const :tag "No language" nil) string))

(defcustom info-search-language-codes
  '("af" "ar" "az" "be" "bg" "bn" "bs" "ca" "cs" "cy" "da" "de" "el" "en"
    "eo" "es" "et" "eu" "fa" "fi" "fr" "ga" "gl" "gu" "he" "hi" "hr" "hu"
    "id" "is" "it" "ja" "ka" "kk" "kn" "ko" "lt" "lv" "mk" "ml" "mn" "mr"
    "ms" "nb" "ne" "nl" "nn" "pa" "pl" "pt" "ro" "ru" "sk" "sl" "sq" "sr"
    "sv" "sw" "ta" "te" "th" "tr" "uk" "ur" "uz" "vi" "zh" "zu")
  "Two-letter language codes recognised in a manual's name.

A name such as `guix.es', `guix.es_ES' or `guix-ko' is a translation, and
the suffix is taken as a language only when its first two letters appear
here, because a hyphen is otherwise just part of the name, as in
`dired-x' or `pcl-cvs'.  Add a code if a manual in your tree is missed."
  :type '(repeat string))

(defcustom info-search-default-limit 200
  "Maximum number of search results to retrieve."
  :type 'natnum)

(defcustom info-search-snippet-width 60
  "Width of the match snippet shown in the results buffer."
  :type 'natnum)

(defvar info-search-db nil
  "Handle for the Info search database.")

(defconst info-search--manifest-key "info-search.manifest"
  "Metadata key under which the update manifest is stored.")

(defconst info-search--id-separator "\x1f"
  "Separates a manual from a node name in a record's identity.

Neither can contain the separator, so the identity is unambiguous.")

(defconst info-search--max-id 200
  "Longest record identity that will be used unhashed.

Xapian caps a term at 245 bytes and the identity becomes the term
`Q<id>', so a long node name has to be shortened and disambiguated.")

(defconst info-search--field-names
  '("File" "Node" "Next" "Prev" "Up" "Dir" "Menu" "Subfile")
  "The fields Info writes in a node header line.")

(defconst info-search--field-regexp
  (concat "\\(?:\\`\\|, *\\)\\("
          (regexp-opt info-search--field-names)
          "\\):")
  "Matches the start of a field in a node header line.")

(defconst info-search--tail-chars '(?\s ?\t ?\n ?\r ?\x1f)
  "Characters trimmed from the end of a node's text.")

(defconst info-search--language-regexp
  "\\(?:\\.\\|-\\)\\([a-z][a-z]\\(?:_[A-Z][A-Z]\\)?\\)\\'"
  "Matches a language suffix at the end of a manual's name.")

(defvar info-search--render-errors nil
  "Failures from the last indexing run, as (TARGET . MESSAGE) conses.")

(defvar-local info-search--query nil
  "The query string this results buffer was produced for.")

;;; Where the manuals are

(defun info-search--default-roots ()
  "Return the usual Info directories.

INFOPATH and GUIX_ENVIRONMENT are honoured, then infopath(1), then the
usual system directories, so a `guix shell' profile announces its
manuals the same way it does to info itself."
  (delete-dups
   (delq nil
         (append
          (and (getenv "INFOPATH")
               (split-string (getenv "INFOPATH") ":" t))
          (and (getenv "GUIX_ENVIRONMENT")
               (list (expand-file-name "share/info"
                                       (getenv "GUIX_ENVIRONMENT"))))
          (ignore-errors
            (with-temp-buffer
              (when (zerop (call-process "infopath" nil t nil))
                (split-string (string-trim (buffer-string)) ":" t))))
          (list "/usr/share/info"
                "/usr/local/share/info"
                (and (getenv "HOME")
                     (expand-file-name ".guix-profile/share/info"
                                       (getenv "HOME")))
                (and (getenv "HOME")
                     (expand-file-name ".config/guix/current/share/info"
                                       (getenv "HOME"))))))))

(defun info-search--roots ()
  "Return the directories that hold a dir file."
  (seq-filter (lambda (root)
                (file-exists-p (expand-file-name "dir" root)))
              (mapcar #'expand-file-name
                      (or info-search-roots (info-search--default-roots)))))

(defun info-search--dir-entries (root)
  "Return the (LABEL . TARGET) pairs listed in ROOT's dir file.

A manual reference is a menu line of the form \"* LABEL: (TARGET).\",
where the closing paren is followed by a period.  A cross-reference to a
node inside a manual, such as \"* Invoking tar: (tar)Invoking tar.\",
does not have that period and so is not a manual."
  (let ((file (expand-file-name "dir" root))
        (result nil))
    (when (file-readable-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (while (re-search-forward "^\\* \\([^:]+\\): (\\([^)]+\\))\\." nil t)
          (push (cons (match-string 1) (match-string 2)) result))))
    (nreverse result)))

(defun info-search--language-suffix (name)
  "Return the offset where a language suffix begins in NAME, or nil.

The suffix is looked for after a dot or a hyphen, since GNU manuals use
`guix.es' and some use `guix-ko', and is accepted only when its first
two letters are a code in `info-search-language-codes'.  A hyphen is
otherwise just part of the name, as in `dired-x' or `pcl-cvs'."
  (when (string-match info-search--language-regexp name)
    (when (member (substring (match-string 1 name) 0 2)
                  info-search-language-codes)
      (match-beginning 0))))

(defun info-search--language (name)
  "Return the two-letter language code of the manual NAME, or nil.

Regional variants collapse onto their language: `guix.es_ES' gives
\"es\", so `language:es' finds every Spanish manual."
  (let ((start (info-search--language-suffix name)))
    (when start
      (substring name (1+ start) (+ start 3)))))

(defun info-search--manual-base (name)
  "Return NAME without its language suffix, if it has one.

`guix.es' gives \"guix\", so `manual:guix' finds the Spanish manual as
well as the English one."
  (let ((start (info-search--language-suffix name)))
    (if start (substring name 0 start) name)))

(defun info-search--manuals (roots)
  "Return an alist of (LABEL . TARGET) for the manuals under ROOTS.

Every translation is included; the language is recorded on each document
rather than being used to filter here, so one index serves every
language and `language:' narrows a search when it is wanted.

Deduplicated on the target rather than on the pair, because the same
file may be listed under different labels in different dir files, and
indexing it twice would return every one of its nodes twice.  The first
label seen wins, which is the one from the earliest root."
  (let ((seen nil)
        (result nil))
    (dolist (root roots)
      (dolist (entry (info-search--dir-entries root))
        (unless (member (cdr entry) seen)
          (push (cdr entry) seen)
          (push entry result))))
    (nreverse result)))

(defconst info-search--manual-suffixes
  '("" ".gz" ".zst" ".bz2" ".xz" ".lzma" ".lz" ".Z")
  "Compression suffixes an Info file may carry.")

(defun info-search--manual-file (target roots)
  "Return the Info file for TARGET under ROOTS, or nil.

Info looks for TARGET.info, optionally compressed, in each directory on
the search path, so that is what this looks for too.  A manual whose
file is not named after its target resolves to nil, which only costs a
little work: it is re-read on every update instead of being skipped."
  (let ((found nil))
    (dolist (root roots)
      (dolist (suffix info-search--manual-suffixes)
        (let ((path (expand-file-name (concat target ".info" suffix) root)))
          (when (and (not found) (file-regular-p path))
            (setq found path)))))
    found))

;;; Rendering

(defun info-search--render (name)
  "Return the text of the manual NAME as `info --subnodes' prints it."
  (when (executable-find "info")
    (with-temp-buffer
      (let ((coding-system-for-read 'utf-8-unix))
        (when (ignore-errors
                (zerop (call-process "info" nil t nil
                                     "--subnodes" "--output=-" name)))
          (let ((text (buffer-string)))
            (unless (string-empty-p (string-trim text))
              text)))))))

(defun info-search--render-entry (label target)
  "Return the text of the manual whose dir entry is (LABEL . TARGET).

Info's menu lookup matches the label case-sensitively, and its fallback
searches INFOPATH for TARGET.info, also case-sensitively, so a dir entry
whose label and file disagree in case resolves for neither spelling
first tried.  Both are tried as written and then downcased."
  (let ((names (delete-dups (list label target
                                  (downcase label) (downcase target))))
        (text nil))
    (while (and names (not text))
      (setq text (info-search--render (car names)))
      (setq names (cdr names)))
    text))

;;; Finding nodes

(defun info-search--next-header (text from)
  "Return the offset of the next node header in TEXT at or after FROM.

A node header is a line beginning with \"File:\" that also mentions
\"Node:\".  Nodes are found this way rather than by looking for the
separator character, because `info --output' does not emit it."
  (let ((n (length text))
        (offset from)
        (result nil))
    (while (and (not result) (< offset n))
      (let ((position (string-match "File:" text offset)))
        (if (null position)
            (setq offset n)
          (setq offset (1+ position))
          (when (and (or (= position 0)
                         (eq (aref text (1- position)) ?\n)
                         (eq (aref text (1- position)) ?\x1f))
                     (let ((eol (or (string-match "\n" text position) n))
                           (node (string-match "Node:" text position)))
                       (and node (< node eol))))
            (setq result position)))))
    result))

(defun info-search--trim-tail (string)
  "Return STRING without its trailing whitespace or separators."
  (let ((n (length string)))
    (while (and (> n 0) (memq (aref string (1- n)) info-search--tail-chars))
      (setq n (1- n)))
    (substring string 0 n)))

(defun info-search--parse-header (header)
  "Return an alist of (NAME . VALUE) for the fields in HEADER.

A value runs to the next comma that is followed by a known field name,
not merely to the next comma, because node names may themselves contain
\", \"."
  (let ((result nil)
        (position 0)
        (n (length header)))
    (while (and position (string-match info-search--field-regexp header position))
      (let* ((name (match-string 1 header))
             (value-start (match-end 0))
             (next (when (string-match info-search--field-regexp header value-start)
                     (match-beginning 0))))
        (push (cons name (string-trim (substring header value-start (or next n))))
              result)
        (setq position next)))
    (nreverse result)))

(defun info-search--split-heading (heading)
  "Split HEADING into (NUMBER . TITLE).

\"6 Choosing Files\" gives (\"6\" . \"Choosing Files\"), \"Appendix A
Changes\" gives (\"A\" . \"Changes\"), and anything else gives
\(nil . HEADING).  The number is kept on the node because `chapter:'
searches it; nothing displays it."
  (cond
   ((string-match "\\`\\([0-9]+\\(?:\\.[0-9]+\\)*\\)[ \t]+\\(.*\\)\\'" heading)
    (cons (match-string 1 heading) (match-string 2 heading)))
   ((string-match "\\`Appendix[ \t]+\\([A-Z]\\)[ \t]+\\(.*\\)\\'" heading)
    (cons (match-string 1 heading) (match-string 2 heading)))
   (t (cons nil heading))))

(defun info-search--take-heading (text)
  "Return (NUMBER TITLE REST) for the display heading at the top of TEXT.

The heading is the first non-blank line when the line after it is a rule
of asterisks.  REST is everything after the rule, or TEXT unchanged when
there is no heading."
  (let ((lines (split-string text "\n"))
        (done nil)
        (number nil)
        (title nil)
        (rest text))
    (while (and (not done) lines)
      (cond
       ((string-empty-p (string-trim (car lines)))
        (setq lines (cdr lines)))
       ((and (cdr lines)
             (let ((under (string-trim (nth 1 lines))))
               (and (>= (length under) 3)
                    (string-match-p "\\`\\*+\\'" under))))
        (let ((split (info-search--split-heading (string-trim (car lines)))))
          (setq number (car split)
                title (cdr split)
                rest (mapconcat #'identity (nthcdr 2 lines) "\n")))
        (setq done t))
       (t (setq done t))))
    (list number title rest)))

(defun info-search--split-menus (text)
  "Return (BODY . MENUS) for TEXT.

A menu block starts at a line reading \"* Menu:\" and runs through the
run of blank and \"* \"-prefixed lines that follows.  A wrapped menu
description is not \"* \"-prefixed and so ends the block, which risks
losing a stray line of menu text but never eats body text."
  (let ((body nil)
        (menus nil)
        (in-menu nil))
    (dolist (line (split-string text "\n"))
      (let ((trimmed (string-trim line)))
        (cond
         ((string= trimmed "* Menu:")
          (setq in-menu t)
          (push line menus))
         ((and in-menu
               (or (string-empty-p trimmed)
                   (string-prefix-p "* " trimmed)))
          (push line menus))
         (t
          (setq in-menu nil)
          (push line body)))))
    (cons (mapconcat #'identity (nreverse body) "\n")
          (mapconcat #'identity (nreverse menus) "\n"))))

(defun info-search--parent-name (label target up)
  "Return the node name UP points at, if it lies inside this manual.

UP is a node's \"Up:\" field.  It is a plain node name, or
\"(manual)Node\" for a node in another manual, in which case the parent
is outside this manual and nil is returned.  A manual may be named by
either its label or its target."
  (cond
   ((or (null up) (string-empty-p (string-trim up))) nil)
   ((string-prefix-p "(" up)
    (let ((close (string-match ")" up)))
      (when close
        (let ((file (substring up 1 close))
              (rest (string-trim (substring up (1+ close)))))
          (when (and (or (string= file label) (string= file target))
                     (not (string-empty-p rest)))
            rest)))))
   (t (string-trim up))))

(defun info-search--nodes (text label target)
  "Return the nodes of TEXT, a manual rendered by `info --subnodes'.

LABEL is the manual's dir label and TARGET the name an Info reader
accepts; together they decide which \"Up:\" fields point inside this
manual.  Each node is a plist with :name, :parent, :text, :number,
:title, :body and :menus, in reading order."
  (let ((n (length text))
        (result nil)
        (start (info-search--next-header text 0)))
    (while (and start (< start n))
      (let* ((limit (or (info-search--next-header text (1+ start)) n))
             (raw (info-search--trim-tail (substring text start limit)))
             (end (+ start (length raw)))
             (header-end (or (string-match "\n" text start) end))
             (fields (info-search--parse-header
                      (substring text start (min header-end end))))
             (name (cdr (assoc "Node" fields)))
             (rest (if (< header-end end)
                       (substring text (1+ header-end) end)
                     ""))
             (heading (info-search--take-heading rest))
             (parts (info-search--split-menus (nth 2 heading))))
        (when name
          (push (list :name name
                      :parent (info-search--parent-name
                               label target (cdr (assoc "Up" fields)))
                      :text raw
                      :number (nth 0 heading)
                      :title (nth 1 heading)
                      :body (car parts)
                      :menus (cdr parts))
                result))
        ;; Advance to the next node, which is where the next header
        ;; began.  This has to happen inside the `let*': `limit' is
        ;; bound there and nowhere else.
        (setq start limit)))
    (nreverse result)))

(defun info-search--lineage (index name)
  "Return the nodes from the root down to NAME, inclusive.

INDEX maps a node name to its node.  Walking stops at a node whose
parent is not in INDEX -- a parent in another manual -- and after 64
steps, so a cycle in a malformed manual cannot loop forever."
  (let ((result nil)
        (current name)
        (seen nil)
        (limit 64))
    (while (and current (> limit 0) (not (member current seen)))
      (let ((node (gethash current index)))
        (if (null node)
            (setq current nil)
          (push node result)
          (push current seen)
          (setq current (plist-get node :parent))
          (setq limit (1- limit)))))
    (nreverse result)))

;;; Records

(defun info-search--id (target node)
  "Return the stable identity of NODE in the manual TARGET.

The identity is the target and the node name joined by a separator that
cannot occur in either, shortened and given a hash suffix when it would
exceed Xapian's term length limit."
  (let ((id (concat target info-search--id-separator node)))
    (if (<= (length id) info-search--max-id)
        id
      (concat target info-search--id-separator
              (substring node 0 32) "-"
              (substring (secure-hash 'sha1 node) 0 16)))))

(defun info-search--manual-terms (target label)
  "Return the identifiers the manual TARGET can be found by.

The target is the name an Info reader accepts, `(eintr)' rather than
\"Emacs Lisp Intro\"; the label is what the dir menu calls it; the leaf
is the target's last path component; and the base is the target with its
language suffix removed, so `manual:guix' finds `guix.es'.  Indexing the
label is what makes `manual:Emacs Lisp Intro' work even though no Info
reader would accept that name."
  (delete-dups
   (list target label
         (file-name-nondirectory target)
         (info-search--manual-base target))))

(defun info-search--record (label target node lineage)
  "Return a record plist for NODE of the manual TARGET.

LABEL is the manual's dir label and LINEAGE the node's ancestors from
the root down to the node itself.  Every node in the lineage contributes
its name and title under `node:' and its chapter number under
`chapter:', which is what makes those prefixes reach down the tree; the
node's own name and title, and its body and menus, are indexed
unprefixed as well.

`:info-label' is the dir label, kept for display: it is the manual's long
name, \"Emacs Lisp Intro\" where the target is `eintr'."
  (let ((names (delq nil (mapcar (lambda (nd) (plist-get nd :name)) lineage)))
        (titles (delq nil (mapcar (lambda (nd) (plist-get nd :title)) lineage)))
        (numbers (delq nil (mapcar (lambda (nd) (plist-get nd :number)) lineage))))
    (list :id (info-search--id target (plist-get node :name))
          :manual (info-search--manual-terms target label)
          :node (delete-dups (append names titles))
          :chapter (delete-dups numbers)
          :language (or (info-search--language target)
                        info-search-default-language)
          :menu (plist-get node :menus)
          :body (plist-get node :body)
          :info-name (plist-get node :name)
          :info-title (plist-get node :title)
          :info-manual target
          :info-label label
          :info-node (plist-get node :name)
          :info-language (or (info-search--language target)
                             info-search-default-language))))

(defun info-search--records (label target text)
  "Return the record plists for the nodes of TEXT, in reading order.

LABEL is the manual's dir label and TARGET the name Info accepts."
  (let* ((nodes (info-search--nodes text label target))
         (index (make-hash-table :test #'equal))
         (records nil))
    (dolist (node nodes)
      (puthash (plist-get node :name) node index))
    (dolist (node nodes)
      (push (info-search--record label target node
                                 (info-search--lineage index
                                                       (plist-get node :name)))
            records))
    (nreverse records)))

;;; The field spec
;;
;; The four fields with an empty prefix are not queryable by name; the
;; module never registers a prefix for them.  They exist because a
;; document can only be indexed from the plist it is given, so the keys a
;; bare word should search have to be named in the spec somewhere.  Two of
;; them read the same keys as the `body:' and `menu:' fields, so those
;; values are stored once and indexed twice.
;;
;; `title:' is an exact alias for `node:', `section:' for `chapter:' and
;; `lang:' for `language:'.  Each alias is a second entry naming the same
;; key and prefix, so the alias is exact rather than approximate; the cost
;; is that the value is indexed twice, which for a handful of words per
;; node is not worth a special case.

(defconst info-search-fields
  '((:name "manual" :key "manual" :prefix "XM" :index text)
    (:name "node" :key "node" :prefix "XN" :index text)
    (:name "title" :key "node" :prefix "XN" :index text)
    (:name "chapter" :key "chapter" :prefix "XC" :index text)
    (:name "section" :key "chapter" :prefix "XC" :index text)
    (:name "language" :key "language" :prefix "XL" :index exact :query filter)
    (:name "lang" :key "language" :prefix "XL" :index exact :query filter)
    (:name "menu" :key "menu" :prefix "XE" :index text)
    (:name "body" :key "body" :prefix "XB" :index text)
    (:name "info-name" :key "info-name" :prefix "" :index text)
    (:name "info-title" :key "info-title" :prefix "" :index text)
    (:name "body-text" :key "body" :prefix "" :index text)
    (:name "menu-text" :key "menu" :prefix "" :index text))
  "Field spec for the Info index.

`title:' is an alias for `node:', `section:' for `chapter:' and `lang:'
for `language:'; each pair reads the same key, so the alias is exact
rather than approximate.  `language:' is a filter rather than a weighted
term, so it narrows a search without affecting the ranking.  Nothing sets
`:stem', which the module ignores in any case: text fields are stemmed
when their prefix is empty and left alone when it is not.")

;;; The update manifest
;;
;; An alist of TARGET to (FILE MTIME SIZE), so `info-search-update' can
;; tell which manuals need reading again.

(defun info-search--serialize (object)
  "Serialise OBJECT for storage, ignoring `print-length' and `print-level'."
  (let ((print-length nil)
        (print-level nil)
        (print-circle nil))
    (prin1-to-string object)))

(defun info-search--manifest (db)
  "Return DB's manifest: an alist of TARGET to (FILE MTIME SIZE)."
  (let ((raw (xapian-metadata db info-search--manifest-key)))
    (if raw (car (read-from-string raw)) nil)))

(defun info-search--set-manifest (db manifest)
  "Record MANIFEST in DB's metadata."
  (xapian-set-metadata db info-search--manifest-key
                       (info-search--serialize manifest)))

(defun info-search--signature (file)
  "Return (FILE MTIME SIZE) for FILE, or nil."
  (when file
    (let ((attributes (file-attributes file)))
      (list file
            (file-attribute-modification-time attributes)
            (file-attribute-size attributes)))))

(defun info-search--ids-by-manual (ids)
  "Group IDS into a hash table of manual to that manual's node ids."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (id ids)
      (let ((separator (string-match info-search--id-separator id)))
        (when separator
          (let ((target (substring id 0 separator)))
            (puthash target (cons id (gethash target table)) table)))))
    table))

;;; Indexing

(defun info-search--index-manual (db label target text)
  "Index the nodes of TEXT, the manual TARGET, into DB.

Returns the number of nodes indexed."
  (let ((records (info-search--records label target text)))
    (dolist (record records)
      (xapian-add db record))
    (xapian-flush db)
    (length records)))

;;;###autoload
(defun info-search-reindex ()
  "Wipe and rebuild the Info index."
  (interactive)
  (when (file-exists-p info-search-database-directory)
    (delete-directory info-search-database-directory t))
  (setq info-search-db (xapian-open info-search-database-directory t))
  (xapian-set-fields info-search-db info-search-fields)
  (let* ((roots (info-search--roots))
         (manuals (info-search--manuals roots))
         (nodes 0)
         (seen 0)
         (total (length manuals))
         (start (float-time))
         (manifest nil))
    (setq info-search--render-errors nil)
    (dolist (entry manuals)
      (setq seen (1+ seen))
      (let ((label (car entry))
            (target (cdr entry)))
        (message "Reading Info manuals: %d/%d (%s)" seen total target)
        (let ((text (info-search--render-entry label target)))
          (cond
           ((null text)
            (push (cons target "info produced nothing")
                  info-search--render-errors))
           (t
            (let ((count (info-search--index-manual
                          info-search-db label target text)))
              (if (zerop count)
                  (push (cons target "no nodes found")
                        info-search--render-errors)
                (setq nodes (+ nodes count))
                (push (cons target (info-search--signature
                                    (info-search--manual-file target roots)))
                      manifest))))))))
    (info-search--set-manifest info-search-db (nreverse manifest))
    (xapian-flush info-search-db)
    (info-search--report nodes (length manifest) (- (float-time) start))))

(defun info-search--report (nodes manuals elapsed)
  "Message a summary of an indexing run."
  (let ((errors (length info-search--render-errors)))
    (if (zerop errors)
        (message "Info index: %d node(s) from %d manual(s) in %.0fs"
                 nodes manuals elapsed)
      (message "Info index: %d node(s) from %d manual(s) in %.0fs; %d could not be read, first: %s %s"
               nodes manuals elapsed errors
               (car (car info-search--render-errors))
               (cdr (car info-search--render-errors))))))

;;;###autoload
(defun info-search-update ()
  "Refresh the Info index, re-reading only the manuals that changed.

A manual is re-read when the file Info resolves it to has a different
size or modification time from the manifest.  Manuals that have
disappeared are removed from the index."
  (interactive)
  (unless (file-exists-p info-search-database-directory)
    (user-error "No Info index yet; run M-x info-search-reindex"))
  (let* ((db (info-search--db))
         (roots (info-search--roots))
         (old (info-search--manifest db))
         (manuals (info-search--manuals roots))
         (existing (info-search--ids-by-manual (xapian-ids db)))
         (manifest nil)
         (reread 0)
         (kept 0)
         (nodes 0)
         (start (float-time)))
    (setq info-search--render-errors nil)
    (dolist (entry manuals)
      (let* ((label (car entry))
             (target (cdr entry))
             (signature (info-search--signature
                         (info-search--manual-file target roots)))
             (previous (cdr (assoc target old))))
        (if (and previous (equal signature previous))
            (progn
              (setq kept (1+ kept))
              (push (cons target previous) manifest))
          (let ((text (info-search--render-entry label target)))
            (if (null text)
                (push (cons target "info produced nothing")
                      info-search--render-errors)
              ;; Drop this manual's old nodes before re-adding them,
              ;; since a node that has gone would otherwise linger.
              (dolist (id (gethash target existing))
                (xapian-delete db id))
              (setq nodes (+ nodes (info-search--index-manual
                                    db label target text)))
              (setq reread (1+ reread))
              (push (cons target signature) manifest))))))
    ;; Manuals that are no longer listed at all.
    (let ((gone nil))
      (maphash (lambda (target _ids)
                 (unless (assoc target manifest)
                   (push target gone)))
               existing)
      (dolist (target gone)
        (dolist (id (gethash target existing))
          (xapian-delete db id))))
    (xapian-flush db)
    (info-search--set-manifest db (nreverse manifest))
    (xapian-flush db)
    (message "Info index: %d manual(s) re-read (%d nodes), %d unchanged in %.0fs"
             reread nodes kept (- (float-time) start))))

(defun info-search--db ()
  "Return the search database, or signal if it has not been indexed."
  (cond
   (info-search-db info-search-db)
   ((not (file-exists-p info-search-database-directory))
    (user-error "No Info index yet; run M-x info-search-reindex"))
   (t
    (setq info-search-db (xapian-open info-search-database-directory t))
    (when (zerop (xapian-doccount info-search-db))
      (setq info-search-db nil)
      (user-error "The Info index is empty; run M-x info-search-reindex"))
    info-search-db)))

;;; Searching

;;;###autoload
(defun info-search (query)
  "Search the Info manuals for QUERY.

QUERY is a Xapian query string.  The prefixes are:

  manual:    the manual, by target, label or base name
  node:      a node's name, and every ancestor's; `title:' is an alias
  chapter:   a node's number, and every ancestor's; `section:' is an alias
  language:  the manual's language, as a two-letter code; `lang:' is an alias
  menu:      a node's menu
  body:      a node's text, minus its header line and menus

Because every node carries its ancestors' names and numbers, `node:' and
`chapter:' reach down the tree: `chapter:6' finds chapter 6 and
everything under it, and `node:regexp' finds the Regexp Search node and
every node beneath it.  A bare word searches the node's own name, title,
body and menus, and nothing else.

Every translation is indexed, so a query with no `language:' sees all of
them and `language:ko' narrows to Korean.  Language codes are lowercase,
and a regional variant is filed under its language, so `language:es'
finds a manual named `guix.es_ES'.

Results are collected asynchronously into a buffer named from the
database revision and the query.  Press \\[info-search-view-node] to
open the node in Info, or \\[xapian-revert-search] to search again."
  (interactive "sSearch Info: ")
  (let* ((db (info-search--db))
         (buffer (xapian-search db query nil #'info-search-results-mode
                                info-search-default-limit nil "info-search")))
    (with-current-buffer buffer
      (setq-local info-search--query query))
    (pop-to-buffer buffer)))

(defun info-search--query-words (query)
  "Return the searchable words of QUERY, longest first.

Field prefixes are stripped and the boolean operators dropped, so what
is left is the words a reader would look for in the node."
  (let ((words nil))
    (dolist (token (split-string query "[^[:alnum:]_'-]+" t))
      (unless (member token '("AND" "OR" "NOT" "XOR" "NEAR"))
        (let ((word (car (last (split-string token ":" t)))))
          (when (and word (>= (length word) 2))
            (push word words)))))
    (sort (delete-dups words) (lambda (a b) (> (length a) (length b))))))

(defun info-search--flatten (string)
  "Collapse runs of whitespace in STRING to single spaces."
  (string-trim (replace-regexp-in-string "[ \t\n\r]+" " " string)))

(defun info-search--snippet (text words width)
  "Return a WIDTH-character snippet of TEXT around the first match of WORDS.

WORDS is a list of candidate words, longest first.  Each is tried as
written and then as successively shorter prefixes, since the term that
matched may be a stem of the word typed.  When nothing matches literally,
the head of the text is shown instead."
  (if (or (null text) (null words) (string-empty-p text))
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
          (info-search--flatten (substring text 0 (min width (length text))))
        (let* ((half (/ width 2))
               (start (max 0 (- position half)))
               (end (min (length text) (+ start width))))
          (concat (if (> start 0) "..." "")
                  (info-search--flatten (substring text start end))
                  (if (< end (length text)) "..." "")))))))

(defun info-search--node-text (data)
  "Return a displayable form of the node described by DATA."
  (let ((name (plist-get data :info-name))
        (title (plist-get data :info-title))
        (body (plist-get data :body))
        (menus (plist-get data :menu)))
    (concat (format "Node: %s\n" (or name ""))
            (if (and title (not (string-empty-p title)))
                (format "\n%s\n%s\n" title (make-string (length title) ?*))
              "")
            "\n"
            (or body "")
            (if (and menus (not (string-empty-p menus)))
                (format "\n%s\n" menus)
              ""))))

;;; Opening a node

(defun info-search--open-node (names node)
  "Open NODE from the first of NAMES that Info can find.

NAMES is tried in order.  Returns the name that worked, or nil, so the
caller can say what was tried.  Each name is used as the file part of an
Info reference, `(NAME)NODE'; Info splits that at the first close paren,
so a node name containing one is still passed through intact."
  (let ((opened nil))
    (while (and names (not opened))
      (let ((name (car names)))
        (condition-case nil
            (progn
              (info (format "(%s)%s" name node))
              (setq opened name))
          (error nil)))
      (setq names (cdr names)))
    opened))

(defun info-search-view-node ()
  "Show the node of the result at point in Info itself.

Info is asked for the manual by target first and then by its dir label,
because a dir entry whose label and file differ in case resolves for
neither spelling first tried.  When Info cannot find the node -- which
happens for a manual on `info-search-roots' that is not on INFOPATH --
the text the index stored is shown instead, so the match is still
visible."
  (interactive)
  (let* ((id (tabulated-list-get-id))
         (result (seq-find (lambda (r) (equal (plist-get r :id) id))
                           xapian-results)))
    (unless result
      (user-error "No node on this line"))
    (let* ((data (plist-get result :data))
           (node (plist-get data :info-node))
           (names (delq nil (delete-dups
                             (list (plist-get data :info-manual)
                                   (plist-get data :info-label))))))
      (unless (info-search--open-node names node)
        (info-search-show-snapshot)
        (message "Info cannot find (%s)%s; showing the indexed text"
                 (or (car names) "?") node)))))

(defun info-search-show-snapshot ()
  "Show the text of the node at point as the index stored it.

This is what was searched, so it is the way to see why a node matched
when the rendered page looks different, or to read a node whose manual
Info cannot reach."
  (interactive)
  (let* ((id (tabulated-list-get-id))
         (result (seq-find (lambda (r) (equal (plist-get r :id) id))
                           xapian-results)))
    (unless result
      (user-error "No node on this line"))
    (let* ((data (plist-get result :data))
           (buffer (get-buffer-create
                    (format "*info indexed: %s %s*"
                            (or (plist-get data :info-label)
                                (plist-get data :info-manual) "")
                            (or (plist-get data :info-node) "")))))
      (with-current-buffer buffer
        (special-mode)
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (info-search--node-text data))
          (goto-char (point-min))
          (let ((best nil))
            (save-excursion
              (dolist (word (info-search--query-words (or info-search--query "")))
                (goto-char (point-min))
                (when (search-forward word nil t)
                  (let ((position (match-beginning 0)))
                    (when (or (not best) (< position best))
                      (setq best position))))))
            (goto-char (or best (point-min))))))
      (pop-to-buffer buffer))))

;;; Explaining a manual's presence or absence

;;;###autoload
(defun info-search-inspect (manual word)
  "Report why MANUAL does or does not index, and where WORD appears in it.

MANUAL is a manual target such as \"emacs\" or \"eintr\".  The buffer
reports which roots hold a dir file and how many manual references each
contributed, what the dir files say about MANUAL, what language it is
filed under, whether `info' can render it, how many nodes that produced,
and the first node whose text contains WORD.  Those are the things that
have to be true for a search to find the node, and the report says which
one is false."
  (interactive "sManual: \nsWord to look for: ")
  (let* ((roots (info-search--roots))
         (entries (apply #'append (mapcar #'info-search--dir-entries roots)))
         (buffer (get-buffer-create "*info-search-inspect*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "Manual: %s\nWord: %s\n" manual word))
        (insert (format "Language: %s\n\n"
                        (or (info-search--language manual)
                            (format "%s (no suffix; filed as %s)"
                                    info-search-default-language
                                    info-search-default-language))))
        (insert "Roots, with the manual references each dir file lists:\n")
        (dolist (root roots)
          (insert (format "  %-52s %d\n" root
                          (length (info-search--dir-entries root)))))
        (insert (format "\nWhat the dir files say about %s:\n" manual))
        (let ((found (seq-filter
                      (lambda (entry)
                        (or (equal (car entry) manual)
                            (equal (cdr entry) manual)))
                      entries)))
          (if found
              (dolist (entry found)
                (insert (format "  label %s, target %s\n"
                                (car entry) (cdr entry))))
            (insert "  nothing\n")))
        (insert "\nThe file Info resolves it to, and what rendering gives:\n")
        (insert (format "  file:          %s\n"
                        (or (info-search--manual-file manual roots) "not found")))
        (setq info-search--render-errors nil)
        (let ((text (info-search--render manual)))
          (if (null text)
              (insert "  rendered:      NO, info produced nothing\n")
            (let* ((label (or (car (rassoc manual entries)) manual))
                   (nodes (info-search--nodes text label manual))
                   (hit (seq-find (lambda (node)
                                    (string-match-p (regexp-quote word)
                                                    (plist-get node :text)))
                                  nodes)))
              (insert (format "  rendered:      yes, %d node(s)\n"
                              (length nodes)))
              (insert (format "  word appears:  %s\n"
                              (if hit
                                  (format "yes, in node \"%s\""
                                          (plist-get hit :name))
                                "NO")))
              (when hit
                (let* ((node-text (plist-get hit :text))
                       (position (string-match (regexp-quote word) node-text)))
                  (insert (format "  context:       ...%s...\n"
                                  (info-search--flatten
                                   (substring node-text
                                              (max 0 (- position 30))
                                              (min (length node-text)
                                                   (+ position 60)))))))))))
        (special-mode))
      (display-buffer buffer))))

;;; Results buffer

(defun info-search--row (result query)
  "Turn RESULT into a `tabulated-list' entry, with a snippet for QUERY."
  (let* ((data (plist-get result :data))
         (text (concat (or (plist-get data :info-title) "")
                       "\n"
                       (or (plist-get data :body) "")
                       "\n"
                       (or (plist-get data :menu) ""))))
    (list (plist-get result :id)
          (vector (or (plist-get data :info-label) "")
                  (format "(%s)%s"
                          (or (plist-get data :info-manual) "")
                          (or (plist-get data :info-node) ""))
                  (or (plist-get data :info-language) "")
                  (format "%.2f" (plist-get result :score))
                  (info-search--snippet text
                                        (info-search--query-words query)
                                        info-search-snippet-width)))))

(defun info-search-render ()
  "Render `xapian-results' into the current buffer as a table.

The columns are the manual's long name from the dir file, the node as
`(target)name', the language, the score, and a snippet of the matched
text.  The node column is a string Info accepts, so it can be handed to
`info' directly."
  (setq-local tabulated-list-format
              (vector (list "Manual" 26 t)
                      (list "Node" 34 t)
                      (list "Lang" 5 t)
                      (list "Score" 7 t)
                      (list "Match" info-search-snippet-width nil)))
  (setq-local tabulated-list-entries
              (mapcar (lambda (result)
                        (info-search--row result (or info-search--query "")))
                      xapian-results))
  (tabulated-list-init-header)
  (tabulated-list-print t))

(defvar-keymap info-search-results-mode-map
  :parent xapian-results-mode-map
  "RET" #'info-search-view-node
  "v"   #'info-search-show-snapshot)

(define-derived-mode info-search-results-mode xapian-results-mode "Info-Search"
  "Major mode for `info-search' results.

\\<info-search-results-mode-map>\\
\\[info-search-view-node] opens the node at point in Info.
\\[info-search-show-snapshot] shows the text the index stored instead.
\\[xapian-revert-search] runs the search again from scratch."
  (setq-local xapian-results-render-function #'info-search-render)
  (setq-local header-line-format
              '(:eval (format " Info search: %s " (or info-search--query "")))))

(provide 'info-search)
;;; info-search.el ends here
