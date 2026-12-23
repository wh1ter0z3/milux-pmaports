# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
PREFIX ?= /usr
CC ?= cc
PKG_CONFIG ?= pkg-config
CFLAGS ?= -O2 -pipe
override CFLAGS += -std=gnu99 -Wall -Wextra

all: milux-venc

SRCS := milux-venc.c venc-gpu.c
GPU_LIBS := $(shell $(PKG_CONFIG) --libs egl glesv2 gbm)

milux-venc: $(SRCS) tegra-msenc-uapi.h milux-venc-proto.h venc-gpu.h
	$(CC) $(CFLAGS) $(CPPFLAGS) -I. -o $@ $(SRCS) $(LDFLAGS) -lm -lpthread $(GPU_LIBS)

install: milux-venc
	install -Dm755 milux-venc $(DESTDIR)$(PREFIX)/bin/milux-venc

clean:
	rm -f milux-venc

.PHONY: all install clean
