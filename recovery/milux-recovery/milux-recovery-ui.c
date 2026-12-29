// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 psigod
//
// milux-recovery-ui: the screens of the MiLux recovery, drawn on the framebuffer; the touchscreen and the
// keys (Volume Up/Down move, Power selects: a touch surprise can never lock the user out). The recovery's
// logic is a shell script (main.sh); each call shows one screen and returns.
//
//   ui splash                        the logo, at boot (returns at once)
//   ui menu TITLE SUBTITLE ITEM...   prints the chosen item's number (0-based). An item starting with '*' is the
//                                    primary action, with '!' a destructive one (the mark is not shown)
//   ui msg TITLE TEXT                TEXT ('\n' = new line) until OK
//   ui confirm TITLE TEXT YES        exit 0 for YES, 1 for Cancel
//   ui log TITLE FILE                follows FILE until a line starting "@@DONE", then waits for OK
//   ui usbwait TITLE TEXT            the penguin plugging in its USB cable (animated) and TEXT, until OK
//   ui pin TITLE                     number pad; prints the digits
//   ui reboot [ARG] | poweroff
//   ui charger                       the charger input for a PC's USB port: 500 mA, VINDPM 200 mV over the
//                                    battery (as MiLux's mocha-power.sh; asked for more, the port cuts VBUS and
//                                    USB drops out about once a second)

#include <dirent.h>
#include <fcntl.h>
#include <linux/fb.h>
#include <linux/i2c-dev.h>
#include <linux/input.h>
#include <linux/reboot.h>
#include <math.h>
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

#include "assets.h"

/* palette */
#define BG_TOP 0x0d1117
#define BG_BOT 0x161c26
#define CARD 0x1d2430
#define CARD_HI 0x262f3d
#define LINE 0x2c3644
#define FG 0xf1f3f5
#define DIM 0x98a2b0
#define ACCENT 0x3b82f6
#define ACCENT_HI 0x5b9bff
#define DANGER 0xf26d6d
#define DANGER_BG 0x3a1d22

static int W, H, stride, bpp;
static uint8_t *fbmem;
static uint32_t *buf;
static struct fb_var_screeninfo vi;

/* ---- framebuffer */
/* MILUX_UI_PREVIEW=FILE.ppm: draw the first frame of a screen into FILE instead of the framebuffer, then exit
 * (to look at the screens on a computer) */
static const char *preview;

