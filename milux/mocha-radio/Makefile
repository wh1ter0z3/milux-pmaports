# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
PREFIX ?= /usr
CC ?= cc
CFLAGS ?= -Os -pipe
override CFLAGS += -std=gnu99 -Wall -Wextra -Wno-unused-function
PKG_CONFIG ?= pkg-config
WL_PROTO := $(shell $(PKG_CONFIG) --variable=pkgdatadir wayland-protocols)
WL_SCANNER := $(shell $(PKG_CONFIG) --variable=wayland_scanner wayland-scanner)
LIBS := $(shell $(PKG_CONFIG) --libs wayland-client) -lm

all: mocha-radio

xdg-shell-client-protocol.h:
	$(WL_SCANNER) client-header $(WL_PROTO)/stable/xdg-shell/xdg-shell.xml $@
xdg-shell-protocol.c:
	$(WL_SCANNER) private-code $(WL_PROTO)/stable/xdg-shell/xdg-shell.xml $@

mocha-radio: mocha-radio.c xdg-shell-client-protocol.h xdg-shell-protocol.c
	$(CC) $(CFLAGS) $(CPPFLAGS) -I. -o $@ mocha-radio.c xdg-shell-protocol.c $(LDFLAGS) $(LIBS)

install: mocha-radio
	install -Dm755 mocha-radio $(DESTDIR)$(PREFIX)/bin/mocha-radio
	install -Dm644 mocha-radio.desktop $(DESTDIR)$(PREFIX)/share/applications/mocha-radio.desktop

clean:
	rm -f mocha-radio xdg-shell-client-protocol.h xdg-shell-protocol.c

.PHONY: all install clean
