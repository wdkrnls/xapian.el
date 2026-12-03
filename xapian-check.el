;;; xapian-check.el --- batch smoke tests for the Xapian module  -*- lexical-binding: t; -*-

;;; Commentary:

;; Run with:  emacs -Q --batch -L . -l xapian.el -l xapian-example.el \
;;                            -l xapian-check.el
;;
;; Exercises the async search path, the K-term class filter, and the
;; multi-valued :type handling.  Exits non-zero on any failure.

;;; Code:

(require 'xapian)
(require 'xapian-example)

(defvar xapian-check--failed nil
  "Non-nil once any check has failed.")

(defun xapian-check--ids (results)
  "Return the sorted list of :id values in RESULTS."
  (sort (mapcar (lambda (r) (plist-get r :id)) results) #'string<))

(defun xapian-check--expect (label got want)
  "Compare GOT against WANT for LABEL, signalling on mismatch."
  (if (equal got want)
      (princ (format "ok   %s\n" label))
    (setq xapian-check--failed t)
    (princ (format "FAIL %s\n  got:  %S\n  want: %S\n" label got want))))

;; A record whose :type is a list, so the K-term code path is exercised
;; for more than one class.
(defconst xapian-check--multi
  '(:id "check:multi"
    :title "check:multi"
    :type (function symbol)
    :tags ("check")
    :body "A record carrying two classes at once, for checking.")
  "Extra record added to the example index during the checks.")

(xapian-example-index t)

(xapian-add xapian-example-db xapian-check--multi)
(xapian-flush xapian-example-db)

;; 1. The unfiltered baseline.
(xapian-check--expect
 "unfiltered: list accessor"
 (xapian-check--ids (xapian-example-search-sync "list accessor"))
 '("car" "cdr" "mapcar" "tabulated-list-mode"))

;; 2. A single class filter drops the non-matching class.
(xapian-check--expect
 "filtered: list accessor, function"
 (xapian-check--ids (xapian-example-search-sync "list accessor" nil '("function")))
 '("car" "cdr" "mapcar"))

;; 3. A filter that matches nothing yields nothing, proving the filter
;;    is ANDed onto the query rather than ignored.
(xapian-check--expect
 "filtered: accessor, macro"
 (xapian-check--ids (xapian-example-search-sync "accessor" nil '("macro")))
 '())

;; 4. A multi-valued :type produces one K term per class, so a two-class
;;    AND filter still matches it.
(xapian-check--expect
 "multi-valued :type, function+symbol"
 (xapian-check--ids (xapian-example-search-sync "checking" nil
                                                '("function" "symbol")))
 '("check:multi"))

;; 5. ...and a single-class filter matches it too.
(xapian-check--expect
 "multi-valued :type, symbol only"
 (xapian-check--ids (xapian-example-search-sync "checking" nil '("symbol")))
 '("check:multi"))

(when xapian-check--failed
  (kill-emacs 1))