static void fb_open(void)
{
	struct fb_fix_screeninfo fi;
	if ((preview = getenv("MILUX_UI_PREVIEW"))) {
		W = 1536; H = 2048; buf = malloc((size_t)W * H * 4);
		return;
	}
	int fd = open("/dev/fb0", O_RDWR);
	if (fd < 0 || ioctl(fd, FBIOGET_VSCREENINFO, &vi) || ioctl(fd, FBIOGET_FSCREENINFO, &fi)) { perror("fb0"); exit(2); }
	W = vi.xres; H = vi.yres; stride = fi.line_length; bpp = vi.bits_per_pixel;
	fbmem = mmap(NULL, fi.smem_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (fbmem == MAP_FAILED) { perror("mmap"); exit(2); }
	ioctl(fd, FBIOBLANK, FB_BLANK_UNBLANK);
	buf = malloc((size_t)W * H * 4);
}

static void flip(void)
{
	if (preview) {
		FILE *f = fopen(preview, "wb");
		fprintf(f, "P6\n%d %d\n255\n", W, H);
		for (int i = 0; i < W * H; i++) { uint32_t c = buf[i]; fputc(c >> 16 & 255, f); fputc(c >> 8 & 255, f); fputc(c & 255, f); }
		fclose(f);
		exit(0);
	}
	for (int y = 0; y < H; y++) {
		uint8_t *row = fbmem + (size_t)(y + vi.yoffset) * stride;
		const uint32_t *src = buf + (size_t)y * W;
		for (int x = 0; x < W; x++) {
			uint32_t c = src[x], r = c >> 16 & 255, g = c >> 8 & 255, b = c & 255;
			if (bpp == 32)
				((uint32_t *)row)[x] = r << vi.red.offset | g << vi.green.offset | b << vi.blue.offset;
			else if (bpp == 16)
				((uint16_t *)row)[x] = (uint16_t)((r >> (8 - vi.red.length)) << vi.red.offset |
					(g >> (8 - vi.green.length)) << vi.green.offset | (b >> (8 - vi.blue.length)) << vi.blue.offset);
		}
	}
}

static uint32_t mix(uint32_t a, uint32_t b, int t)	/* b over a, t 0..255 */
{
	uint32_t r = ((a >> 16 & 255) * (255 - t) + (b >> 16 & 255) * t) / 255;
	uint32_t g = ((a >> 8 & 255) * (255 - t) + (b >> 8 & 255) * t) / 255;
	uint32_t bl = ((a & 255) * (255 - t) + (b & 255) * t) / 255;
	return r << 16 | g << 8 | bl;
}

static void blend(int x, int y, uint32_t c, int a)
{
	if (x < 0 || y < 0 || x >= W || y >= H || a <= 0) return;
	uint32_t *p = &buf[y * W + x];
	*p = a >= 255 ? c : mix(*p, c, a);
}

static void background(void)
{
	for (int y = 0; y < H; y++) {
		uint32_t c = mix(BG_TOP, BG_BOT, y * 255 / H);
		for (int x = 0; x < W; x++) buf[y * W + x] = c;
	}
}

/* rounded rectangle, anti-aliased corners; alpha 0..255 */
static void rrect(int x, int y, int w, int h, int r, uint32_t c, int alpha)
{
	if (r * 2 > h) r = h / 2;
	if (r * 2 > w) r = w / 2;
	for (int j = 0; j < h; j++) {
		int yy = y + j;
		if (yy < 0 || yy >= H) continue;
		for (int i = 0; i < w; i++) {
			int cx = i < r ? r - i : i >= w - r ? i - (w - r - 1) : 0;
			int cy = j < r ? r - j : j >= h - r ? j - (h - r - 1) : 0;
			int a = alpha;
			if (cx && cy) {
				float d = sqrtf((float)(cx - 0.5f) * (cx - 0.5f) + (float)(cy - 0.5f) * (cy - 0.5f));
				float cov = (float)r - d + 0.5f;
				if (cov <= 0) continue;
				if (cov < 1) a = (int)(alpha * cov);
			}
			blend(x + i, yy, c, a);
		}
	}
}

/* soft shadow under a card: a few widening translucent layers */
static void shadow(int x, int y, int w, int h, int r)
{
	for (int k = 6; k >= 1; k--) rrect(x - k * 2, y - k + 10, w + k * 4, h + k * 3, r + k * 2, 0x000000, 10);
}

static void circle(int cx, int cy, int r, uint32_t c, int alpha) { rrect(cx - r, cy - r, 2 * r, 2 * r, r, c, alpha); }

/* ---- text */
enum { SMALL, BODY, BIG };
struct font { int h; const struct glyph *g; const unsigned char *d; };
static const struct font fonts[3] = {
	{ FONT_SMALL_H, font_small_g, font_small_d }, { FONT_BODY_H, font_body_g, font_body_d }, { FONT_BIG_H, font_big_g, font_big_d } };

static const struct glyph *gl(int f, int c) { return fonts[f].g + (c >= 32 && c < 128 ? c - 32 : '?' - 32); }

/* UTF-8 U+00B7 (middle dot, C2 B7) is glyph 127; the C2 lead byte is skipped */
#define SKIP(s) (((unsigned char)*(s)) == 0xc2)
#define GLYPHCODE(s) (((unsigned char)*(s)) == 0xb7 ? 127 : (unsigned char)*(s))

static int text_w(int f, const char *s)
{
	int w = 0;
	for (; *s && *s != '\n'; s++) if (!SKIP(s)) w += gl(f, GLYPHCODE(s))->adv;
	return w;
}

static int text(int x, int y, int f, uint32_t col, const char *s)
{
	const struct font *F = &fonts[f];
	for (; *s && *s != '\n'; s++) {
		if (SKIP(s)) continue;
		const struct glyph *g = gl(f, GLYPHCODE(s));
		for (int j = 0; j < F->h; j++)
			for (int i = 0; i < g->w; i++) {
				int a = F->d[g->off + j * g->w + i];
				if (a) blend(x + i, y + j, col, a);
			}
		x += g->adv;
	}
	return x;
}

static void text_c(int cx, int y, int f, uint32_t col, const char *s) { text(cx - text_w(f, s) / 2, y, f, col, s); }

/* wrapped text; returns the y below it (measure only when col is 0xffffffff) */
static int para(int x, int y, int maxw, int f, uint32_t col, const char *s)
{
	char line[512];
	while (*s) {
		int n = 0, lastsp = -1, w = 0;
		while (s[n] && s[n] != '\n' && n < 500) {
			w += gl(f, (unsigned char)s[n])->adv;
			if (w > maxw) break;
			if (s[n] == ' ') lastsp = n;
			n++;
		}
		if (s[n] && s[n] != '\n' && lastsp > 0) n = lastsp;
		memcpy(line, s, n); line[n] = 0;
		if (col != 0xffffffffu) text(x, y, f, col, line);
		y += fonts[f].h + 8;
		s += n;
		while (*s == ' ') s++;
		if (*s == '\n') { s++; if (*s == '\n') { y += fonts[f].h / 2; s++; } }
	}
	return y;
}

static void logo(int cx, int y, int scale_down)
{
	int w = LOGO_W / scale_down, h = LOGO_H / scale_down;
	for (int j = 0; j < h; j++)
		for (int i = 0; i < w; i++) {
			uint32_t p = logo_px[(j * scale_down) * LOGO_W + i * scale_down];
			blend(cx - w / 2 + i, y + j, p & 0xffffff, p >> 24);
		}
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
		if ((!ioctl(fd, EVIOCGABS(ABS_MT_POSITION_X), &ax) && !ioctl(fd, EVIOCGABS(ABS_MT_POSITION_Y), &ay) && ax.maximum > 0) ||
		    (!ioctl(fd, EVIOCGABS(ABS_X), &ax) && !ioctl(fd, EVIOCGABS(ABS_Y), &ay) && ax.maximum > 0)) {
			v->touch = 1; v->minx = ax.minimum; v->maxx = ax.maximum; v->miny = ay.minimum; v->maxy = ay.maximum;
		}
	}
	if (d) closedir(d);
}

