# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
PREFIX ?= /usr
CC ?= cc
PKG_CONFIG ?= pkg-config
CFLAGS ?= -O2 -pipe
override CFLAGS += -std=gnu99 -Wall -Wextra

GST_PLUGIN := libgstmiluxvenc.so
GST_PLUGIN_DIR ?= $(PREFIX)/lib/gstreamer-1.0

all: milux-venc $(GST_PLUGIN)

SRCS := milux-venc.c venc-core.c venc-gpu.c
HDRS := tegra-msenc-uapi.h milux-venc-proto.h venc-gpu.h venc-core.h
GPU_LIBS = $(shell $(PKG_CONFIG) --libs egl glesv2 gbm)
GST_CFLAGS = $(shell $(PKG_CONFIG) --cflags gstreamer-1.0 gstreamer-video-1.0)
GST_LIBS = $(shell $(PKG_CONFIG) --libs gstreamer-1.0 gstreamer-video-1.0)

milux-venc: $(SRCS) $(HDRS)
	$(CC) $(CFLAGS) $(CPPFLAGS) -I. -o $@ $(SRCS) $(LDFLAGS) -lm -lpthread $(GPU_LIBS)

# the GStreamer element (plugin "miluxvenc", element "miluxh264enc")
$(GST_PLUGIN): gstmiluxh264enc.c venc-core.c venc-core.h tegra-msenc-uapi.h
	$(CC) $(CFLAGS) $(CPPFLAGS) -fPIC -shared -fvisibility=hidden -I. $(GST_CFLAGS) \
		-o $@ gstmiluxh264enc.c venc-core.c $(LDFLAGS) -Wl,--no-undefined $(GST_LIBS) -lm -lpthread

install: milux-venc $(GST_PLUGIN)
	install -Dm755 milux-venc $(DESTDIR)$(PREFIX)/bin/milux-venc
	install -Dm755 $(GST_PLUGIN) $(DESTDIR)$(GST_PLUGIN_DIR)/$(GST_PLUGIN)

clean:
	rm -f milux-venc $(GST_PLUGIN)

.PHONY: all install clean
