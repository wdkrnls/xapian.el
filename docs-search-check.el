;;; docs-search-check.el --- batch checks for docs-search  -*- lexical-binding: t; -*-

;; Run with:
;;   emacs -Q --batch -L . -L /path/to/docs.el -l docs-search-check.el

;;; Code:

(require 'cl-lib)
(require 'docs)
(require 'docs-search)

(defvar docs-search-check--failed nil)

(defun docs-search-check--expect (label got want)
  (if (equal got want)
      (princ (format "ok   %s\n" label))
    (setq docs-search-check--failed t)
    (princ (format "FAIL %s\n  got:  %S\n  want: %S\n" label got want))))

(defun docs-search-check--wait (buf)
  "Wait for BUF's search to finish and return its results."
  (with-current-buffer buf
    (while (and xapian--process
                (process-live-p xapian--process)
                (not xapian--done))
      (accept-process-output xapian--process 0.1))
    xapian-results))

(defun docs-search-check--classes (result)
  (plist-get (plist-get result :data) :type))

(defun docs-search-check--search (query)
  (docs-search-check--wait (docs-search-documented-things query)))

(defun docs-search-check--ids (query)
  (mapcar (lambda (r) (plist-get r :id))
          (docs-search-check--search query)))

;;; Query parsing, which needs no database.

(docs-search-check--expect
 "parse: class prefix with terms"
 (docs-search--parse-query "command:describe precedence")
 "type:command (name:describe OR describe) (name:precedence OR precedence)")

(docs-search-check--expect
 "parse: bare class prefix"
 (docs-search--parse-query "command:")
 "type:command")

(docs-search-check--expect
 "parse: two classes"
 (docs-search--parse-query "face: command:foo")
 "type:face type:command (name:foo OR foo)")

(docs-search-check--expect
 "parse: no class"
 (docs-search--parse-query "plain words")
 "(name:plain OR plain) (name:words OR words)")

;;; A temporary index over this batch session's documented things.

(setq docs-search-database-directory
      (file-name-as-directory (make-temp-file "docs-search-check-" t)))
(docs-search-reindex)

;; Each class filter must yield only its own class.

(dolist (case '(("type:command"  . command)
                ("type:variable" . variable)
                ("type:symbol"   . symbol)
                ("type:property" . property)))
  (let ((results (docs-search-check--search (car case)))
        (class (cdr case)))
    (docs-search-check--expect
     (format "%s yields only %s" (car case) class)
     (and results
          (cl-every (lambda (r) (memq class (docs-search-check--classes r)))
                    results))
     t)))

;; Name queries, which need the name: substring terms.

(docs-search-check--expect
 "name query finds its record"
 (and (member "call:mapcar" (docs-search-check--ids "mapcar")) t)
 t)

(docs-search-check--expect
 "command:name finds the command"
 (and (member "command:describe-bindings"
              (docs-search-check--ids "command:bindings"))
      t)
 t)

(docs-search-check--expect
 "infix query finds the record"
 (and (member "call:mapcar" (docs-search-check--ids "call:apc")) t)
 t)

;; The motivating query.  This asserts the command is found at all; if
;; it fails, check whether this build's docstring mentions
;; "precedence".

(docs-search-check--expect
 "command:describe precedence finds describe-bindings"
 (and (member "command:describe-bindings"
              (docs-search-check--ids "command:describe precedence"))
      t)
 t)

;;; Incremental update prunes what has gone away.

(let ((before (xapian-ids docs-search-db)))
  (docs-search-update)
  (docs-search-check--expect
   "update keeps the index stable"
   (equal (sort (copy-sequence before) #'string<)
          (sort (copy-sequence (xapian-ids docs-search-db)) #'string<))
   t))

(when docs-search-check--failed
  (kill-emacs 1))
