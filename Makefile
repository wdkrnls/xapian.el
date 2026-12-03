# Makefile for the Emacs Xapian dynamic module.
#
#   make              build the module
#   make check        build + run the module smoke tests
#   make check-docs   run the docs-search tests
#   make check-all    both
#   make dist         build an installable tarball
#   make install      install under $(PREFIX)
#   make clean

EMACS ?= emacs
CXX   ?= c++

VERSION       := $(shell sed -n 's/^;; Version: //p' xapian.el | head -1)
PKGNAME       := xapian-$(VERSION)
MODULE_SUFFIX := $(shell $(EMACS) -Q --batch --eval '(princ module-file-suffix)' 2>/dev/null)
MODULE        := xapian-module$(MODULE_SUFFIX)

# Where emacs-module.h lives.  Leave empty under Guix: the shell's
# C_INCLUDE_PATH already points at it.  Override if the guess is wrong:
#   make EMACS_INCLUDE=/path/to/emacs/src
EMACS_INCLUDE ?= $(shell \
  for d in /usr/include /usr/local/include /usr/include/emacs \
           /opt/homebrew/include "$$HOME/include"; do \
    test -f "$$d/emacs-module.h" && { echo "$$d"; break; }; \
  done)

XAPIAN_CFLAGS := $(shell pkg-config --cflags xapian-core 2>/dev/null)
XAPIAN_LIBS   := $(shell pkg-config --libs xapian-core 2>/dev/null)

ifeq ($(strip $(XAPIAN_CFLAGS)),)
$(warning Xapian not found: is pkg-config on PATH and xapian-core installed?)
endif

CPPFLAGS += $(XAPIAN_CFLAGS)
ifneq ($(strip $(EMACS_INCLUDE)),)
CPPFLAGS += -I$(EMACS_INCLUDE)
endif

CXXFLAGS ?= -O2 -g -Wall -Wextra -fPIC -std=c++17
LDFLAGS  += -shared
LDLIBS   += $(XAPIAN_LIBS) -lpthread

PREFIX ?= $(HOME)/.local
LISPDIR = $(DESTDIR)$(PREFIX)/share/emacs/site-lisp/xapian

.PHONY: all clean install check check-docs check-all dist

all: $(MODULE)

$(MODULE): xapian-module.cc
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $(LDFLAGS) -o $@ $< $(LDLIBS)

check: $(MODULE)
	$(EMACS) -Q --batch -L . -l xapian.el -l xapian-example.el -l xapian-check.el

check-docs: $(MODULE)
	$(EMACS) -Q --batch -L . -l docs-search-check.el

check-all: check check-docs

# A tarball whose top directory holds everything package-install-file
# needs: the Lisp, the package descriptor, the module source and the
# Makefile, so the module can be compiled on first use.

PKG_FILES := xapian.el xapian-module.cc Makefile docs-search.el

dist: $(PKG_FILES) xapian-pkg.el
	rm -rf $(PKGNAME) $(PKGNAME).tar
	sed -i 's/^(define-package "xapian" "[^"]*"/(define-package "xapian" "$(VERSION)"/' xapian-pkg.el
	mkdir -p $(PKGNAME)
	cp $(PKG_FILES) xapian-pkg.el $(PKGNAME)/
	tar -cf $(PKGNAME).tar $(PKGNAME)
	rm -rf $(PKGNAME)
	@echo "Wrote $(PKGNAME).tar"

install: $(MODULE)
	install -d $(LISPDIR)
	install -m 644 xapian.el $(LISPDIR)
	install -m 755 $(MODULE) $(LISPDIR)

clean:
	rm -f $(MODULE) $(PKGNAME).tar
	rm -rf $(PKGNAME)
