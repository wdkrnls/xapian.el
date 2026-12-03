;;; xapian-example.el --- example data for the Xapian module  -*- lexical-binding: t; -*-

;;; Commentary:

;; A miniature index of documented Emacs Lisp definitions, plus a
;; `tabulated-list-mode'-based results buffer, to exercise xapian.el.
;;
;;   M-x xapian-example-index        ; build the database
;;   M-x xapian-example-search       ; search it

;;; Code:

(require 'xapian)
(require 'seq)
(require 'subr-x)
(require 'tabulated-list)

(defcustom xapian-example-directory
  (expand-file-name "xapian-example-db" user-emacs-directory)
  "Where the example database lives."
  :type 'directory)

(defvar xapian-example-db nil
  "Handle for the example Xapian database.")

(defconst xapian-example-fields
  '((:name "text"   :key "body"   :prefix ""  :index text :stem t)
    (:name "title"  :key "title"  :prefix "S" :index text)
    (:name "name"   :key "title"  :prefix "P" :index substring)
    (:name "author" :key "author" :prefix "A" :index text)
    (:name "date"   :key "date"   :prefix "D" :index exact :slot 2)
    (:name "tag"    :key "tags"   :prefix "X" :index text)
    (:name "type"   :key "type"   :prefix "K" :index exact
                    :query filter :slot 1))
  "Field spec for the example database.

The example's plists use :body and :tags, so those fields carry an
explicit :key.  The `name' field indexes the title as substrings, so
`name:map' finds `mapcar' and `name:car' finds both `car' and
`mapcar'.  `type' is a filter, so `type:function' narrows the result
set rather than contributing to the ranking.")

(defvar xapian-example-data
  '((:id "car"
     :title "car"
     :type "function"
     :tags ("list" "accessor" "core")
     :author "Emacs Core"
     :date "2024-01-05"
     :body "Return the car of LIST.  If LIST is nil, return nil.
If LIST is not a cons cell, signal an error.  This is one of the
oldest primitives in the Lisp family.")

    (:id "cdr"
     :title "cdr"
     :type "function"
     :tags ("list" "accessor" "core")
     :author "Emacs Core"
     :date "2024-01-05"
     :body "Return the cdr of LIST.  If LIST is nil, return nil.
If LIST is not a cons cell, signal an error.")

    (:id "mapcar"
     :title "mapcar"
     :type "function"
     :tags ("list" "iteration" "core")
     :author "Emacs Core"
     :date "2024-03-11"
     :body "Apply FUNCTION to each element of SEQUENCE and make a list
of the results.  SEQUENCE may be a list, vector, bool-vector or string.")

    (:id "with-temp-buffer"
     :title "with-temp-buffer"
     :type "macro"
     :tags ("buffer" "editing" "core")
     :author "Emacs Core"
     :date "2024-02-02"
     :body "Execute BODY with a temporary buffer as the current buffer.
The buffer is killed after BODY finishes, whatever it returns.")

    (:id "cl-loop"
     :title "cl-loop"
     :type "macro"
     :tags ("control" "iteration" "cl-lib")
     :author "CL-Lib Maintainers"
     :date "2025-06-19"
     :body "The Common Lisp loop macro.  Supports for, while, until,
collect, sum, maximize, minimize and much more.  A general iteration
and accumulation facility.")

    (:id "tabulated-list-mode"
     :title "tabulated-list-mode"
     :type "major-mode"
     :tags ("ui" "buffer" "table")
     :author "Emacs Core"
     :date "2024-09-30"
     :body "Generic major mode for tabulated lists of entries.  Derive
from this mode and set `tabulated-list-format' and
`tabulated-list-entries' to get sortable, columnar output.")

    (:id "make-pipe-process"
     :title "make-pipe-process"
     :type "function"
     :tags ("process" "asynchronous")
     :author "Emacs Core"
     :date "2025-01-17"
     :body "Create and return a bidirectional pipe process.  Used to
connect a file descriptor, such as the read end of a pipe, to the
Emacs event loop with a filter and a sentinel.")

    (:id "module-load"
     :title "module-load"
     :type "function"
     :tags ("dynamic-module" "process")
     :author "Emacs Core"
     :date "2025-02-08"
     :body "Load FILE as a dynamic Emacs module.  The file must export
an emacs_module_init function, and is expected to be GPL compatible.")

    (:id "secure-hash"
     :title "secure-hash"
     :type "function"
     :tags ("hash" "cryptography" "core")
     :author "Emacs Core"
     :date "2024-07-21"
     :body "Return the secure hash of OBJECT, a buffer or string.
ALGORITHM is a symbol such as sha1, sha256 or md5.")

    (:id "buffer-substring-no-properties"
     :title "buffer-substring-no-properties"
     :type "function"
     :tags ("buffer" "text" "core")
     :author "Emacs Core"
     :date "2023-11-02"
     :body "Return the characters of the current buffer between START
and END as a string, with all text properties removed."))
  "Sample records, shaped like documented definitions.")

;;; Indexing

(defun xapian-example-index (&optional force)
  "Build the example database from `xapian-example-data'.