enum { EV_NONE, EV_TAP, EV_UP, EV_DOWN, EV_OK, EV_PRESS };

/* waits up to ms (-1: forever). EV_PRESS when a finger lands (for the pressed look), EV_TAP when it lifts */
static int next_event(int ms)
{
	struct pollfd p[16];
	for (int i = 0; i < ndev; i++) { p[i].fd = devs[i].fd; p[i].events = POLLIN; }
	if (poll(p, ndev, ms) <= 0) return EV_NONE;
	int r = EV_NONE;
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
					if (ev.value >= 0) { if (!down) r = EV_PRESS; down = 1; }
					else if (down) { down = 0; return EV_TAP; }
				}
			} else if (ev.type == EV_KEY) {
				if (ev.code == BTN_TOUCH) {
					if (ev.value) { if (!down) r = EV_PRESS; down = 1; }
					else if (down) { down = 0; return EV_TAP; }
				} else if (ev.value == 1) {
					if (ev.code == KEY_VOLUMEUP) return EV_UP;
					if (ev.code == KEY_VOLUMEDOWN) return EV_DOWN;
					if (ev.code == KEY_POWER || ev.code == KEY_ENTER || ev.code == KEY_HOME) return EV_OK;
				}
			}
		}
	}
	return r;
}

/* ---- shared pieces */
#define MX 96
#define ROW_H 132
#define ROW_GAP 22
#define RAD 30

static void chevron(int x, int cy, uint32_t c)
{
	for (int t = -3; t <= 3; t++)
		for (int k = 0; k < 18; k++) { blend(x + k + t / 2, cy - 18 + k, c, 200); blend(x + k + t / 2, cy + 18 - k, c, 200); }
}

