;;; xapian.el --- generic Xapian indexes for Emacs data  -*- lexical-binding: t; -*-

;; Version: 0.3
;; Package-Requires: ((emacs "31.1"))
;; Keywords: data, search, hypermedia

;;; Commentary:

;; A small, SQLite-flavoured interface to Xapian.
;;
;;   (setq db (xapian-open "~/.cache/my-index" t))
;;   (xapian-set-fields db
;;                      '((:name "text" :prefix ""  :index text :stem t)
;;                        (:name "name" :prefix "P" :index substring)))
;;   (xapian-add db '(:id "foo" :name "foo" :text "The quick brown fox."))
;;   (xapian-flush db)
;;   (pop-to-buffer (xapian-search db "brown fox"))
;;
;; A field spec says how each plist key is indexed and queried:
;;
;;   :name     the prefix the user types in a query
;;   :key      the plist key to read (defaults to :name)
;;   :prefix   the Xapian term prefix; "" means unprefixed text
;;   :index    exact | text | substring
;;   :query    content (a weighted term) | filter (ANDed boolean term)
;;   :slot     also store the value in this value slot, for sorting
;;
;; The spec is stored in the database's metadata, so it travels with
;; the file.  `xapian-open' reads it back; `xapian-set-fields' writes
;; it.  Changing the spec invalidates the index, so reindex afterwards.
;;
;; Records are plists.  The only required key is :id, which doubles as
;; the identity used by `xapian-add' (replace) and `xapian-delete'.
;; The whole plist is stored verbatim and returned under :data.
;;
;; Searches are asynchronous.  Each (database, revision, query, sort)
;; tuple maps to one buffer, named after the tool that made the search,
;; so a man page search lands in `*man-search:1a2b3c4d*' and an Info
;; search in `*info-search:5e6f7a8b*'.  Repeating a search returns the
;; existing buffer; pass FORCE to run it again.  Every search made in a
;; session is listed by `xapian-search-history', whatever tool made it.
;;
;; This file is backed by a C++ dynamic module.  `xapian-module.cc' and
;; the `Makefile' are expected alongside it, and the module is compiled
;; on first use if it is missing or older than its source.  The build
;; needs a C++ compiler, Xapian's development files, and pkg-config;
;; its output goes to the `*xapian-build*' buffer.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defgroup xapian nil
  "Generic Xapian indexes for Emacs data."
  :group 'data
  :prefix "xapian-")

