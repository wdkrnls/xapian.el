;;; xapian.el --- generic Xapian indexes for Emacs data  -*- lexical-binding: t; -*-

;; Version: 0.1
;; Package-Requires: ((emacs "31.1"))
;; Keywords: data, search, hypermedia

;;; Commentary:

;; A deliberately small, SQLite-flavoured interface to Xapian.
;;
;;   (setq db (xapian-open "~/.cache/my-index" t))
;;   (xapian-add db '(:id "foo" :title "Foo" :tags ("demo")
;;                    :type "note" :date "2026-11-30"
;;                    :body "The quick brown fox."))
;;   (xapian-flush db)
;;   (pop-to-buffer (xapian-search db "brown fox"))
;;
;; Records are plists.  The only required key is :id, which doubles as
;; the identity used by `xapian-add' (replace) and `xapian-delete'.
;; The whole plist is stored verbatim and returned under :data.
;;
;; Searches are asynchronous.  Each (database, revision, query, filter)
;; tuple maps to one buffer, named from a hash of all four.  Re-running
;; the same search returns the existing buffer; pass FORCE to start over.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defgroup xapian nil
  "Generic Xapian indexes for Emacs data."
  :group 'data
  :prefix "xapian-")

(defcustom xapian-module-file
  (expand-file-name "xapian-module"
                    (file-name-directory (or load-file-name
                                             buffer-file-name
                                             default-directory)))
  "Base name, without extension, of the compiled Xapian module."
  :type 'file)

(defcustom xapian-default-limit 200
  "Default maximum number of search results."
  :type 'natnum)

(defcustom xapian-results-hook nil
  "Hook run in a results buffer once a search has finished."
  :type 'hook)

(defvar-local xapian-database nil
  "The database this buffer's results came from.")
(defvar-local xapian-query nil
  "The query this buffer's results came from.")
(defvar-local xapian-filter nil
  "Class filter terms applied to this buffer's search, or nil.")
(defvar-local xapian-search-key nil
  "Hash identifying this buffer's (database, query, filter) tuple.")
(defvar-local xapian-limit nil
  "Result limit used for this buffer.")
(defvar-local xapian-results nil
  "List of (:id ID :score SCORE :data PLIST) results, best first.")
(defvar-local xapian-results-render-function #'xapian-default-render
  "Function of no arguments that fills the results buffer.")

(defvar-local xapian--socket nil
  "Unix socket path used by this buffer's current search.")

(defvar-local xapian--process nil)
(defvar-local xapian--raw "")
(defvar-local xapian--needed nil)
(defvar-local xapian--pending-score nil)
(defvar-local xapian--done nil)

;;; Module loading

(defun xapian--ensure-module ()
  "Load the dynamic module if it is not already loaded."
  (unless (fboundp 'xapian-open)
    (module-load (concat xapian-module-file module-file-suffix))))

;;; Serialisation

(defun xapian--serialize (plist)
  "Serialise PLIST for storage, ignoring `print-length' and `print-level'."
  (let ((print-length nil)
        (print-level nil)
        (print-circle nil))
    (prin1-to-string plist)))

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

;;; Searching

(defun xapian--search-key (db query filter)
  "Hash identifying a search of QUERY against DB with FILTER."
  (secure-hash 'sha1 (format "%s\0%d\0%s\0%S"
                             (xapian-uuid db)
                             (xapian-revision db)
                             query filter)))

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
                              (substring xapian-search-key 0 8)))))
    (setq xapian--socket sock)
    ;; The module binds and listens synchronously, so connecting here
    ;; cannot race with it.
    (xapian--start-search xapian-database xapian-query limit
                          xapian-filter sock)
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
(defun xapian-search (db query &optional force mode limit filter)
  "Search DB for QUERY, returning the results buffer.

The buffer is named from a hash of the database's UUID, its revision,
QUERY and FILTER, so the same search always lands in the same buffer,
and a reindex invalidates stale buffers automatically.  If that buffer
already exists it is returned unchanged; pass FORCE non-nil to clear it
and run the search again.

MODE, if given, is the major mode to use for a newly created buffer.
LIMIT defaults to `xapian-default-limit'.  FILTER, if given, is a list
of class symbols or strings; the search is restricted to documents
carrying a matching boolean term."
  (xapian--ensure-module)
  (let* ((key (xapian--search-key db query filter))
         (name (format "*xapian:%s*" (substring key 0 8))))
    (if (and (not force) (get-buffer name))
        (get-buffer name)
      (let ((buf (get-buffer-create name)))
        (with-current-buffer buf
          ;; Establish the major mode first: `define-derived-mode'
          ;; kills buffer-local variables, so the setqs must follow.
          (unless (derived-mode-p 'xapian-results-mode)
            (funcall (or mode #'xapian-results-mode)))
          (setq xapian-query query
                xapian-database db
                xapian-filter filter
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