struct item { const char *label; int primary, danger; };

static void row(int y, struct item *it, int selected, int pressed)
{
	int w = W - 2 * MX;
	uint32_t base = it->primary ? ACCENT : it->danger ? DANGER_BG : CARD;
	if (pressed) base = it->primary ? ACCENT_HI : CARD_HI;
	shadow(MX, y, w, ROW_H, RAD);
	rrect(MX, y, w, ROW_H, RAD, base, 255);
	if (selected) {
		rrect(MX - 5, y - 5, w + 10, ROW_H + 10, RAD + 5, it->primary ? ACCENT_HI : ACCENT, 255);
		rrect(MX, y, w, ROW_H, RAD, base, 255);
	}
	uint32_t fg = it->primary ? 0xffffff : it->danger ? DANGER : FG;
	text(MX + 56, y + (ROW_H - FONT_BODY_H) / 2, BODY, fg, it->label);
	chevron(MX + w - 70, y + ROW_H / 2, it->primary ? 0xffffff : DIM);
}

static void footer(const char *s) { text_c(W / 2, H - 110, SMALL, DIM, s); }

/* the screen title area: logo, title, and the status line as a "chip" */
static int head(const char *title, const char *sub)
{
	int y = 120;
	logo(W / 2, y, 1);
	y += LOGO_H + 30;
	text_c(W / 2, y, BIG, FG, title);
	y += FONT_BIG_H + 28;
	if (sub && *sub) {
		int w = text_w(SMALL, sub) + 64;
		rrect(W / 2 - w / 2, y, w, FONT_SMALL_H + 26, (FONT_SMALL_H + 26) / 2, CARD, 255);
		text_c(W / 2, y + 13, SMALL, DIM, sub);
		y += FONT_SMALL_H + 26;
	}
	return y + 60;
}

static void art(int x0, int y0, const unsigned int *px, int w, int h)
{
	for (int j = 0; j < h; j++)
		for (int i = 0; i < w; i++) { uint32_t p = px[j * w + i]; blend(x0 + i, y0 + j, p & 0xffffff, p >> 24); }
}

/* ---- screens */
static void splash(void)
{
	background();
	logo(W / 2, H / 2 - LOGO_H / 2 - 100, 1);
	text_c(W / 2, H / 2 + LOGO_H / 2 - 40, BIG, FG, "MiLux Recovery");
	flip();
}

/* the penguin holds a USB cable; its plug slides into the port, the port lights up, again */
static void usbwait(const char *title, const char *t)
{
	int ax = W / 2 - USBART_W / 2, ay = 150, frame = 0, bw = W - 2 * MX;
	/* in usbart pixels (penguin.py, 480x480): the cable ends at (355, 336), the port is at y 401 */
	const int px = 355, cable_end = 336, travel = 17;
	for (;;) {
		int ph = frame % 40, off = ph < 20 ? ph * travel / 20 : travel, lit = ph >= 20;
		background();
		art(ax, ay, usbart_px, USBART_W, USBART_H);
		int x = ax + px, y = ay + cable_end;
		rrect(x - 3, y, 6, off + 2, 3, 0xaab4c4, 255);                          /* the cable down to the plug */
		rrect(x - 22, y + off, 44, 34, 6, 0xc8d0dc, 255);                       /* plug */
		rrect(x - 12, y + off + 34, 24, 14, 2, 0x96a0b0, 255);                  /* connector */
		if (lit) circle(x, ay + 410, 70, ACCENT, 50);                           /* the port glows when it is in */
		rrect(x - 40, ay + 401, 80, 17, 6, lit ? ACCENT_HI : ACCENT, 255);       /* port */
		int yy = ay + USBART_H + 40;
		text_c(W / 2, yy, BIG, FG, title);
		para(MX + 40, yy + FONT_BIG_H + 36, bw - 80, BODY, DIM, t);
		rrect(MX, H - 230, bw, 130, 30, ACCENT, 255);
		text_c(W / 2, H - 230 + (130 - FONT_BODY_H) / 2, BODY, 0xffffff, "OK");
		flip();
		int e = next_event(50);
		if (e == EV_OK || (e == EV_TAP && ty >= H - 260)) return;
		frame++;
	}
}