(defcustom xapian-default-limit 200
  "Default maximum number of search results."
  :type 'natnum)

(defcustom xapian-results-hook nil
  "Hook run in a results buffer once a search has finished."
  :type 'hook)

(defconst xapian-default-stemmer "english"
  "Stemmer used when a database does not name one.")

(defconst xapian-default-fields
  '((:name "text"   :prefix ""  :index text      :stem t)
    (:name "title"  :prefix "S" :index text)
    (:name "name"   :prefix "P" :index substring)
    (:name "author" :prefix "A" :index text)
    (:name "date"   :prefix "D" :index exact :slot 2)
    (:name "tag"    :prefix "X" :index text)
    (:name "type"   :prefix "K" :index exact :query filter :slot 1))
  "Field spec used for a database that has none of its own.

`text' is the unprefixed free-text field, queried with bare words.")

(defvar xapian--databases (make-hash-table :test #'eq)
  "Map of open database handles to the path they were opened from.

Used only to give a search a readable database name in
`xapian-search-history'; a handle that is missing from it is named by
its UUID instead.")

(defvar-local xapian-database nil
  "The database this buffer's results came from.")
(defvar-local xapian-query nil
  "The query this buffer's results came from.")
(defvar-local xapian-sort nil
  "The sort spec this buffer's results were ordered by, or nil.")
(defvar-local xapian-search-key nil
  "Hash identifying this buffer's (database, query, sort) tuple.")
(defvar-local xapian-limit nil
  "Result limit used for this buffer.")
(defvar-local xapian-results nil
  "List of (:id ID :score SCORE :data PLIST) results, best first.")
(defvar-local xapian-results-render-function #'xapian-default-render
  "Function of no arguments that fills the results buffer.")

(defvar-local xapian--process nil
  "Connection carrying this buffer's results.")
(defvar-local xapian--socket nil
  "Unix socket path used by this buffer's current search.")
(defvar-local xapian--raw "")
(defvar-local xapian--needed nil)
(defvar-local xapian--pending-score nil)
(defvar-local xapian--done nil)

;;; Module loading and building

(defcustom xapian-module-file
  (expand-file-name "xapian-module"
                    (file-name-directory (or load-file-name
                                             buffer-file-name
                                             default-directory)))
  "Base name, without extension, of the compiled Xapian module.

`xapian-module.cc' and the `Makefile' are expected to sit next to
this file, and the compiled module is written to the same directory."
  :type 'file)

(defcustom xapian-build-command "make"
  "Shell command that builds the Xapian module.

Run in the directory holding `xapian-module.cc'.  The build needs a
C++ compiler, Xapian's development files, and pkg-config."
  :type 'string)

(defun xapian--module-directory ()
  "Directory holding the module's source and binary."
  (file-name-directory xapian-module-file))

(defun xapian--module-binary ()
  "Path of the compiled module."
  (concat xapian-module-file module-file-suffix))

(defun xapian--module-up-to-date-p ()
  "Non-nil if the compiled module is present and newer than its source."
  (let ((binary (xapian--module-binary))
        (source (expand-file-name "xapian-module.cc"
                                  (xapian--module-directory))))
    (and (file-exists-p binary)
         (or (not (file-exists-p source))
             (file-newer-than-file-p binary source)))))

(defun xapian--build-module ()
  "Compile the module, signalling an error if the build fails.

The build's output goes to the `*xapian-build*' buffer, which is
displayed when the command fails."
  (let* ((dir (xapian--module-directory))
         (default-directory dir)
         (buffer (get-buffer-create "*xapian-build*")))
    (unless (file-exists-p (expand-file-name "Makefile" dir))
      (user-error "Cannot build the Xapian module: no Makefile in %s" dir))
    (with-current-buffer buffer
      (erase-buffer)
      (insert (format "Building the Xapian module in %s\n\n" dir)))
    (let ((status (call-process shell-file-name nil buffer nil
                                shell-command-switch xapian-build-command)))
      (unless (and (integerp status) (zerop status))
        (display-buffer buffer)
        (user-error "Xapian module build failed; see buffer %s"
                    (buffer-name buffer))))))

(defun xapian--ensure-module ()
  "Load the dynamic module, compiling it first if it is missing or stale."
  (unless (fboundp 'xapian--open)
    (unless (xapian--module-up-to-date-p)
      (message "Building the Xapian module...")
      (xapian--build-module))
    (module-load (xapian--module-binary))))

;;; Serialisation

(defun xapian--serialize (plist)
  "Serialise PLIST for storage, ignoring `print-length' and `print-level'."
  (let ((print-length nil)
        (print-level nil)
        (print-circle nil))
    (prin1-to-string plist)))

;;; Fields

(defconst xapian--fields-key "xapian.fields")
(defconst xapian--stemmer-key "xapian.stemmer")

;;;###autoload
(defun xapian-open (path &optional create)
  "Open the Xapian database at PATH, creating it if CREATE is non-nil.

The database's field spec and stemmer are read from its metadata; a
database that has none gets `xapian-default-fields'.  Change them with
`xapian-set-fields'."
  (xapian--ensure-module)
  (let* ((handle (xapian--open path create))
         (spec (xapian-metadata handle xapian--fields-key))
         (stem (or (xapian-metadata handle xapian--stemmer-key)
                   xapian-default-stemmer))
         (fields (if spec
                     (car (read-from-string spec))
                   xapian-default-fields)))
    (puthash handle path xapian--databases)
    (xapian--set-fields handle fields stem)
    (unless spec
      (xapian-set-fields handle xapian-default-fields stem))
    handle))

;;;###autoload
(defun xapian-set-fields (db fields &optional stemmer)
  "Declare DB's field spec and stemmer, and remember them in the database.

FIELDS is a list of field plists; see the Commentary.  Changing the
spec changes which terms documents carry, so existing documents become
stale: reindex after calling this."
  (xapian-set-metadata db xapian--fields-key (xapian--serialize fields))
  (xapian-set-metadata db xapian--stemmer-key
                       (or stemmer xapian-default-stemmer))
  (xapian--set-fields db fields (or stemmer xapian-default-stemmer))
  (xapian-flush db)
  fields)

(defun xapian-fields (db)
  "Return DB's field spec."
  (let ((spec (xapian-metadata db xapian--fields-key)))
    (if spec (car (read-from-string spec)) xapian-default-fields)))

(defun xapian-stemmer (db)
  "Return DB's stemmer name."
  (or (xapian-metadata db xapian--stemmer-key) xapian-default-stemmer))

(defun xapian-database-path (db)
  "Return the path DB was opened from, or nil if it is not known."
  (gethash db xapian--databases))

;;; Parsing the result stream

(defun xapian--push-result (data score)
  "Record one result, DATA being the stored prin1'd plist."
  (let* ((plist (car (read-from-string (decode-coding-string data 'utf-8))))
         (entry (list :id (plist-get plist :id)
                      :score score
                      :data plist)))
    (setq xapian-results (nconc xapian-results (list entry)))))

(defun xapian--parse ()
  "Consume as much of `xapian--raw' as forms complete records."
  (catch 'done
    (while t
      (if xapian--needed
          (if (>= (length xapian--raw) xapian--needed)
              (let ((data (substring xapian--raw 0 xapian--needed)))
                (setq xapian--raw (substring xapian--raw xapian--needed))
                (setq xapian--needed nil)
                (xapian--push-result data xapian--pending-score))
            (throw 'done nil))
        (let ((nl (string-match "\n" xapian--raw)))
          (if (not nl)
              (throw 'done nil)
            (let ((line (substring xapian--raw 0 nl)))
              (setq xapian--raw (substring xapian--raw (1+ nl)))
              (cond
               ((string= line "END")
                (xapian--finish)
                (throw 'done nil))
               ((string-prefix-p "ERROR\t" line)
                (xapian--fail (substring line 6))
                (throw 'done nil))
               (t
                (let ((tab (string-match "\t" line)))
                  (when tab
                    (setq xapian--pending-score
                          (string-to-number (substring line 0 tab)))
                    (setq xapian--needed
                          (string-to-number (substring line (1+ tab)))))))))))))))

(defun xapian--filter (proc chunk)
  "Process filter collecting CHUNK from the search PROC."
  (when (buffer-live-p (process-buffer proc))
    (with-current-buffer (process-buffer proc)
      (setq xapian--raw (concat xapian--raw chunk))
      (xapian--parse))))

(defun xapian--sentinel (proc _event)
  "Sentinel that finalises the buffer when the search socket closes."
  (when (buffer-live-p (process-buffer proc))
    (with-current-buffer (process-buffer proc)
      (unless xapian--done
        (xapian--parse)
        (unless xapian--done
          (xapian--finish)))
      (when (and xapian--socket (file-exists-p xapian--socket))
        (ignore-errors (delete-file xapian--socket))))))

(defun xapian--render ()
  "Redraw the results buffer."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (funcall xapian-results-render-function)
    (goto-char (point-min))))

(defun xapian--finish ()
  "Mark this buffer's search as complete."
  (unless xapian--done
    (setq xapian--done t)
    (xapian--render)
    (run-hooks 'xapian-results-hook)))

(defun xapian--fail (message)
  "Report MESSAGE and stop."
  (setq xapian--done t)
  (let ((inhibit-read-only t))
    (goto-char (point-max))
    (insert (format "\nXapian error: %s\n" message)))
  (message "Xapian error: %s" message))

;;; Rendering

(defun xapian-default-render ()
  "Default renderer: the raw result plists, pretty printed."
  (insert (format "Query: %s\n" xapian-query))
  (insert (format "Database: %s (revision %s)\n"
                  (xapian-uuid xapian-database)
                  (xapian-revision xapian-database)))
  (insert (format "Results: %d\n\n" (length xapian-results)))
  (dolist (result xapian-results)
    (pp result (current-buffer))
    (insert "\n")))

(defvar-keymap xapian-results-mode-map
  :parent special-mode-map
  "g" #'xapian-revert-search)

(define-derived-mode xapian-results-mode special-mode "Xapian"
  "Major mode for Xapian search result buffers.
The results themselves are in the buffer-local variable `xapian-results'."
  (setq-local xapian-results-render-function #'xapian-default-render)
  (setq-local revert-buffer-function #'xapian-revert-search))

;;; Sorting

(defun xapian--sort-args (sort)
  "Turn SORT into (MODE SLOT REVERSE) for the module.

SORT is one of:

  nil                  order by relevance, the default
  SLOT                 an integer value slot; sort by it, ascending
  (SLOT . REVERSE)     a cons; REVERSE non-nil sorts descending
  (:slot SLOT ...)     a plist, additionally understanding
                       :reverse and :relevance (value, then relevance)

Value slots are populated by the :slot key of a field spec.  Records
with no value in the slot sort as the empty string, so they cluster at
one end rather than scattering."
  (cond
   ((null sort) (list "relevance" -1 nil))
   ((integerp sort) (list "value" sort nil))
   ((and (consp sort) (integerp (car sort)))
    (list "value" (car sort) (cdr sort)))
   ((listp sort)
    (let ((slot (plist-get sort :slot))
          (reverse (plist-get sort :reverse))
          (relevance (plist-get sort :relevance)))
      (unless (integerp slot)
        (error "Xapian sort spec needs an integer :slot: %S" sort))
      (list (if relevance "value_then_relevance" "value") slot reverse)))
   (t (error "Invalid Xapian sort spec: %S" sort))))

;;; Search history
;;
;; Every search made this session, whatever tool made it.  The list is
;; in memory only: it is a record of what you did, not of what is in any
;; database, so it does not outlive Emacs.

(defconst xapian-searches-buffer-name "*xapian-searches*"
  "Name of the buffer listing this session's Xapian searches.")

(defvar xapian--search-history nil
  "Searches performed this session, most recent first.

Each entry is a plist with :query, :name, :database, :sort, :key,
:buffer and :time.  Entries are keyed by :key, so repeating a search
moves its entry to the front rather than adding a duplicate.  Display
the list with \\[xapian-search-history].")

(defun xapian-searches--entries ()
  "Return `tabulated-list-entries' for `xapian--search-history'."
  (mapcar (lambda (entry)
            (let ((key (plist-get entry :key)))
              (list key
                    (vector (or (plist-get entry :query) "")
                            (or (plist-get entry :name) "")
                            (or (plist-get entry :database) "")
                            (substring key 0 8)))))
          xapian--search-history))

(defun xapian-searches-refresh (&rest _)
  "Rebuild the current buffer from `xapian--search-history'."
  (setq tabulated-list-entries (xapian-searches--entries))
  (tabulated-list-print t))

(defun xapian-searches-visit ()
  "Show the results buffer of the search on the current line."
  (interactive)
  (let* ((key (tabulated-list-get-id))
         (entry (cl-find key xapian--search-history
                         :key (lambda (e) (plist-get e :key))
                         :test #'equal)))
    (unless entry
      (user-error "No search on this line"))
    (let ((buffer (get-buffer (plist-get entry :buffer))))
      (unless buffer
        (user-error "That search's results buffer no longer exists"))
      (pop-to-buffer buffer))))

(defvar-keymap xapian-searches-mode-map
  :parent tabulated-list-mode-map
  "RET" #'xapian-searches-visit
  "g"   #'xapian-searches-refresh)

(define-derived-mode xapian-searches-mode tabulated-list-mode "Xapian-Searches"
  "Major mode listing the Xapian searches performed this session.

\\<xapian-searches-mode-map>\\
\\[xapian-searches-visit] shows the results buffer for the search at point.
\\[xapian-searches-refresh] refreshes the list.

The Hash column is the same eight characters that name the search's
results buffer, so `*man-search:1a2b3c4d*' is the search whose hash
reads `1a2b3c4d' here."
  (setq tabulated-list-format
        [("Query" 40 t)
         ("Tool" 14 t)
         ("Database" 40 t)
         ("Hash" 8 t)])
  (setq-local revert-buffer-function #'xapian-searches-refresh)
  (tabulated-list-init-header)
  (xapian-searches-refresh))

;;;###autoload
(defun xapian-search-history ()
  "Display the Xapian searches performed in this session.

This lists every search, whichever tool made it, most recent first.
The list refreshes itself as new searches are made."
  (interactive)
  (let ((buffer (get-buffer-create xapian-searches-buffer-name)))
    (with-current-buffer buffer
      (xapian-searches-mode))
    (pop-to-buffer buffer)))

(defun xapian--record-search (db query sort name key buffer)
  "Note that QUERY was searched against DB, producing BUFFER.

NAME is the tool that made the search, used both for the results
buffer's name and for the history's Tool column."
  (let ((entry (list :query query
                     :name name
                     :database (or (gethash db xapian--databases)
                                   (ignore-errors (xapian-uuid db))
                                   "")
                     :sort sort
                     :key key
                     :buffer buffer
                     :time (current-time))))
    (setq xapian--search-history
          (cons entry
                (cl-remove key xapian--search-history
                           :key (lambda (e) (plist-get e :key))
                           :test #'equal)))
    (when-let* ((live (get-buffer xapian-searches-buffer-name)))
      (with-current-buffer live
        (when (derived-mode-p 'xapian-searches-mode)
          (xapian-searches-refresh))))))

;;; Searching

(defun xapian--search-key (db query sort)
  "Hash identifying a search of QUERY against DB with SORT."
  (secure-hash 'sha1 (format "%s\0%d\0%s\0%S"
                             (xapian-uuid db)
                             (xapian-revision db)
                             query sort)))

(defun xapian--restart (limit)
  "Kick off a fresh search in the current buffer."
  (when (process-live-p xapian--process)
    (delete-process xapian--process))
  (when (and xapian--socket (file-exists-p xapian--socket))
    (ignore-errors (delete-file xapian--socket)))
  (let ((inhibit-read-only t))
    (erase-buffer))
  (setq xapian-results nil
        xapian--raw ""
        xapian--needed nil
        xapian--pending-score nil
        xapian--done nil
        xapian-limit limit)
  (let ((sock (concat (file-name-as-directory temporary-file-directory)
                      (format "xapian-%d-%s.sock"
                              (emacs-pid)
                              (substring xapian-search-key 0 8))))
        (sort-args (xapian--sort-args xapian-sort)))
    (setq xapian--socket sock)
    (xapian--start-search xapian-database xapian-query limit sock
                          (nth 0 sort-args) (nth 1 sort-args) (nth 2 sort-args))
    (setq xapian--process
          (make-network-process
           :name (format "xapian-%s" (substring xapian-search-key 0 8))
           :family 'local
           :service sock
           :buffer (current-buffer)
           :filter #'xapian--filter
           :sentinel #'xapian--sentinel
           :coding 'binary
           :noquery t))))

(defun xapian-revert-search (&rest _)
  "Re-run this buffer's search from scratch."
  (interactive)
  (when xapian-database
    (xapian--restart (or xapian-limit xapian-default-limit))))

;;;###autoload
(defun xapian-search (db query &optional force mode limit sort name)
  "Search DB for QUERY, returning the results buffer.

QUERY is a Xapian query string; DB's field spec decides which prefixes
it understands.  The buffer is named from NAME, which defaults to
\"xapian\", and a hash of the database's UUID, its revision, QUERY and
SORT.  Pass the name of the tool making the search -- \"man-search\",
\"info-search\" -- so its buffers are recognisable and do not collide
with another tool's.  The same search always lands in the same buffer,
and a reindex invalidates stale ones.

If the buffer already exists it is returned unchanged; pass FORCE
non-nil to clear it and run the search again.

MODE, if given, is the major mode to use for a newly created buffer.
LIMIT defaults to `xapian-default-limit'.  SORT is a sort spec; see
`xapian--sort-args'.  It needs a value slot, which a field declares
with :slot.

Every search made is recorded, and `xapian-search-history' lists them
all together, whichever tool made them."
  (xapian--ensure-module)
  (let* ((name (or name "xapian"))
         (key (xapian--search-key db query sort))
         (buffer-name (format "*%s:%s*" name (substring key 0 8))))
    (xapian--record-search db query sort name key buffer-name)
    (if (and (not force) (get-buffer buffer-name))
        (get-buffer buffer-name)
      (let ((buf (get-buffer-create buffer-name)))
        (with-current-buffer buf
          ;; Establish the major mode first: `define-derived-mode'
          ;; kills buffer-local variables, so the setqs must follow.
          (unless (derived-mode-p 'xapian-results-mode)
            (funcall (or mode #'xapian-results-mode)))
          (setq xapian-query query
                xapian-database db
                xapian-sort sort
                xapian-search-key key)
          (xapian--restart (or limit xapian-default-limit)))
        buf))))

;;;###autoload
(defun xapian-close (db)
  "Commit DB and drop our reference to it.
The underlying handle is released once no Lisp value refers to it."
  (xapian-flush db))

(xapian--ensure-module)

(provide 'xapian)
;;; xapian.el ends here
