#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 psigod
# vbench.sh hw|sw clip  -> /var/tmp/vbench-<mode>-<clip>.log
# Plays a clip to glimagesink (sync on, real time) and logs fps/drops
# (fpsdisplaysink), process CPU and whole-system CPU.
mode=$1; clip=$2; log=/var/tmp/vbench-$mode-$(basename $clip).log
[ -n "$VB_LIB" ] && export LD_LIBRARY_PATH=$VB_LIB
export GST_PLUGIN_PATH=$HOME/vde/plugins:$HOME/vde/gst GST_REGISTRY=/var/tmp/gstreg-nb12.bin
case $mode in
hw) dec="v4l2slh264dec ! nb12glconvert ! queue max-size-buffers=3 max-size-time=0 max-size-bytes=0" ;;
sw) dec="avdec_h264" ;;
esac
read -r _ u0 n0 s0 i0 w0 q0 sq0 _ < /proc/stat
t0=$(date +%s.%N)
gst-launch-1.0 -v filesrc location=$clip ! h264parse ! $dec ! \
	fpsdisplaysink video-sink=glimagesink text-overlay=false sync=true \
	> /var/tmp/vbench.out 2>&1
st=$?
read -r _ u1 n1 s1 i1 w1 q1 sq1 _ < /proc/stat
t1=$(date +%s.%N)
times > /var/tmp/vbench.times
busy=$(( (u1+n1+s1+q1+sq1) - (u0+n0+s0+q0+sq0) )); all=$(( busy + (i1+w1) - (i0+w0) ))
{
	echo "mode $mode clip $clip exit $st wall $(echo "$t1 - $t0" | bc)"
	grep -o "last-message = rendered: [0-9]*, dropped: [0-9]*, current: [0-9.]*, average: [0-9.]*" /var/tmp/vbench.out | tail -1
	echo "children user/sys: $(tail -1 /var/tmp/vbench.times)"
	echo "system busy: $(( 100 * busy / all ))% of 4 cores"
	grep -i -E "error|warn" /var/tmp/vbench.out | head -3
} > $log