static int menu(const char *title, const char *sub, int n, char **labels)
{
	struct item it[9];
	for (int i = 0; i < n; i++) {
		const char *s = labels[i];
		it[i].primary = *s == '*'; it[i].danger = *s == '!';
		it[i].label = (*s == '*' || *s == '!') ? s + 1 : s;
	}
	int sel = -1, pressed = -1;
	for (;;) {
		background();
		int top = head(title, sub);
		for (int i = 0; i < n; i++) row(top + i * (ROW_H + ROW_GAP), &it[i], i == sel, i == pressed);
		footer("Tap an item  ·  or Volume Up/Down and Power");
		flip();
		int e = next_event(-1), hit = -1;
		if (e == EV_TAP || e == EV_PRESS) {
			if (tx >= MX && tx < W - MX && ty >= top) {
				int i = (ty - top) / (ROW_H + ROW_GAP);
				if (i < n && (ty - top) % (ROW_H + ROW_GAP) < ROW_H) hit = i;
			}
		}
		if (e == EV_PRESS) { pressed = hit; continue; }
		if (e == EV_TAP) { pressed = -1; if (hit >= 0) return hit; continue; }
		if (e == EV_UP) sel = sel <= 0 ? n - 1 : sel - 1;
		else if (e == EV_DOWN) sel = sel < 0 || sel >= n - 1 ? 0 : sel + 1;
		else if (e == EV_OK && sel >= 0) return sel;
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

/* a dialog card with a title, text and one or two buttons; returns the button chosen (0 = first) */
static int dialog(const char *title, const char *t, const char *b0, const char *b1, int danger)
{
	int cw = W - 2 * MX, pad = 64, tw = cw - 2 * pad;
	int th = para(0, 0, tw, BODY, 0xffffffffu, t);
	int bh = 130, nb = b1 ? 2 : 1;
	int ch = pad + FONT_BIG_H + 36 + th + 40 + nb * (bh + 22) + pad - 22;
	int cy = (H - ch) / 2 + 60, sel = -1, pressed = -1;
	for (;;) {
		background();
		logo(W / 2, cy - LOGO_H / 2 - 120, 2);
		shadow(MX, cy, cw, ch, 40);
		rrect(MX, cy, cw, ch, 40, CARD, 255);
		int y = cy + pad;
		text(MX + pad, y, BIG, FG, title);
		y = para(MX + pad, y + FONT_BIG_H + 36, tw, BODY, DIM, t) + 40;
		int by[2];
		for (int i = 0; i < nb; i++) {
			by[i] = y + i * (bh + 22);
			int prim = i == 0;
			uint32_t c = prim ? (danger ? DANGER : ACCENT) : CARD_HI;
			if (pressed == i) c = prim ? (danger ? 0xff8a8a : ACCENT_HI) : LINE;
			if (sel == i) rrect(MX + pad - 5, by[i] - 5, tw + 10, bh + 10, 34, ACCENT_HI, 255);
			rrect(MX + pad, by[i], tw, bh, 30, c, 255);
			const char *l = i == 0 ? b0 : b1;
			text_c(W / 2, by[i] + (bh - FONT_BODY_H) / 2, BODY, prim ? 0xffffff : FG, l);
		}
		flip();
		int e = next_event(-1), hit = -1;
		for (int i = 0; i < nb; i++)
			if (tx >= MX + pad && tx < MX + pad + tw && ty >= by[i] && ty < by[i] + bh) hit = i;
		if (e == EV_PRESS) { pressed = hit; continue; }
		if (e == EV_TAP) { pressed = -1; if (hit >= 0) return hit; continue; }
		if (e == EV_UP || e == EV_DOWN) sel = sel < 0 ? 0 : (sel + 1) % nb;
		else if (e == EV_OK) return sel < 0 ? 0 : sel;
	}
}

/* the last lines of FILE (installer output: "ui_print X" shown as X, progress lines left out) */
static int logview(const char *title, const char *file)
{
	static char data[1 << 20];
	int done = 0, frame = 0;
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
			else if (strncmp(p, "progress ", 9) && strncmp(p, "set_progress ", 13) && strcmp(p, "ui_print") && *p) lines[nl++] = p;
			if (!e) break;
			p = e + 1;
		}
		background();
		int y = 110;
		logo(W / 2, y, 2);
		y += LOGO_H / 2 + 30;
		text_c(W / 2, y, BIG, FG, title);
		y += FONT_BIG_H + 20;
		text_c(W / 2, y, SMALL, done ? DIM : ACCENT_HI, done ? "Finished" : "Working, do not turn the tablet off");
		y += FONT_SMALL_H + 30;
		/* progress: an indeterminate bar while working, full when done */
		int bw = W - 2 * MX;
		rrect(MX, y, bw, 12, 6, CARD, 255);
		if (done) rrect(MX, y, bw, 12, 6, ACCENT, 255);
		else { int seg = bw / 4, off = (frame * 24) % (bw + seg) - seg; rrect(MX + (off < 0 ? 0 : off), y, seg + (off < 0 ? off : 0) > bw - off ? bw - off : seg + (off < 0 ? off : 0), 12, 6, ACCENT, 255); }
		y += 50;
		int ch = H - y - (done ? 300 : 160);
		shadow(MX, y, bw, ch, 34);
		rrect(MX, y, bw, ch, 34, CARD, 255);
		int room = (ch - 60) / (FONT_SMALL_H + 6), ly = y + 34;
		for (int i = nl > room ? nl - room : 0; i < nl; i++) {
			char cut[200];
			snprintf(cut, sizeof cut, "%s", lines[i]);
			while (text_w(SMALL, cut) > bw - 80 && strlen(cut) > 4) cut[strlen(cut) - 1] = 0;
			text(MX + 40, ly, SMALL, i == nl - 1 ? FG : DIM, cut);
			ly += FONT_SMALL_H + 6;
		}
		if (done) {
			rrect(MX, H - 230, bw, 130, 30, ACCENT, 255);
			text_c(W / 2, H - 230 + (130 - FONT_BODY_H) / 2, BODY, 0xffffff, "OK");
		}
		flip();
		if (done) {
			for (;;) { int e = next_event(-1); if (e == EV_OK || (e == EV_TAP && ty >= H - 260)) return 0; }
		}
		next_event(120);
		frame++;
	}
}

