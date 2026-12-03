# Makefile for the Emacs Xapian dynamic module.
#
#   make check        build + run the module smoke tests
#   make check-docs   run the docs-search tests (needs docs.el)
#   make check-all    both
#   make install      install under $(PREFIX)
#   make clean

EMACS ?= emacs
CXX   ?= c++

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

DOCS_DIR ?= ../docs.el

CPPFLAGS += $(XAPIAN_CFLAGS)
ifneq ($(strip $(EMACS_INCLUDE)),)
CPPFLAGS += -I$(EMACS_INCLUDE)
endif

CXXFLAGS ?= -O2 -g -Wall -Wextra -fPIC -std=c++17
LDFLAGS  += -shared
LDLIBS   += $(XAPIAN_LIBS) -lpthread

PREFIX ?= $(HOME)/.local
LISPDIR = $(DESTDIR)$(PREFIX)/share/emacs/site-lisp/xapian

.PHONY: all clean install check check-docs check-all

all: $(MODULE)

$(MODULE): xapian-module.cc
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $(LDFLAGS) -o $@ $< $(LDLIBS)

check: $(MODULE)
	$(EMACS) -Q --batch -L . -l xapian.el -l xapian-example.el -l xapian-check.el

check-docs: $(MODULE)
	$(EMACS) -Q --batch -L . -L $(DOCS_DIR) -l docs-search-check.el

check-all: check check-docs

install: $(MODULE)
	install -d $(LISPDIR)
	install -m 644 xapian.el xapian-example.el $(LISPDIR)
	install -m 755 $(MODULE) $(LISPDIR)

clean:
	rm -f $(MODULE)
