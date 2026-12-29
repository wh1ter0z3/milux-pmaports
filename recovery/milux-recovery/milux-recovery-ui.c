// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 psigod
//
// milux-recovery-ui: the screens of the MiLux recovery, on the framebuffer, with the touchscreen and the
// keys (Volume Up/Down move, Power selects: a touch surprise can never lock the user out). The recovery's
// logic is a shell script (main.sh); each call shows one screen and returns.
//
//   ui menu TITLE SUBTITLE ITEM...   prints the chosen item's number (0-based)
//   ui msg TITLE TEXT                shows TEXT ('\n' = new line) until a tap or key
//   ui confirm TITLE TEXT YES        exit 0 for YES, 1 for Cancel
//   ui log TITLE FILE                follows FILE until a line starting "@@DONE", then waits for a tap
//   ui pin TITLE                     number pad; prints the digits
//   ui reboot [ARG]                  reboot (ARG: bootloader, recovery, ...)
//   ui poweroff

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/fb.h>
#include <linux/input.h>
#include <linux/reboot.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#include "font.h"

static int W, H, stride, bpp;
static uint8_t *fbmem;
static uint32_t *buf;
static struct fb_var_screeninfo vi;

#define BG 0x101418
#define FG 0xe8eaed
#define DIM 0x9aa0a6
#define BTN 0x263040
#define SEL 0x2f6fd6
#define RED 0xb3261e