static void pin(const char *title)
{
	char d[17] = "";
	static const char *keys[12] = { "1", "2", "3", "4", "5", "6", "7", "8", "9", "<", "0", "OK" };
	int r = 118, gx = 330, gy = 260, cx0 = W / 2 - gx, sel = -1, pressed = -1;
	int top = H - 4 * gy - 40;
	for (;;) {
		background();
		int y = 120;
		logo(W / 2, y, 2);
		y += LOGO_H / 2 + 30;
		text_c(W / 2, y, BIG, FG, title);
		y += FONT_BIG_H + 20;
		text_c(W / 2, y, SMALL, DIM, "Your MiLux PIN");
		y += FONT_SMALL_H + 60;
		int nd = (int)strlen(d), slots = nd > 6 ? nd : 6, sp = 70;
		for (int i = 0; i < slots; i++) {
			int x = W / 2 - (slots - 1) * sp / 2 + i * sp;
			if (i < nd) circle(x, y + 20, 18, FG, 255); else circle(x, y + 20, 18, LINE, 255);
		}
		for (int i = 0; i < 12; i++) {
			int x = cx0 + (i % 3) * gx, yy = top + (i / 3) * gy + r;
			uint32_t c = i == 11 ? ACCENT : CARD;
			if (pressed == i) c = i == 11 ? ACCENT_HI : CARD_HI;
			if (sel == i) circle(x, yy, r + 6, ACCENT_HI, 255);
			circle(x, yy, r, c, 255);
			text_c(x, yy - FONT_BIG_H / 2, BIG, FG, keys[i]);
		}
		flip();
		int e = next_event(-1), k = -1;
		for (int i = 0; i < 12; i++) {
			int x = cx0 + (i % 3) * gx, yy = top + (i / 3) * gy + r;
			if ((tx - x) * (tx - x) + (ty - yy) * (ty - yy) <= r * r) k = i;
		}
		if (e == EV_PRESS) { pressed = k; continue; }
		if (e == EV_TAP) pressed = -1;
		else if (e == EV_UP) { sel = sel <= 0 ? 11 : sel - 1; continue; }
		else if (e == EV_DOWN) { sel = (sel + 1) % 12; continue; }
		else if (e == EV_OK) k = sel;
		else continue;
		if (k < 0) continue;
		if (k == 9) { if (*d) d[strlen(d) - 1] = 0; }
		else if (k == 11) { puts(d); return; }
		else if (strlen(d) < 16) strcat(d, keys[k]);
	}
}

