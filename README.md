# xapian.el

Generic Xapian indexes for Emacs Lisp data.

`xapian.el` lets you build a full-text index over data you already have
in Emacs — a list of plists, a table of nodes, the contents of the
obarray — and search it asynchronously from a `tabulated-list-mode`
buffer.  You describe your data once with a *field spec*, and the
library handles indexing, stemming, incremental updates and ranking.

It is backed by a small C++ dynamic module that wraps
[Xapian](https://xapian.org/).  The module is compiled on first use.

## What it does

- **Declare your own prefixes and matching modes.**  You say how each
  plist key is indexed — exact term, stemmed prose, or any substring of
  an identifier — and what the query prefix for it is called.
- **Incremental updates.**  Records are keyed by an id, so re-adding one
  replaces it in place.  `xapian-ids` lists what is committed, so you can
  prune records whose source has gone away.
- **Asynchronous search.**  A query runs on a background thread and
  streams results back into a buffer, so Emacs never blocks.
- **Sorting and filtering.**  Boolean filters narrow the result set;
  value slots sort it by date, name, or anything else you index.
- **Session search history.**  Every search you make is listed, with a
  jump back to its results.

## Requirements

Emacs 31.1 or later, a C++ compiler, `make`, `pkg-config`, and Xapian's
development files.  On Guix:

```
guix shell xapian pkg-config gcc-toolchain make emacs
```

## Install

```
make dist
```

then `M-x package-install-file` on the resulting tarball.  The module is
compiled the first time you use the library; if the build fails, the
compiler output is in the `*xapian-build*` buffer.

## Quick start

```elisp
(require 'xapian)

(setq db (xapian-open "~/.cache/notes" t))

;; Say how the plists are shaped.  The plist keys are indexed according
;; to these rules; the :name is what you type in a query.
(xapian-set-fields
 db
 '((:name "text"  :prefix ""  :index text :stem t)
   (:name "title" :prefix "S" :index text)
   (:name "name"  :prefix "P" :index substring)
   (:name "tag"   :prefix "X" :index exact :query filter)
   (:name "date"  :prefix "D" :index exact :slot 2)))

;; Add records.  :id is the only required key; the whole plist is stored
;; verbatim and comes back under :data.
(xapian-add db '(:id "n1"
                 :title "Shopping"
                 :tags ("errand")
                 :date "2026-12-03"
                 :text "Buy milk and eggs."))
(xapian-flush db)

;; Search.  Returns a buffer; the search itself is asynchronous.
(pop-to-buffer (xapian-search db "milk"))
```

## Queries

A query is ordinary Xapian syntax — `AND`, `OR`, `NOT`, `NEAR`,
`"quoted phrases"` — plus the prefixes from your field spec:

```elisp
(xapian-search db "milk AND eggs")
(xapian-search db "title:shopping")
(xapian-search db "tag:errand")        ; a boolean filter
(xapian-search db "name:shop")         ; any substring of a name
(xapian-search db "\"milk and eggs\"") ; a phrase
```

`xapian-search` takes `(DB QUERY &optional FORCE MODE LIMIT SORT)`.  The
buffer is named from a hash of the database revision and the query, so
repeating a search is instant; pass FORCE to run it again.

Sort by a value slot a field declared with `:slot`:

```elisp
(xapian-search db "errand" nil nil nil nil '(:slot 2 :reverse t))
```

## Incremental updates

Re-adding a record with the same `:id` replaces it.  To drop records
whose source has disappeared, compare what is committed against what you
want:

```elisp
(let ((wanted (mapcar #'car my-records)))
  (dolist (record my-records)
    (xapian-add db record))
  (xapian-flush db)                     ; ids are the committed state
  (dolist (stale (seq-difference (xapian-ids db) wanted))
    (xapian-delete db stale))
  (xapian-flush db))
```

## Search history

`M-x xapian-search-history` lists the searches made this session, most
recent first, with the query, the database and the buffer hash.
`RET` jumps to a search's results buffer.

## Field specs

Each entry in the spec is a plist:

| Key       | Meaning                                                        |
|-----------|----------------------------------------------------------------|
| `:name`   | the prefix typed in a query (`title:`, `tag:`, …)              |
| `:key`    | the plist key to read; defaults to `:name`                     |
| `:prefix` | the Xapian term prefix; `""` means unprefixed text             |
| `:index`  | `exact`, `text`, or `substring`                                |
| `:query`  | `content` (ranked) or `filter` (ANDed onto the query)          |
| `:slot`   | also store the value in this slot, for sorting                 |

`:index` decides matching.  `exact` matches a whole value, `text` is
tokenized and stemmed prose, and `substring` matches any substring of
any alphanumeric run — so `name:car` finds `car`, `car-safe`, `setcar`
and `mapcar`.  `substring` and `exact` fields are never stemmed; that is
what makes identifier search predictable.

The spec is stored in the database's metadata, so it travels with the
file.  Changing it changes which terms documents carry, so reindex
afterwards.

## A worked example

`docs-search.el` is included: a searchable index over the documentation
of every function, variable, face and symbol property in your Emacs.

```elisp
(require 'docs-search)
```

```
M-x docs-search-reindex
M-x docs-search-documented-things RET command:name:describe precedence
```

Results are shown as a table of name, class, summary and score;
`RET` describes the entry at point.  Its class prefixes — `call:`,
`command:`, `variable:`, `face:`, `property:`, `symbol:` — are boolean
filters, and `name:` searches symbol names by substring.