static void fb_open(void)
{
	struct fb_fix_screeninfo fi;
	int fd = open("/dev/fb0", O_RDWR);
	if (fd < 0 || ioctl(fd, FBIOGET_VSCREENINFO, &vi) || ioctl(fd, FBIOGET_FSCREENINFO, &fi)) {
		perror("fb0");
		exit(2);
	}
	W = vi.xres; H = vi.yres; stride = fi.line_length; bpp = vi.bits_per_pixel;
	fbmem = mmap(NULL, fi.smem_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (fbmem == MAP_FAILED) { perror("mmap"); exit(2); }
	ioctl(fd, FBIOBLANK, FB_BLANK_UNBLANK);
	buf = malloc((size_t)W * H * 4);
}

static void flip(void)
{
	for (int y = 0; y < H; y++) {
		uint8_t *row = fbmem + (size_t)(y + vi.yoffset) * stride;
		for (int x = 0; x < W; x++) {
			uint32_t c = buf[y * W + x], r = c >> 16 & 255, g = c >> 8 & 255, b = c & 255;
			if (bpp == 32) {
				((uint32_t *)row)[x] = r << vi.red.offset | g << vi.green.offset | b << vi.blue.offset;
			} else if (bpp == 16) {
				((uint16_t *)row)[x] = (uint16_t)((r >> (8 - vi.red.length)) << vi.red.offset |
					(g >> (8 - vi.green.length)) << vi.green.offset | (b >> (8 - vi.blue.length)) << vi.blue.offset);
			}
		}
	}
}

static void rect(int x, int y, int w, int h, uint32_t c)
{
	for (int j = y < 0 ? 0 : y; j < y + h && j < H; j++)
		for (int i = x < 0 ? 0 : x; i < x + w && i < W; i++) buf[j * W + i] = c;
}

static uint32_t mix(uint32_t a, uint32_t b, int t)	/* b over a, t 0..255 */
{
	uint32_t r = ((a >> 16 & 255) * (255 - t) + (b >> 16 & 255) * t) / 255;
	uint32_t g = ((a >> 8 & 255) * (255 - t) + (b >> 8 & 255) * t) / 255;
	uint32_t bl = ((a & 255) * (255 - t) + (b & 255) * t) / 255;
	return r << 16 | g << 8 | bl;
}

static const struct glyph *gl(int big, int c) { return (big ? font_big_g : font_body_g) + (c >= 32 && c < 127 ? c - 32 : '?' - 32); }

static int text_w(int big, const char *s)
{
	int w = 0;
	for (; *s && *s != '\n'; s++) w += gl(big, (unsigned char)*s)->adv;
	return w;
}

static int text(int x, int y, int big, uint32_t col, const char *s)	/* one line; returns the end x */
{
	const unsigned char *d = big ? font_big_d : font_body_d;
	int h = big ? FONT_BIG_H : FONT_BODY_H;
	for (; *s && *s != '\n'; s++) {
		const struct glyph *g = gl(big, (unsigned char)*s);
		for (int j = 0; j < h; j++) {
			int yy = y + j;
			if (yy < 0 || yy >= H) continue;
			for (int i = 0; i < g->w; i++) {
				int xx = x + i, a = d[g->off + j * g->w + i];
				if (a && xx >= 0 && xx < W) buf[yy * W + xx] = mix(buf[yy * W + xx], col, a);
			}
		}
		x += g->adv;
	}
	return x;
}

/* wrapped text from y; returns the y below it */
static int para(int x, int y, int maxw, uint32_t col, const char *s)
{
	char line[512];
	while (*s) {
		int n = 0, lastsp = -1, w = 0;
		while (s[n] && s[n] != '\n' && n < 500) {
			w += gl(0, (unsigned char)s[n])->adv;
			if (w > maxw) break;
			if (s[n] == ' ') lastsp = n;
			n++;
		}
		if (s[n] && s[n] != '\n' && lastsp > 0) n = lastsp;
		memcpy(line, s, n); line[n] = 0;
		text(x, y, 0, col, line);
		y += FONT_BODY_H + 6;
		s += n;
		while (*s == ' ') s++;
		if (*s == '\n') s++;
	}
	return y;
}

/* ---- input: all /dev/input/event*, taps (touch release) and keys */
struct dev { int fd, touch, minx, maxx, miny, maxy; };
static struct dev devs[16];
static int ndev, tx, ty, down;

static void input_open(void)
{
	DIR *d = opendir("/dev/input");
	struct dirent *e;
	while (d && (e = readdir(d)) && ndev < 16) {
		if (strncmp(e->d_name, "event", 5)) continue;
		char p[300];
		snprintf(p, sizeof p, "/dev/input/%s", e->d_name);
		int fd = open(p, O_RDONLY | O_NONBLOCK);
		if (fd < 0) continue;
		struct dev *v = &devs[ndev++];
		memset(v, 0, sizeof *v);
		v->fd = fd;
		struct input_absinfo ax, ay;
		if (!ioctl(fd, EVIOCGABS(ABS_MT_POSITION_X), &ax) && !ioctl(fd, EVIOCGABS(ABS_MT_POSITION_Y), &ay) && ax.maximum > 0) {
			v->touch = 1; v->minx = ax.minimum; v->maxx = ax.maximum; v->miny = ay.minimum; v->maxy = ay.maximum;
		} else if (!ioctl(fd, EVIOCGABS(ABS_X), &ax) && !ioctl(fd, EVIOCGABS(ABS_Y), &ay) && ax.maximum > 0) {
			v->touch = 1; v->minx = ax.minimum; v->maxx = ax.maximum; v->miny = ay.minimum; v->maxy = ay.maximum;
		}
	}
	if (d) closedir(d);
}

enum { EV_NONE, EV_TAP, EV_UP, EV_DOWN, EV_OK };

/* waits up to ms (-1: forever); EV_TAP with tx/ty in screen pixels */
static int next_event(int ms)
{
	struct pollfd p[16];
	for (int i = 0; i < ndev; i++) { p[i].fd = devs[i].fd; p[i].events = POLLIN; }
	if (poll(p, ndev, ms) <= 0) return EV_NONE;
	for (int i = 0; i < ndev; i++) {
		struct input_event ev;
		struct dev *v = &devs[i];
		while (read(v->fd, &ev, sizeof ev) == sizeof ev) {
			if (ev.type == EV_ABS && v->touch) {
				if (ev.code == ABS_MT_POSITION_X || ev.code == ABS_X)
					tx = (int)((long)(ev.value - v->minx) * W / (v->maxx - v->minx + 1));
				else if (ev.code == ABS_MT_POSITION_Y || ev.code == ABS_Y)
					ty = (int)((long)(ev.value - v->miny) * H / (v->maxy - v->miny + 1));
				else if (ev.code == ABS_MT_TRACKING_ID) {
					if (ev.value >= 0) down = 1;
					else if (down) { down = 0; return EV_TAP; }
				}
			} else if (ev.type == EV_KEY) {
				if (ev.code == BTN_TOUCH) {
					if (ev.value) down = 1;
					else if (down) { down = 0; return EV_TAP; }
				} else if (ev.value == 1) {
					if (ev.code == KEY_VOLUMEUP) return EV_UP;
					if (ev.code == KEY_VOLUMEDOWN) return EV_DOWN;
					if (ev.code == KEY_POWER || ev.code == KEY_ENTER || ev.code == KEY_HOME) return EV_OK;
				}
			}
		}
	}
	return EV_NONE;
}

/* ---- screens */
#define MARGIN 80
#define BTN_H 150
#define BTN_GAP 28

static void header(const char *title, const char *sub)
{
	rect(0, 0, W, H, BG);
	text(MARGIN, 90, 1, FG, title);
	if (sub && *sub) para(MARGIN, 90 + FONT_BIG_H + 20, W - 2 * MARGIN, DIM, sub);
}

static void button(int y, const char *label, int selected, uint32_t base)
{
	rect(MARGIN, y, W - 2 * MARGIN, BTN_H, selected ? SEL : base);
	text(MARGIN + 50, y + (BTN_H - FONT_BODY_H) / 2, 0, FG, label);
}

static int menu(const char *title, const char *sub, int n, char **items)
{
	int sel = 0, top = 420;
	for (;;) {
		header(title, sub);
		for (int i = 0; i < n; i++) button(top + i * (BTN_H + BTN_GAP), items[i], i == sel, BTN);
		text(MARGIN, H - 90, 0, DIM, "Tap, or Volume Up/Down and Power");
		flip();
		int e = next_event(-1);
		if (e == EV_UP) sel = (sel + n - 1) % n;
		else if (e == EV_DOWN) sel = (sel + 1) % n;
		else if (e == EV_OK) return sel;
		else if (e == EV_TAP && tx >= MARGIN && tx < W - MARGIN && ty >= top) {
			int i = (ty - top) / (BTN_H + BTN_GAP);
			if (i < n && (ty - top) % (BTN_H + BTN_GAP) < BTN_H) return i;
		}
	}
}

static void unescape(char *s)
{
	char *o = s;
	for (; *s; s++) {
		if (s[0] == '\\' && s[1] == 'n') { *o++ = '\n'; s++; } else *o++ = *s;
	}
	*o = 0;
}

static void wait_ok(void)
{
	for (;;) { int e = next_event(-1); if (e == EV_TAP || e == EV_OK) return; }
}

static void msg(const char *title, char *t)
{
	unescape(t);
	header(title, NULL);
	para(MARGIN, 90 + FONT_BIG_H + 40, W - 2 * MARGIN, FG, t);
	button(H - 260, "OK", 1, BTN);
	flip();
	wait_ok();
}

static int confirm(const char *title, char *t, const char *yes)
{
	int sel = 1;
	unescape(t);
	for (;;) {
		header(title, NULL);
		para(MARGIN, 90 + FONT_BIG_H + 40, W - 2 * MARGIN, FG, t);
		int y1 = H - 2 * (BTN_H + BTN_GAP) - 100, y2 = y1 + BTN_H + BTN_GAP;
		button(y1, yes, sel == 0, RED);
		button(y2, "Cancel", sel == 1, BTN);
		flip();
		int e = next_event(-1);
		if (e == EV_UP || e == EV_DOWN) sel ^= 1;
		else if (e == EV_OK) return sel == 0 ? 0 : 1;
		else if (e == EV_TAP && tx >= MARGIN && tx < W - MARGIN) {
			if (ty >= y1 && ty < y1 + BTN_H) return 0;
			if (ty >= y2 && ty < y2 + BTN_H) return 1;
		}
	}
}

/* the last lines of FILE (installer output: "ui_print X" shown as X, progress lines left out) */
static int logview(const char *title, const char *file)
{
	static char data[1 << 20];
	int done = 0;
	for (;;) {
		FILE *f = fopen(file, "r");
		size_t n = 0;
		if (f) { n = fread(data, 1, sizeof data - 1, f); fclose(f); }
		data[n] = 0;
		char *lines[4096]; int nl = 0;
		for (char *p = data; *p && nl < 4096;) {
			char *e = strchr(p, '\n');
			if (e) *e = 0;
			if (!strncmp(p, "@@DONE", 6)) done = 1;
			else if (!strncmp(p, "ui_print ", 9)) lines[nl++] = p + 9;
			else if (strncmp(p, "progress ", 9) && strncmp(p, "set_progress ", 13) && strcmp(p, "ui_print")) lines[nl++] = p;
			if (!e) break;
			p = e + 1;
		}
		header(title, done ? "Finished." : "Working... do not turn the tablet off.");
		int y = 90 + FONT_BIG_H + 120, room = (H - 300 - y) / (FONT_BODY_H + 6);
		for (int i = nl > room ? nl - room : 0; i < nl; i++) {
			char cut[160];
			snprintf(cut, sizeof cut, "%s", lines[i]);
			while (text_w(0, cut) > W - 2 * MARGIN && strlen(cut) > 4) cut[strlen(cut) - 1] = 0;
			text(MARGIN, y, 0, FG, cut);
			y += FONT_BODY_H + 6;
		}
		if (done) button(H - 260, "OK", 1, BTN);
		flip();
		if (done) { wait_ok(); return 0; }
		next_event(500);
	}
}

static void pin(const char *title)
{
	char d[17] = "";
	static const char *keys[12] = { "1", "2", "3", "4", "5", "6", "7", "8", "9", "Del", "0", "OK" };
	int kw = (W - 2 * MARGIN - 2 * BTN_GAP) / 3, kh = 170, top = H - 4 * (kh + BTN_GAP) - 120, sel = 0;
	for (;;) {
		header(title, "Your MiLux PIN");
		char dots[40] = "";
		for (size_t i = 0; i < strlen(d); i++) strcat(dots, "* ");
		text(MARGIN, top - 160, 1, FG, dots);
		for (int i = 0; i < 12; i++) {
			int x = MARGIN + (i % 3) * (kw + BTN_GAP), y = top + (i / 3) * (kh + BTN_GAP);
			rect(x, y, kw, kh, i == sel ? SEL : BTN);
			text(x + (kw - text_w(1, keys[i])) / 2, y + (kh - FONT_BIG_H) / 2, 1, FG, keys[i]);
		}
		flip();
		int e = next_event(-1), k = -1;
		if (e == EV_UP) sel = (sel + 11) % 12;
		else if (e == EV_DOWN) sel = (sel + 1) % 12;
		else if (e == EV_OK) k = sel;
		else if (e == EV_TAP && ty >= top && tx >= MARGIN) {
			int c = (tx - MARGIN) / (kw + BTN_GAP), r = (ty - top) / (kh + BTN_GAP);
			if (c < 3 && r < 4) k = r * 3 + c;
		}
		if (k < 0) continue;
		if (k == 9) { if (*d) d[strlen(d) - 1] = 0; }
		else if (k == 11) { puts(d); return; }
		else if (strlen(d) < 16) strcat(d, keys[k]);
	}
}

int main(int argc, char **argv)
{
	if (argc < 2) return 2;
	if (!strcmp(argv[1], "reboot") || !strcmp(argv[1], "poweroff")) {
		sync();
		if (!strcmp(argv[1], "poweroff")) syscall(SYS_reboot, LINUX_REBOOT_MAGIC1, LINUX_REBOOT_MAGIC2, LINUX_REBOOT_CMD_POWER_OFF, NULL);
		else if (argc > 2 && *argv[2]) syscall(SYS_reboot, LINUX_REBOOT_MAGIC1, LINUX_REBOOT_MAGIC2, LINUX_REBOOT_CMD_RESTART2, argv[2]);
		else syscall(SYS_reboot, LINUX_REBOOT_MAGIC1, LINUX_REBOOT_MAGIC2, LINUX_REBOOT_CMD_RESTART, NULL);
		perror("reboot");
		return 1;
	}
	fb_open();
	input_open();
	if (!strcmp(argv[1], "menu") && argc >= 5) { printf("%d\n", menu(argv[2], argv[3], argc - 4 > 9 ? 9 : argc - 4, argv + 4)); return 0; }
	if (!strcmp(argv[1], "msg") && argc == 4) { msg(argv[2], argv[3]); return 0; }
	if (!strcmp(argv[1], "confirm") && argc == 5) return confirm(argv[2], argv[3], argv[4]);
	if (!strcmp(argv[1], "log") && argc == 4) return logview(argv[2], argv[3]);
	if (!strcmp(argv[1], "pin") && argc == 3) { pin(argv[2]); return 0; }
	return 2;
}