static long read_long(const char *path)
{
	FILE *f = fopen(path, "r");
	long v = -1;
	if (f) { if (fscanf(f, "%ld", &v) != 1) v = -1; fclose(f); }
	return v;
}

/* bq24192 REG00: VINDPM (3880..5080 mV, 80 mV steps) << 3 | input current index (500 mA = 2) */
static int charger(void)
{
	FILE *f = fopen("/sys/class/power_supply/bq24190-charger/input_current_limit", "w");
	if (f) { fputs("500000\n", f); fclose(f); }
	long vb = read_long("/sys/class/power_supply/bq27520g4-0/voltage_now");
	int vd = vb > 0 ? (int)(vb / 1000) + 200 : 4280;
	if (vd < 4280) vd = 4280;
	if (vd > 5080) vd = 5080;
	int reg = ((vd - 3880) / 80) << 3 | 2;
	int fd = open("/dev/i2c-1", O_RDWR);
	if (fd < 0 || ioctl(fd, I2C_SLAVE_FORCE, 0x6b) < 0) { if (fd >= 0) close(fd); return 1; }
	unsigned char w[2] = { 0x00, (unsigned char)reg };
	int ok = write(fd, w, 2) == 2;
	close(fd);
	return ok ? 0 : 1;
}

int main(int argc, char **argv)
{
	if (argc < 2) return 2;
	if (!strcmp(argv[1], "charger")) return charger();
	if (!strcmp(argv[1], "reboot") || !strcmp(argv[1], "poweroff")) {
		sync();
		if (!strcmp(argv[1], "poweroff")) syscall(SYS_reboot, LINUX_REBOOT_MAGIC1, LINUX_REBOOT_MAGIC2, LINUX_REBOOT_CMD_POWER_OFF, NULL);
		else if (argc > 2 && *argv[2]) syscall(SYS_reboot, LINUX_REBOOT_MAGIC1, LINUX_REBOOT_MAGIC2, LINUX_REBOOT_CMD_RESTART2, argv[2]);
		else syscall(SYS_reboot, LINUX_REBOOT_MAGIC1, LINUX_REBOOT_MAGIC2, LINUX_REBOOT_CMD_RESTART, NULL);
		perror("reboot");
		return 1;
	}
	fb_open();
	if (!strcmp(argv[1], "splash")) { splash(); return 0; }
	input_open();
	if (!strcmp(argv[1], "menu") && argc >= 5) { printf("%d\n", menu(argv[2], argv[3], argc - 4 > 9 ? 9 : argc - 4, argv + 4)); return 0; }
	if (!strcmp(argv[1], "msg") && argc == 4) { unescape(argv[3]); dialog(argv[2], argv[3], "OK", NULL, 0); return 0; }
	if (!strcmp(argv[1], "confirm") && argc == 5) { unescape(argv[3]); return dialog(argv[2], argv[3], argv[4], "Cancel", 1) == 0 ? 0 : 1; }
	if (!strcmp(argv[1], "log") && argc == 4) return logview(argv[2], argv[3]);
	if (!strcmp(argv[1], "usbwait") && argc == 4) { unescape(argv[3]); usbwait(argv[2], argv[3]); return 0; }
	if (!strcmp(argv[1], "pin") && argc == 3) { pin(argv[2]); return 0; }
	return 2;
}
