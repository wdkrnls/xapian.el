# Makefile for the Emacs Xapian dynamic module.
#
#   make            build the module
#   make check      build + run the bundled example
#   make install    install under $(PREFIX)
#   make clean

EMACS ?= emacs
CXX   ?= c++

MODULE_SUFFIX := $(shell $(EMACS) -Q --batch --eval '(princ module-file-suffix)' 2>/dev/null)
MODULE        := xapian-module$(MODULE_SUFFIX)

# Where emacs-module.h lives.  Override if this guess is wrong:
#   make EMACS_INCLUDE=/path/to/emacs/src
EMACS_INCLUDE ?= $(shell \
  for d in /usr/include /usr/local/include /usr/include/emacs \
           /opt/homebrew/include "$$HOME/include"; do \
    test -f "$$d/emacs-module.h" && { echo "$$d"; break; }; \
  done)

XAPIAN_CFLAGS := $(shell pkg-config --cflags xapian-core)
XAPIAN_LIBS   := $(shell pkg-config --libs xapian-core)

CPPFLAGS += $(XAPIAN_CFLAGS)
ifneq ($(strip $(EMACS_INCLUDE)),)
CPPFLAGS += -I$(EMACS_INCLUDE)
endif
CXXFLAGS ?= -O2 -g -Wall -Wextra -fPIC -std=c++17
LDFLAGS  += -shared
LDLIBS   += $(XAPIAN_LIBS) -lpthread

PREFIX ?= $(HOME)/.local
LISPDIR = $(DESTDIR)$(PREFIX)/share/emacs/site-lisp/xapian

.PHONY: all clean install check

all: $(MODULE)

$(MODULE): xapian-module.cc
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $(LDFLAGS) -o $@ $< $(LDLIBS)

check: $(MODULE)
	$(EMACS) -Q --batch -L . -l xapian.el -l xapian-example.el --eval '(progn (xapian-example-index t) (princ (format "%S\n" (xapian-example-search-sync "list accessor"))))'

install: $(MODULE)
	install -d $(LISPDIR)
	install -m 644 xapian.el xapian-example.el $(LISPDIR)
	install -m 755 $(MODULE) $(LISPDIR)

clean:
	rm -f $(MODULE)
