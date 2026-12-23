# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
PREFIX ?= /usr
CC ?= cc
CFLAGS ?= -O2 -pipe
override CFLAGS += -std=gnu99 -Wall -Wextra

all: milux-venc

milux-venc: milux-venc.c tegra-msenc-uapi.h
	$(CC) $(CFLAGS) $(CPPFLAGS) -I. -o $@ milux-venc.c $(LDFLAGS) -lm -lpthread

install: milux-venc
	install -Dm755 milux-venc $(DESTDIR)$(PREFIX)/bin/milux-venc

clean:
	rm -f milux-venc

.PHONY: all install clean
