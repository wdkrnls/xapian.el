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

## Searching man pages

`man-search.el` indexes the man pages on your system and searches them,
in the style of the notman shell command. Each page is rendered once
with `man`, its section headings are found, and the body of each section
is indexed under a prefix named after that section — so `description:`
searches within DESCRIPTION sections, `synopsis:` within SYNOPSIS, and a
bare word searches the whole page.

It needs `man` and `find`, and it indexes whatever `man` itself would
show: the directories from `MANPATH`, your `GUIX_ENVIRONMENT` profile,
`manpath(1)`'s answer, `/usr/share/man`, `/usr/local/share/man` and
`~/.guix-profile/share/man`.  Set `man-search-roots` to override that.

```elisp
(require 'man-search)
```

```
M-x man-search-reindex
M-x man-search RET inverse function
```

Building the index is the slow part, because it runs `man` once per
page: a few thousand pages takes several minutes.  You do it once, and
after that `M-x man-search-update` re-reads only the pages whose size or
modification time has changed, which is what you want after installing
or removing a package.  Searching without an index signals an error
naming the command to run.

### Queries

A query is ordinary Xapian syntax — `AND`, `OR`, `NOT`, `NEAR`,
`"quoted phrases"` — plus a prefix for every section heading any page
uses, and two prefixes that come from a page's structure rather than its
text:

```
inverse function           a bare word searches the whole page
description:encoding       within DESCRIPTION sections
synopsis:                 every page that has a SYNOPSIS
examples:glob              within EXAMPLES sections
has:see_also               pages containing a SEE ALSO section
section:3                  pages from manual section 3
section:3 AND bugs:        section 3 pages that have a BUGS section
```

The section prefixes are not a fixed list: they are generated from the
headings the pages actually have, so `reporting_bugs:`, `colophon:` and
anything else a page uses are all available.  `has:` takes the same
names, and `section:3` also finds `3p` and other subsections.

### Results

Results land in a `tabulated-list-mode` buffer with the page, its path,
its score, and a snippet of the matched text:

```
Page                Path                                  Score  Match
emacsclient(1)      /gnu/store/.../man1/emacsclient.1.zst  9.13  ...emacsclient is a program...
```

`RET` opens the page at the match; `g` runs the search again.  Because
the page is re-rendered at the width the index was built at, the match
is exactly where the snippet said it was.

### Configuring what gets indexed

```elisp
(setq man-search-languages "all")   ; every translation, not just the untranslated
(setq man-search-languages "de")    ; untranslated pages plus German
(setq man-search-width 100)         ; render wider; reindex to take effect
(setq man-search-roots '("/usr/share/man"))
```

By default only the untranslated pages are indexed, which is what `man`
shows when there is no locale-specific version.  `man-search-width`
changes how pages are rendered, and since every recorded offset is an
offset into text rendered at that width, changing it means reindexing.

### When a page doesn't turn up

```
M-x man-search-inspect RET emacsclient RET emacsclient
```

reports, for a given page, which roots were searched and how many pages
each contributed, what `find` can see for that page, and for each file
found whether the index holds it, whether it rendered, and whether the
word survives the rendering.  Those are the three things that have to be
true for a search to find it, and the report says which one is false.

## Searching Info manuals

`info-search.el` indexes the Info manuals on your system, in the style
of the shell command `noinfo`.  One document is one node, holding the
node's text, and each manual's hierarchy is flattened into the index so
that a prefix can reach down the tree.

```elisp
(require 'info-search)
```

```
M-x info-search-reindex
M-x info-search RET inverse function
```

Building the index runs `info --subnodes` once per manual, which is much
cheaper than the man page index — a few hundred manuals in well under a
minute.  `M-x info-search-update` re-reads only the manuals whose file
has changed.

### Queries

A query is ordinary Xapian syntax — `AND`, `OR`, `NOT`, `NEAR`,
`"quoted phrases"` — plus these prefixes:

```
inverse function         a bare word searches the node's own name, title,
                         body and menus
body:encoding            within a node's text
menu:                    nodes whose menu matches
node:regexp              the Regexp Search node and everything under it
chapter:6                chapter 6 and everything under it
manual:emacs             one manual; also by its dir label, manual:Emacs
language:ko              Korean manuals; lang: is an alias
language:es AND node:    compose with anything else
```

`node:` and `chapter:` are the interesting ones.  Every node carries its
ancestors' names and numbers as well as its own, so `node:regexp` finds
the Regexp Search node *and* every node beneath it, and `chapter:6` finds
chapter 6 and everything under it.  A bare word does not do this — it
searches the node's own name, title, body and menus — so a search for
`regexp` returns the nodes that actually mention it, while `node:regexp`
returns the whole subtree.

### Results

Results land in a `tabulated-list-mode` buffer with the manual's long
name, the node as `(target)name`, the language, the score, and a snippet
of the matched text:

```
Manual              Node                      Lang  Score  Match
Emacs Lisp Intro    (eintr)Regexp Search      en    8.42   ...Regexp Search...
```

The node column is a string Info accepts, so `RET` opens the node in the
real Info reader, and the same string works in `M-: (info
"(eintr)Regexp Search")`.  `v` shows the text the index stored instead,
which is what was searched — the way to see why a node matched when the
rendered page looks different, or to read a manual that Info cannot
reach from your `INFOPATH`.

### Language

Every translation is indexed and the language is a field, so one index
serves every language: a query with no `language:` sees all of them, and
`language:ko` narrows to Korean.  Codes are lowercase two-letter, and a
regional variant collapses onto its language, so `language:es` finds
`guix.es_ES` as well as `guix.es`.

A manual whose name carries no language suffix is filed under
`info-search-default-language`, which defaults to `"en"`, so
`language:en` finds the untranslated manuals.  Set it to nil if you would
rather such manuals carry no language at all and match no `language:`
query.  If a translated manual in your tree goes unrecognised — because
its suffix is not in `info-search-language-codes` — add the code; a
hyphen only counts as a language separator when its first two letters
are a known code, so `dired-x` and `pcl-cvs` stay what they look like.

### When a node doesn't turn up

```
M-x info-search-inspect RET eintr RET regexp
```

reports which roots were searched, what the dir files say about the
manual, what language it is filed under, whether `info` can render it,
how many nodes that produced, and the first node whose text contains the
word.  Those are the things that have to be true for a search to find a
node, and the report says which one is false.
