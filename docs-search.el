;;; docs-search.el --- Xapian search over documented Emacs things  -*- lexical-binding: t; -*-

;; Version: 0.1
;; Package-Requires: ((emacs "31.1"))
;; Keywords: docs, search, hypermedia

;;; Commentary:

;; A Xapian-backed index over everything `docs-list-documented-things'
;; finds.  Call `docs-search-documented-things' to search it.
;;
;; A query is ordinary Xapian syntax, plus class prefixes that narrow
;; the search to one kind of thing:
;;
;;   call: command: variable: face: property: symbol:
;;
;; Every remaining word W is matched both as prose and as any substring
;; of a symbol name, so `call:map' finds `mapc' and `mapcar', and a
;; bare `car' reaches `car-safe', `setcar' and `mapcar' too.  Class
;; prefixes become boolean filters, so they never affect the ranking;
;; only the prose half of a bare word is stemmed.
;;
;; This file is self-contained: the three helpers it needs from the
;; docs library -- `docs-list-documented-things', `docs--describe' and
;; `docs--emacs-class-titles' -- are vendored below, so no separate
;; docs package has to be installed.  If you do load the real docs.el
;; alongside this file, the later definition of those names wins.

;;; Code:

(require 'xapian)
(require 'tabulated-list)
(require 'seq)
(require 'subr-x)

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

;;; Vendored helpers
;;
;; These three are normally supplied by docs.el.  They are copied here
;; so that docs-search.el works on its own.

(defconst docs--emacs-class-titles
  '((call . "Calls") (command . "Commands") (variable . "Variables")
    (face . "Faces") (property . "Properties") (symbol . "Symbols"))
  "Completion group titles, by concept class.")

(defun docs-list-documented-things ()
  "Collect all documented functions, variables, faces, and symbol properties.
Returns a plist: :functions, :variables, :faces, :properties
\(each property entry is a (SYMBOL . PROPERTY) cons)."
  (let ((debug-on-error nil)            ; don't let the debugger re-enter
        funcs vars faces props)
    (mapatoms
     (lambda (sym)
       (when (ignore-errors (documentation sym 'function)) (push sym funcs))
       (when (ignore-errors (documentation sym 'variable)) (push sym vars))
       ;; Only probe the properties that actually carry docstrings.
       (dolist (prop '(variable-documentation
                       function-documentation
                       face-documentation
                       widget-documentation))
         (when (get sym prop)
           (push (cons sym prop) props)))))
    (mapc (lambda (f) (when (face-documentation f) (push f faces)))
          (face-list))
    (list :functions  (nreverse funcs)
          :variables  (nreverse vars)
          :faces      (nreverse faces)
          :properties (nreverse props))))

(defun docs--describe (group sym prop)
  "Describe SYM according to GROUP (a symbol); PROP is used for properties."
  (pcase group
    ('function (describe-function sym))
    ('variable (describe-variable sym))
    ('face     (describe-face sym))
    ('property
     (with-help-window (help-buffer)
       (princ (format "%s's %s property:\n\n%s\n"
                      sym prop
                      (or (documentation-property sym prop)
                          "Not documented.")))))))

;;; Field spec

(defconst docs-search-fields
  '((:name "text" :key "body"  :prefix ""  :index text :stem t)
    (:name "name" :key "title" :prefix "P" :index substring)
    (:name "title" :key "title" :prefix "S" :index text)
    (:name "type" :key "type"  :prefix "K" :index exact :query filter))
  "Field spec for the documentation index.

`text' is the docstring, searched by bare words.  `name' matches any
substring of a symbol name.  `type' is the boolean filter behind the
`call:', `command:' and other prefixes in
`docs-search--class-prefixes'.")

(defvar-local docs-search--query nil
  "The original query string this results buffer was produced for.")

;;; Building records

(defun docs-search--records ()
  "Return a list of Xapian record plists for all documented things.

Each record carries the fields the module understands:

  :id     stable identity, used for replacement and deletion
  :title  the symbol name, indexed with prefix S and as name: terms
  :type   a list of class symbols; each becomes a boolean filter term
  :body   the documentation string, indexed as stemmed free text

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
  (xapian-set-fields docs-search-db docs-search-fields)
  (let ((records (docs-search--records)))
    (dolist (record records)
      (xapian-add docs-search-db record))
    (let ((revision (xapian-flush docs-search-db)))
      (message "Indexed %d documented things (revision %d)"
               (length records) revision))))

;;;###autoload
(defun docs-search-update ()
  "Refresh the index and drop records whose source has gone away.

Re-adding a record replaces it in place, so a symbol that has been
redefined or renamed is updated.  Records whose id is no longer
produced -- a symbol that has been uninterned, or a docstring that has
been removed -- are deleted."
  (interactive)
  (let* ((db (docs-search--db))
         (records (docs-search--records))
         (wanted (mapcar (lambda (r) (plist-get r :id)) records)))
    (dolist (record records)
      (xapian-add db record))
    (xapian-flush db)                   ; ids are the committed state
    (let ((stale (seq-difference (xapian-ids db) wanted)))
      (dolist (id stale)
        (xapian-delete db id))
      (xapian-flush db)
      (message "Refreshed %d documented things, pruned %d"
               (length records) (length stale)))))

(defun docs-search--db ()
  "Return the search database, or signal if it has not been indexed.

Never builds the index: that takes several seconds, and a search
command that silently freezes is worse than one that tells you what to
run.  The error distinguishes a missing index from an empty one."
  (cond
   (docs-search-db docs-search-db)
   ((not (file-exists-p docs-search-database-directory))
    (user-error "No docs search index yet; run M-x docs-search-reindex"))
   (t
    (setq docs-search-db (xapian-open docs-search-database-directory t))
    (when (zerop (xapian-doccount docs-search-db))
      (setq docs-search-db nil)
      (user-error "The docs search index is empty; run M-x docs-search-reindex"))
    docs-search-db)))

;;; Query parsing

(defun docs-search--expand-bare-words (text)
  "Wrap every bare word W in TEXT as (name:W OR W).

A word already carrying a field prefix, and the boolean operators, are
left alone."
  (let ((edits '())
        (result text))
    (with-temp-buffer
      (insert text)
      (goto-char (point-min))
      (while (re-search-forward "\\_<[[:alnum:]_]+\\(?:-[[:alnum:]_]+\\)*\\_>" nil t)
        (let ((word (match-string 0))
              ;; Buffer positions are 1-based; string indices are 0-based.
              (beg (1- (match-beginning 0)))
              (end (1- (match-end 0))))
          (unless (or (member word '("AND" "OR" "NOT" "XOR"))
                      (eq (char-after (match-end 0)) ?:)
                      (eq (char-before (match-beginning 0)) ?:))
            (push (list beg end (format "(name:%s OR %s)" word word)) edits)))))
    ;; Apply from the end so earlier positions stay valid.
    (dolist (edit (sort edits (lambda (a b) (> (car a) (car b)))))
      (setq result (concat (substring result 0 (nth 0 edit))
                           (nth 2 edit)
                           (substring result (nth 1 edit)))))
    result))

(defun docs-search--parse-query (query)
  "Turn QUERY into a Xapian query string.

A word written CLASS: restricts the search to CLASS, one of
`docs-search--class-prefixes'; it becomes a `type:' boolean filter.
Every other bare word W becomes (name:W OR W), so W matches any
substring of a symbol name as well as the documentation text."
  ;; Rewrite the class prefixes first: a term that follows one, such as
  ;; the `describe' in `command:describe', must no longer be adjacent to
  ;; a colon when the bare words are expanded, or it would be taken for
  ;; a field value and left alone.
  (let ((text query))
    (with-temp-buffer
      (insert text)
      (goto-char (point-min))
      (while (re-search-forward
              (concat "\\_<\\(" (regexp-opt docs-search--class-prefixes) "\\):")
              nil t)
        (let ((class (match-string 1)))
          (replace-match (concat "type:" class " ") t t)))
      (setq text (buffer-string)))
    (setq text (docs-search--expand-bare-words text))
    ;; A rewritten prefix leaves a space where its colon was; collapse
    ;; the runs that result.
    (with-temp-buffer
      (insert text)
      (goto-char (point-min))
      (while (re-search-forward "[ \t]+" nil t)
        (replace-match " " t t))
      (string-trim (buffer-string)))))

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

Every word is matched both in prose and as any substring of a name, so
`call:map' finds `mapc' and `mapcar', and `car' reaches `car-safe' and
`setcar'.  For example,

  command:describe precedence

returns commands whose documentation mentions \"describe\" or
\"precedence\", among them `describe-bindings'.

Results are collected asynchronously into a buffer named from the
database revision and the query, so repeating a search is instant.
Press \\[xapian-revert-search] to run it again, or
\\[docs-search-describe-thing] to describe the entry at point."
  (interactive "sSearch documentation: ")
  (let* ((db (docs-search--db))
         (text (docs-search--parse-query query))
         (buffer (xapian-search db text nil #'docs-search-results-mode
                                docs-search-default-limit)))
    (with-current-buffer buffer
      (setq-local docs-search--query query))
    (pop-to-buffer buffer)))

;;; Results buffer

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
