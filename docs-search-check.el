;;; docs-search-check.el --- batch checks for docs-search  -*- lexical-binding: t; -*-

;; Run with:
;;   emacs -Q --batch -L . -l docs-search-check.el

;;; Code:

(require 'cl-lib)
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
 "type:command describe precedence")

(docs-search-check--expect
 "parse: bare class prefix"
 (docs-search--parse-query "command:")
 "type:command")

(docs-search-check--expect
 "parse: two classes"
 (docs-search--parse-query "face: command:foo")
 "type:face type:command foo")

(docs-search-check--expect
 "parse: no class"
 (docs-search--parse-query "plain words")
 "plain words")

(docs-search-check--expect
 "parse: name: is left alone"
 (docs-search--parse-query "name:mapcar")
 "name:mapcar")

;;; A temporary index over this batch session's documented things.

(setq docs-search-database-directory
      (file-name-as-directory (make-temp-file "docs-search-check-" t)))
(docs-search-reindex)

;;; The index holds what it should, and nothing it should not.

(docs-search-check--expect
 "car is indexed as a call"
 (and (member "call:car" (xapian-ids docs-search-db)) t)
 t)

(docs-search-check--expect
 "car is not indexed as a variable"
 (member "variable:car" (xapian-ids docs-search-db))
 nil)

;;; Each class filter yields only its own class.

(dolist (case '(("command:"  . command)
                ("variable:" . variable)
                ("symbol:"   . symbol)
                ("property:" . property)))
  (let ((results (docs-search-check--search (car case)))
        (class (cdr case)))
    (docs-search-check--expect
     (format "%s yields only %s" (car case) class)
     (and results
          (cl-every (lambda (r) (memq class (docs-search-check--classes r)))
                    results))
     t)))

;;; A bare word searches docstrings, not names.

(docs-search-check--expect
 "bare word searches a docstring"
 (and (member "call:mapcar" (docs-search-check--ids "sequence")) t)
 t)

(docs-search-check--expect
 "bare word does not search a name"
 (member "call:mapcar" (docs-search-check--ids "mapcar"))
 nil)

;;; name: searches symbol names by substring.

(docs-search-check--expect
 "name: matches a name"
 (and (member "call:mapcar" (docs-search-check--ids "name:mapcar")) t)
 t)

(docs-search-check--expect
 "name: matches an infix"
 (and (member "call:mapcar" (docs-search-check--ids "call:name:apc")) t)
 t)

(docs-search-check--expect
 "name: matches a suffix"
 (and (member "call:mapcar" (docs-search-check--ids "call:name:car")) t)
 t)

;;; The motivating query: a command, found by its name.

(docs-search-check--expect
 "command:name:describe finds describe-bindings"
 (and (member "command:describe-bindings"
              (docs-search-check--ids "command:name:describe"))
      t)
 t)

;;; Incremental update prunes a stale record and keeps live ones.

(xapian-add docs-search-db
            '(:id "bogus:record" :title "bogus" :type '(call symbol)
              :body "A record with no corresponding documented thing."))
(xapian-flush docs-search-db)

(docs-search-check--expect
 "bogus record is in the index before the update"
 (and (member "bogus:record" (xapian-ids docs-search-db)) t)
 t)

(let* ((before (xapian-ids docs-search-db))
       (wanted (cl-remove "bogus:record" before :test #'equal)))
  (docs-search-update)
  (docs-search-check--expect
   "update prunes a record with no source"
   (member "bogus:record" (xapian-ids docs-search-db))
   nil)
  (let ((after (xapian-ids docs-search-db))
        (seen (make-hash-table :test #'equal)))
    (dolist (id after) (puthash id t seen))
    (docs-search-check--expect
     "update keeps the records it still finds"
     (cl-every (lambda (id) (gethash id seen)) wanted)
     t)))

(when (and noninteractive docs-search-check--failed)
  (kill-emacs 1))
