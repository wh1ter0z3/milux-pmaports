# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# Built on the tablet. Headers: apk fetch gstreamer-dev gst-plugins-base-dev glib-dev
# libdrm-dev, plus the GL/KHR headers of our mesa-dev apk, unpacked into $(SYSROOT).
# Installing them would pull Alpine's mesa-dev and replace our Mesa.
# The package build is aport/APKBUILD (milux-video).
SYSROOT ?= $(HOME)/vde/sysroot/usr
GLINC ?= $(HOME)/bin/glinc
CFLAGS ?= -O2 -Wall
INC = -I$(GLINC) -I$(SYSROOT)/include -I$(SYSROOT)/include/gstreamer-1.0 -I$(SYSROOT)/lib/gstreamer-1.0/include \
      -I$(SYSROOT)/include/glib-2.0 -I$(SYSROOT)/lib/glib-2.0/include
L = /usr/lib
GST = $(L)/libgstreamer-1.0.so.0 $(L)/libgstbase-1.0.so.0 $(L)/libgstvideo-1.0.so.0 \
      $(L)/libgstallocators-1.0.so.0 $(L)/libgobject-2.0.so.0 $(L)/libglib-2.0.so.0

all: libgstnb12gl.so nb12-egltest

libgstnb12gl.so: gstnb12glconvert.c
	$(CC) $(CFLAGS) -shared -fPIC -o $@ $< $(INC) $(L)/libgstgl-1.0.so.0 $(GST)

nb12-egltest: nb12-egltest.c
	$(CC) $(CFLAGS) -o $@ $< $(INC) $(L)/libEGL.so.1 $(L)/libGLESv2.so.2 $(L)/libgbm.so.1 \
		$(L)/libgstapp-1.0.so.0 $(GST)

install: libgstnb12gl.so
	install -Dm644 libgstnb12gl.so $(DESTDIR)/usr/lib/gstreamer-1.0/libgstnb12gl.so
	install -Dm755 vplay $(DESTDIR)/usr/bin/vplay

clean:
	rm -f libgstnb12gl.so nb12-egltest