With FORCE, wipe any existing database first."
  (interactive "P")
  (when (and force (file-exists-p xapian-example-directory))
    (delete-directory xapian-example-directory t))
  (setq xapian-example-db (xapian-open xapian-example-directory t))
  (xapian-set-fields xapian-example-db xapian-example-fields)
  (dolist (record xapian-example-data)
    (xapian-add xapian-example-db record))
  (message "Indexed %d records, revision %d"
           (length xapian-example-data)
           (xapian-flush xapian-example-db)))

(defun xapian-example-add (record)
  "Incrementally add RECORD to the example database."
  (unless xapian-example-db (xapian-example-index))
  (xapian-add xapian-example-db record)
  (xapian-flush xapian-example-db)
  (message "Added %s" (plist-get record :id)))

(defun xapian-example-delete (id)
  "Incrementally delete the record with ID."
  (interactive "sId: ")
  (unless xapian-example-db (xapian-example-index))
  (if (xapian-delete xapian-example-db id)
      (progn (xapian-flush xapian-example-db)
             (message "Deleted %s" id))
    (message "No such record: %s" id)))

(defun xapian-example-rename (old new)
  "Rename record OLD to NEW."
  (interactive "sOld id: \nsNew id: ")
  (unless xapian-example-db (xapian-example-index))
  (let ((record (seq-find (lambda (r) (equal (plist-get r :id) old))
                          xapian-example-data)))
    (unless record (user-error "No such record: %s" old))
    (xapian-delete xapian-example-db old)
    (xapian-add xapian-example-db
                (plist-put (copy-sequence record) :id new))
    (xapian-flush xapian-example-db)
    (message "Renamed %s -> %s" old new)))

;;; Results display

(defun xapian-example-type-string (type)
  "Render TYPE, a string, symbol, or list of either, as a string."
  (mapconcat (lambda (c)
               (cond ((symbolp c) (symbol-name c))
                     ((stringp c) c)
                     (t (format "%s" c))))
             (ensure-list type)
             ", "))

(defun xapian-example-entry (result)
  "Turn RESULT into a `tabulated-list' entry."
  (let ((d (plist-get result :data)))
    (list (plist-get d :id)
          (vector (or (plist-get d :title) (plist-get d :id))
                  (xapian-example-type-string (plist-get d :type))
                  (mapconcat #'identity (plist-get d :tags) ", ")
                  (or (plist-get d :author) "")
                  (format "%.2f" (plist-get result :score))))))

(defun xapian-example-render ()
  "Render `xapian-results' as a tabulated list."
  (setq-local tabulated-list-format
              [("Name" 30 t)
               ("Type" 12 t)
               ("Tags" 26 t)
               ("Author" 20 t)
               ("Score" 7 t)])
  (setq-local tabulated-list-entries
              (mapcar #'xapian-example-entry xapian-results))
  (tabulated-list-init-header)
  (tabulated-list-print t))

(define-derived-mode xapian-example-results-mode xapian-results-mode
  "Xapian-Example"
  "Example results mode, rendered with `tabulated-list-mode'."
  (setq-local xapian-results-render-function #'xapian-example-render))

;;; Searching

;;;###autoload
(defun xapian-example-search (query)
  "Search the example database for QUERY."
  (interactive "sSearch: ")
  (unless xapian-example-db (xapian-example-index))
  (pop-to-buffer (xapian-search xapian-example-db query nil
                                #'xapian-example-results-mode)))

(defun xapian-example-search-sync (query &optional limit sort)
  "Search QUERY synchronously and return the result plists.
LIMIT bounds the number of results; SORT is a sort spec.  Only useful
from batch code and tests."
  (unless xapian-example-db (xapian-example-index))
  (let ((buf (xapian-search xapian-example-db query t
                            #'xapian-example-results-mode limit sort)))
    (with-current-buffer buf
      (while (and xapian--process
                  (process-live-p xapian--process)
                  (not xapian--done))
        (accept-process-output xapian--process 0.1))
      xapian-results)))

(provide 'xapian-example)
;;; xapian-example.el ends here
