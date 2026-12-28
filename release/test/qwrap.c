// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 psigod
// qwrap: run an aarch64 binary of a recovery ramdisk under qemu-aarch64-static inside a chroot, without a
// binfmt_misc entry. test-recovery-zip.sh renames each ELF X to X.aarch64 and puts a copy of this (static x86_64)
// program at X. argv[0] is passed through (-0), so toybox/toolbox/ziptool still dispatch on the applet name.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv)
{
	char self[4096], real[4200];
	ssize_t n = readlink("/proc/self/exe", self, sizeof(self) - 1);
	if (n <= 0) { perror("qwrap: /proc/self/exe"); return 127; }
	self[n] = 0;
	snprintf(real, sizeof(real), "%s.aarch64", self);
	char **av = calloc(argc + 5, sizeof(char *));
	int i = 0;
	av[i++] = "/usr/bin/qemu-aarch64-static";
	av[i++] = "-0";
	av[i++] = argv[0];
	av[i++] = real;
	for (int k = 1; k < argc; k++) av[i++] = argv[k];
	av[i] = NULL;
	execv(av[0], av);
	perror("qwrap: exec qemu-aarch64-static");
	return 127;
}
