;;; xapian-check.el --- batch smoke tests for the Xapian module  -*- lexical-binding: t; -*-

;;; Commentary:

;; Run with:  emacs -Q --batch -L . -l xapian.el -l xapian-example.el \
;;                            -l xapian-check.el
;;
;; Exercises the async search path, boolean filters, multi-valued
;; fields, the name: substring terms, and value-slot sorting.  Exits
;; non-zero on any failure.

;;; Code:

(require 'xapian)
(require 'xapian-example)

(defvar xapian-check--failed nil
  "Non-nil once any check has failed.")

(defun xapian-check--ids (results)
  "Return the sorted list of :id values in RESULTS."
  (sort (mapcar (lambda (r) (plist-get r :id)) results) #'string<))

(defun xapian-check--dates (results)
  "Return the :date values of RESULTS, in order."
  (mapcar (lambda (r) (plist-get (plist-get r :data) :date)) results))

(defun xapian-check--expect (label got want)
  "Compare GOT against WANT for LABEL, reporting on mismatch."
  (if (equal got want)
      (princ (format "ok   %s\n" label))
    (setq xapian-check--failed t)
    (princ (format "FAIL %s\n  got:  %S\n  want: %S\n" label got want))))

;; A record whose :type is a list, so the multi-valued field path is
;; exercised.
(defconst xapian-check--multi
  '(:id "check:multi"
    :title "check:multi"
    :type (function symbol)
    :date "2020-01-01"
    :tags ("check")
    :body "A record carrying two classes at once, for checking.")
  "Extra record added to the example index during the checks.")

;; A record whose title appears nowhere in its body, so any match can
;; only have come from a name: term.
(defconst xapian-check--name
  '(:id "check:name"
    :title "frobnicate"
    :type (call symbol)
    :body "An opaque word, deliberately not repeated in this text.")
  "Record used to check identifier term generation.")

(xapian-example-index t)

(princ (format "fields: %S\n" (xapian-fields xapian-example-db)))

(xapian-add xapian-example-db xapian-check--multi)
(xapian-flush xapian-example-db)

;; 1. The unfiltered baseline.
(xapian-check--expect
 "unfiltered: list accessor"
 (xapian-check--ids (xapian-example-search-sync "list accessor"))
 '("car" "cdr" "mapcar" "tabulated-list-mode"))

;; 2. A boolean filter in the query narrows the result set.
(xapian-check--expect
 "filtered: list accessor type:function"
 (xapian-check--ids (xapian-example-search-sync "list accessor type:function"))
 '("car" "cdr" "mapcar"))

;; 3. A filter matching nothing yields nothing, proving it is ANDed
;;    onto the query rather than ignored.
(xapian-check--expect
 "filtered: accessor type:macro"
 (xapian-check--ids (xapian-example-search-sync "accessor type:macro"))
 '())

;; 4. A multi-valued field produces one term per value, so a two-filter
;;    AND still matches it.
(xapian-check--expect
 "multi-valued type, two filters"
 (xapian-check--ids (xapian-example-search-sync
                     "checking type:function type:symbol"))
 '("check:multi"))

;; 5. ...and so does a single filter.
(xapian-check--expect
 "multi-valued type, one filter"
 (xapian-check--ids (xapian-example-search-sync "checking type:symbol"))
 '("check:multi"))

(xapian-add xapian-example-db xapian-check--name)
(xapian-flush xapian-example-db)

;; 6-8. Any substring of a name matches, anywhere inside it.
(xapian-check--expect
 "name: matches a prefix"
 (xapian-check--ids (xapian-example-search-sync "name:frob"))
 '("check:name"))

(xapian-check--expect
 "name: matches an infix"
 (xapian-check--ids (xapian-example-search-sync "name:bnic"))
 '("check:name"))

(xapian-check--expect
 "name: matches a suffix"
 (xapian-check--ids (xapian-example-search-sync "name:cate"))
 '("check:name"))

;; 9. Name terms are unstemmed, so a longer word does not match.
(xapian-check--expect
 "name: does not stem"
 (xapian-check--ids (xapian-example-search-sync "name:frobnicates"))
 '())

;; 10-11. Sorting by the date value slot, ascending and descending.
(xapian-check--expect
 "sorted by date, ascending"
 (let ((dates (xapian-check--dates
               (xapian-example-search-sync "type:function" nil '(:slot 2)))))
   (equal dates (sort (copy-sequence dates) #'string<)))
 t)

(xapian-check--expect
 "sorted by date, descending"
 (let ((dates (xapian-check--dates
               (xapian-example-search-sync "type:function" nil
                                           '(:slot 2 :reverse t)))))
   (equal dates (sort (copy-sequence dates) #'string>)))
 t)

(when xapian-check--failed
  (kill-emacs 1))
