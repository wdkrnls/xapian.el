;;; docs-search.el --- Xapian search over documented Emacs things  -*- lexical-binding: t; -*-

;; Version: 0.1
;; Package-Requires: ((emacs "31.1"))
;; Keywords: docs, search, hypermedia

;;; Commentary:

;; A Xapian-backed index over everything `docs-list-documented-things'
;; finds.  Call `docs-search-documented-things' to search it.
;;
;; Records are keyed by a stable id built from the class and the symbol,
;; so `docs-search-update' refreshes the index in place and
;; `docs-search-reindex' rebuilds it from scratch.

;;; Code:

(require 'docs)
(require 'xapian)
(require 'tabulated-list)
(require 'seq)

(defgroup docs-search nil
  "Search documented Emacs things."
  :group 'docs
  :prefix "docs-search-")

(defcustom docs-search-database-directory
  (expand-file-name "docs-search" user-emacs-directory)
  "Directory holding the Xapian index of documented things."
  :type 'directory)

(defcustom docs-search-default-limit 300
  "Maximum number of search results to retrieve."
  :type 'natnum)

(defvar docs-search-db nil
  "Handle for the documentation search database.")

(defconst docs-search--class-prefixes
  '("call" "command" "variable" "face" "property" "symbol")
  "Class prefixes understood by `docs-search-documented-things'.")

(defconst docs-search--prefix-regexp
  (concat "\\_<\\(" (regexp-opt docs-search--class-prefixes) "\\):[ \t]*")
  "Matches a class prefix such as `command:' in a query string.")

;;; Building records

(defun docs-search--records ()
  "Return a list of Xapian record plists for all documented things.

Each record carries the fields the module understands:

  :id     stable identity, used for replacement and deletion
  :title  the symbol name, indexed with prefix S
  :type   a list of class symbols; each becomes a boolean filter term
  :body   the documentation string, indexed as free text

plus :group, :symbol and :prop, stored verbatim and used by the
results buffer to describe the entry at point."
  (let ((things (docs-list-documented-things))
        records)
    (dolist (sym (plist-get things :functions))
      (let ((class (if (commandp sym) 'command 'call)))
        (push (list :id (format "%s:%s" class sym)
                    :title (symbol-name sym)
                    :type (list class 'symbol)
                    :group class
                    :symbol sym
                    :body (or (ignore-errors (documentation sym 'function))
                              ""))
              records)))
    (dolist (sym (plist-get things :variables))
      (push (list :id (format "variable:%s" sym)
                  :title (symbol-name sym)
                  :type '(variable symbol)
                  :group 'variable
                  :symbol sym
                  :body (or (ignore-errors (documentation sym 'variable)) ""))
            records))
    (dolist (sym (plist-get things :faces))
      (push (list :id (format "face:%s" sym)
                  :title (symbol-name sym)
                  :type '(face symbol)
                  :group 'face
                  :symbol sym
                  :body (or (ignore-errors (face-documentation sym)) ""))
            records))
    (dolist (entry (plist-get things :properties))
      (push (list :id (format "property:%s:%s" (car entry) (cdr entry))
                  :title (format "%s %s" (car entry) (cdr entry))
                  :type '(property)
                  :group 'property
                  :symbol (car entry)
                  :prop (cdr entry)
                  :body (or (ignore-errors
                              (documentation-property (car entry) (cdr entry)))
                            ""))
            records))
    (nreverse records)))

;;; Indexing

;;;###autoload
(defun docs-search-reindex ()
  "Wipe and rebuild the documentation search index."
  (interactive)
  (when (file-exists-p docs-search-database-directory)
    (delete-directory docs-search-database-directory t))
  (setq docs-search-db (xapian-open docs-search-database-directory t))
  (let ((records (docs-search--records)))
    (dolist (record records)
      (xapian-add docs-search-db record))
    (let ((revision (xapian-flush docs-search-db)))
      (message "Indexed %d documented things (revision %d)"
               (length records) revision))))

;;;###autoload
(defun docs-search-update ()
  "Refresh the index from the current state of the obarray.

Records are keyed by id, so re-adding replaces in place.  Things that
have vanished from the obarray are not removed; use
`docs-search-reindex' for a clean rebuild."
  (interactive)
  (let* ((db (docs-search--db))
         (records (docs-search--records)))
    (dolist (record records)
      (xapian-add db record))
    (let ((revision (xapian-flush db)))
      (message "Refreshed %d documented things (revision %d)"
               (length records) revision))))

(defun docs-search--db ()
  "Return the search database, building it on first use."
  (cond
   (docs-search-db docs-search-db)
   ((file-exists-p docs-search-database-directory)
    (setq docs-search-db (xapian-open docs-search-database-directory t))
    (when (zerop (xapian-revision docs-search-db))
      (docs-search-reindex))
    docs-search-db)
   (t
    (docs-search-reindex)
    docs-search-db)))

;;; Query parsing

(defun docs-search--parse-query (query)
  "Split QUERY into a free-text part and a list of class filters.

Returns (TEXT CLASSES).  CLASSES is the list of class symbols named by
`class:' prefixes found anywhere in QUERY; TEXT is QUERY with those
prefixes removed."
  (let (classes)
    (with-temp-buffer
      (insert query)
      (goto-char (point-min))
      (while (re-search-forward docs-search--prefix-regexp nil t)
        (push (intern (match-string 1)) classes)
        (replace-match ""))
      (list (string-trim (buffer-string))
            (delete-dups (nreverse classes))))))

;;; Searching

;;;###autoload
(defun docs-search-documented-things (query)
  "Search the documentation of all documented Emacs things for QUERY.

QUERY is a Xapian query string.  As well as the usual free-text terms,
the following class prefixes narrow the search to one kind of thing:

  call:      non-interactive functions
  command:   interactive commands
  variable:  variables
  face:      faces
  property:  symbol properties
  symbol:    anything that is a symbol, i.e. everything but properties

For example,

  command:describe precedence

returns commands whose documentation mentions both \"describe\" and
\"precedence\", among them `describe-bindings'.

Results are collected asynchronously into a buffer named from the
database revision and the query, so repeating a search is instant.
Press \\[xapian-revert-search] to run it again, or
\\[docs-search-describe-thing] to describe the entry at point."
  (interactive "sSearch documentation: ")
  (let* ((db (docs-search--db))
         (parsed (docs-search--parse-query query))
         (text (car parsed))
         (classes (cadr parsed))
         (buffer (xapian-search db text nil #'docs-search-results-mode
                                docs-search-default-limit classes)))
    (with-current-buffer buffer
      (setq-local docs-search--query query))
    (pop-to-buffer buffer)))

;;; Results buffer

(defvar-local docs-search--query nil
  "The original query string this results buffer was produced for.")

(defun docs-search--summary (body)
  "Return the first line of BODY, trimmed and truncated for display."
  (when (stringp body)
    (let ((line (string-trim (car (split-string body "\n")))))
      (cond ((string-empty-p line) "")
            ((> (length line) 72) (concat (substring line 0 69) "..."))
            (t line)))))

(defun docs-search--entry (result)
  "Turn one RESULT plist into a `tabulated-list' entry."
  (let* ((data (plist-get result :data))
         (class (car (ensure-list (plist-get data :type)))))
    (list (plist-get result :id)
          (vector (or (plist-get data :title) "")
                  (or (cdr (assq class docs--emacs-class-titles)) "")
                  (docs-search--summary (plist-get data :body))
                  (format "%.2f" (plist-get result :score))))))

(defun docs-search-render ()
  "Render `xapian-results' into the current buffer as a table."
  (setq-local tabulated-list-format
              [("Name" 34 t)
               ("Class" 12 t)
               ("Summary" 72 nil)
               ("Score" 7 t)])
  (setq-local tabulated-list-entries
              (mapcar #'docs-search--entry xapian-results))
  (tabulated-list-init-header)
  (tabulated-list-print t))

(defun docs-search--describe-group (group)
  "Map the class symbol GROUP onto a group `docs--describe' understands."
  (pcase group
    ((or 'call 'command) 'function)
    (_ group)))

(defun docs-search-describe-thing ()
  "Describe the documented thing on the current line."
  (interactive)
  (let* ((id (tabulated-list-get-id))
         (result (seq-find (lambda (r) (equal (plist-get r :id) id))
                           xapian-results)))
    (unless result
      (user-error "No documented thing on this line"))
    (let ((data (plist-get result :data)))
      (docs--describe (docs-search--describe-group (plist-get data :group))
                      (plist-get data :symbol)
                      (plist-get data :prop)))))

(defvar-keymap docs-search-results-mode-map
  :parent xapian-results-mode-map
  "RET" #'docs-search-describe-thing)

(define-derived-mode docs-search-results-mode xapian-results-mode "Docs-Search"
  "Major mode for `docs-search-documented-things' results.

\\<docs-search-results-mode-map>\\
\\[docs-search-describe-thing] describes the entry at point.
\\[xapian-revert-search] re-runs the search from scratch."
  (setq-local xapian-results-render-function #'docs-search-render)
  (setq-local header-line-format
              '(:eval (format " Docs search: %s " (or docs-search--query "")))))

(provide 'docs-search)
;;; docs-search.el ends here
