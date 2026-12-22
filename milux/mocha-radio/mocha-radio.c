// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 psigod
/* mocha-radio: a tiny touch FM radio front end for the Xiaomi Mi Pad 1 (mocha).
 *
 * Plain Wayland client (wl_shm + xdg-shell, no toolkit, no GL) with text drawn by stb_truetype,
 * so the whole thing stays at a few MB of RSS. The radio itself is driven by the root-only
 * `mocha-fm` script through `sudo -n`, one command at a time, in a child process whose stdout
 * is read from the poll loop: the UI never blocks.
 *
 * Closing the window leaves the radio playing; the Power button turns it off.
 * Long-press a station to mark/unmark it as a favourite (favourites survive new scans).
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/inotify.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include "xdg-shell-client-protocol.h"

#define STB_TRUETYPE_IMPLEMENTATION
#define STBTT_STATIC
#include <stb_truetype.h>

/* ---------- colours: the MiLux dark / light scheme (~/.config/milux/scheme from milux-theme, watched) ---------- */
static struct { uint32_t bg, btn, active, text, dim, recbg, accent; } pal;
#define C_BG     pal.bg
#define C_BTN    pal.btn
#define C_PRESS  pal.accent
#define C_ACTIVE pal.active
#define C_TEXT   pal.text
#define C_DIM    pal.dim
#define C_BARBG  pal.btn
#define C_GOOD   pal.accent
#define C_WARN   0xe0a040
#define C_FAV    0xffc94d
#define C_REC    0xff4d5a
#define C_RECBG  pal.recbg

static void theme_dir(char *out, size_t n)
{
	const char *x = getenv("XDG_CONFIG_HOME"), *h = getenv("HOME");
	if (x && *x) snprintf(out, n, "%s/milux", x);
	else snprintf(out, n, "%s/.config/milux", h ? h : "/tmp");
}

static void theme_load(void)
{
	char p[4200], b[16] = "";
	theme_dir(p, 4096);
	strcat(p, "/scheme");
	FILE *f = fopen(p, "re");
	if (f) { if (!fgets(b, sizeof b, f)) b[0] = 0; fclose(f); }
	if (!strncmp(b, "light", 5)) { pal.bg = 0xf2f2f7; pal.btn = 0xffffff; pal.active = 0xc9d6ff; pal.text = 0x17181d; pal.dim = 0x6e7180; pal.recbg = 0xffd4d7; }
	else { pal.bg = 0x15161a; pal.btn = 0x2c2e36; pal.active = 0x2f4a99; pal.text = 0xf2f2f5; pal.dim = 0x8a8c96; pal.recbg = 0x5a2328; }
	pal.accent = 0x4f7cff;
	/* Material 3 roles from the wallpaper (milux-home writes them for the scheme in effect) */
	theme_dir(p, 4096);
	strcat(p, "/palette");
	int light = !strncmp(b, "light", 5), ok = 0;
	if ((f = fopen(p, "re"))) {
		char l[128], k[64];
		unsigned v;
		while (fgets(l, sizeof l, f)) {
			if (!strncmp(l, "scheme=", 7)) ok = !strncmp(l + 7, "light", 5) == light;
			if (!ok || sscanf(l, "%63[a-z_]=%x", k, &v) != 2) continue;
			if (!strcmp(k, "surface")) pal.bg = v;
			else if (!strcmp(k, "surface_container_high")) pal.btn = v;
			else if (!strcmp(k, "primary_container")) pal.active = v;
			else if (!strcmp(k, "on_surface")) pal.text = v;
			else if (!strcmp(k, "on_surface_variant")) pal.dim = v;
			else if (!strcmp(k, "primary")) pal.accent = v;
		}
		fclose(f);
	}
}

/* ---------- radio state ---------- */
enum { OUT_SPEAKER, OUT_HEADPHONES };
static int freq = 983;            /* tenths of MHz */
static int output = OUT_SPEAKER;
static int volume = 255;          /* FM volume 0-255, owned by mocha-fm (/run/mocha-fm/vol) */
static int playing;
static int rssi_raw;              /* last raw RSSI (dBm = raw - 256), 0 = unknown */
static char status[128];

#define MAXST 64
static struct { int f; int fav; } st[MAXST];
static int nst;

static char cfgdir[512];

/* ---------- wayland ---------- */
static struct wl_display *dpy;
static struct wl_compositor *comp;
static struct wl_shm *shm;
static struct xdg_wm_base *wm;
static struct wl_seat *seat;
static struct wl_touch *touch;
static struct wl_pointer *pointer;
static struct wl_surface *surf;
static struct xdg_surface *xsurf;
static struct xdg_toplevel *top;
static struct wl_buffer *buf;
static uint32_t *pix;
static size_t pixsize;
static int W = 768, H = 1024, bufw, bufh;
static int configured, busy, dirty = 1, quit;
static int frame_pending, visible = 1;

/* ---------- fonts ---------- */
static stbtt_fontinfo font, fallback;
static int have_fallback;

/* ---------- time ---------- */
static long long now_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1000LL + ts.tv_nsec / 1000000;
}

/* ================= persistence ================= */
static void save_state(void)
{
	char p[600];
	snprintf(p, sizeof p, "%s/state", cfgdir);
	FILE *f = fopen(p, "w");
	if (!f) return;
	fprintf(f, "freq=%d.%d\noutput=%s\n", freq / 10, freq % 10,
		output == OUT_HEADPHONES ? "headphones" : "speaker");
	fclose(f);
}

static int parse_freq(const char *s)
{
	double v = atof(s);
	if (v < 87.5 || v > 108.05) return 0;
	return (int)lround(v * 10);
}

static int st_cmp(const void *a, const void *b)
{
	const int *x = a, *y = b;     /* {f, fav}: favourites first, then by frequency */
	if (x[1] != y[1]) return y[1] - x[1];
	return x[0] - y[0];
}

static void sort_stations(void) { qsort(st, nst, sizeof st[0], st_cmp); }

static void save_stations(void)
{
	char p[600];
	snprintf(p, sizeof p, "%s/stations", cfgdir);
	FILE *f = fopen(p, "w");
	if (!f) return;
	for (int i = 0; i < nst; i++)
		fprintf(f, "%d.%d%s\n", st[i].f / 10, st[i].f % 10, st[i].fav ? " *" : "");
	fclose(f);
}

static void add_station(int f, int fav)
{
	for (int i = 0; i < nst; i++)
		if (st[i].f == f) { st[i].fav |= fav; return; }
	if (nst < MAXST) { st[nst].f = f; st[nst].fav = fav; nst++; }
}

static void load_config(void)
{
	const char *x = getenv("XDG_CONFIG_HOME"), *home = getenv("HOME");
	if (x && *x) snprintf(cfgdir, sizeof cfgdir, "%s/mocha-radio", x);
	else snprintf(cfgdir, sizeof cfgdir, "%s/.config/mocha-radio", home ? home : "/tmp");
	char p[600], line[128];
	snprintf(p, sizeof p, "%s", cfgdir);
	*strrchr(p, '/') = 0;
	mkdir(p, 0755);
	mkdir(cfgdir, 0755);

	snprintf(p, sizeof p, "%s/state", cfgdir);
	FILE *f = fopen(p, "r");
	if (f) {
		while (fgets(line, sizeof line, f)) {
			if (!strncmp(line, "freq=", 5) && parse_freq(line + 5)) freq = parse_freq(line + 5);
			else if (!strncmp(line, "output=", 7)) output = strncmp(line + 7, "head", 4) ? OUT_SPEAKER : OUT_HEADPHONES;
		}
		fclose(f);
	}
	snprintf(p, sizeof p, "%s/stations", cfgdir);
	f = fopen(p, "r");
	if (f) {
		while (fgets(line, sizeof line, f)) {
			int v = parse_freq(line);
			if (v) add_station(v, strchr(line, '*') != NULL);
		}
		fclose(f);
	}
	if (!nst) {
		static const int def[] = { 911, 935, 943, 950, 983, 1019, 1028, 1064 };
		for (unsigned i = 0; i < sizeof def / sizeof def[0]; i++) add_station(def[i], 0);
	}
	sort_stations();
}

/* Radio is playing when /run/mocha-fm/hold.pid names a live process. */
static int check_playing(void)
{
	char b[32], p[64];
	int fd = open("/run/mocha-fm/hold.pid", O_RDONLY);
	if (fd < 0) return 0;
	ssize_t n = read(fd, b, sizeof b - 1);
	close(fd);
	if (n <= 0) return 0;
	b[n] = 0;
	int pid = atoi(b);
	if (pid <= 0) return 0;
	snprintf(p, sizeof p, "/proc/%d", pid);
	return access(p, F_OK) == 0;
}

/* The FM volume is shared with the hardware volume keys: mocha-fm keeps it in /run/mocha-fm/vol.
 * Returns 1 when the value changed. */
static int read_run_vol(void)
{
	char b[16];
	int fd = open("/run/mocha-fm/vol", O_RDONLY);
	if (fd < 0) return 0;
	ssize_t n = read(fd, b, sizeof b - 1);
	close(fd);
	if (n <= 0 || b[0] < '0' || b[0] > '9') return 0;
	b[n] = 0;
	int v = atoi(b);
	if (v < 0) v = 0;
	if (v > 255) v = 255;
	if (v == volume) return 0;
	volume = v;
	return 1;
}

static int read_run_freq(void)
{
	char b[32];
	int fd = open("/run/mocha-fm/freq", O_RDONLY);
	if (fd < 0) return 0;
	ssize_t n = read(fd, b, sizeof b - 1);
	close(fd);
	if (n <= 0) return 0;
	b[n] = 0;
	return parse_freq(b);
}

/* ================= RDS & recording state (cheap file reads) ================= */
static char rds_ps[32], rds_rt[80];
static int rec_on;
static time_t rec_t0;                /* wall clock start of the recording */

/* keep printable ASCII only (RDS uses its own charset), trim trailing blanks */
static void rds_clean(char *d, size_t n, const char *s)
{
	size_t j = 0;
	for (; *s && *s != '\n' && j < n - 1; s++) d[j++] = (*s >= 0x20 && *s < 0x7f) ? *s : ' ';
	while (j && d[j - 1] == ' ') j--;
	d[j] = 0;
	size_t k = 0;
	while (d[k] == ' ') k++;
	if (k) memmove(d, d + k, j - k + 1);
}

static void rds_parse(const char *txt)
{
	const char *p;
	rds_ps[0] = rds_rt[0] = 0;
	if ((p = strstr(txt, "PS="))) rds_clean(rds_ps, sizeof rds_ps, p + 3);
	if ((p = strstr(txt, "RT="))) rds_clean(rds_rt, sizeof rds_rt, p + 3);
}

/* instant display from mocha-fm's cache, /run/mocha-fm/rds-<kHz> */
static void rds_from_cache(void)
{
	char p[64], b[256];
	snprintf(p, sizeof p, "/run/mocha-fm/rds-%d", freq * 100);
	int fd = open(p, O_RDONLY);
	rds_ps[0] = rds_rt[0] = 0;
	if (fd < 0) return;
	ssize_t n = read(fd, b, sizeof b - 1);
	close(fd);
	if (n > 0) { b[n] = 0; rds_parse(b); }
}

static void check_rec(void)
{
	char b[32], p[64];
	struct stat sb;
	int on = 0, fd = open("/run/mocha-fm/rec.pid", O_RDONLY);
	if (fd >= 0) {
		ssize_t n = read(fd, b, sizeof b - 1);
		if (n > 0) {
			b[n] = 0;
			snprintf(p, sizeof p, "/proc/%d", atoi(b));
			on = atoi(b) > 0 && access(p, F_OK) == 0;
		}
		if (on && fstat(fd, &sb) == 0 && (!rec_on || !rec_t0)) rec_t0 = sb.st_mtime;
		close(fd);
	}
	if (on != rec_on) dirty = 1;
	rec_on = on;
}

/* ================= child processes =================
 * "main" runs the queued mocha-fm commands one at a time; "rds" runs `mocha-fm rds 4` on its own so
 * a 4 s RDS read never delays a tap. Both are read from the poll loop. */
enum { K_ON, K_OFF, K_TUNE, K_NEXT, K_PREV, K_VOLUP, K_VOLDN, K_RSSI, K_SCAN, K_RECSTART, K_RECSTOP, K_RDS };
typedef struct { pid_t pid; int fd, kind, f0; size_t len; char out[4096]; } job;
static job mainjob = { -1, -1, 0, 0, 0, "" }, rdsjob = { -1, -1, 0, 0, 0, "" };
static int q[16], qn;
static long long rds_due;            /* when to read RDS next (0 = not scheduled) */

static void enqueue(int k)
{
	/* tune/rssi read the current value when they start, so one pending copy is enough */
	if (k == K_TUNE || k == K_RSSI)
		for (int i = 0; i < qn; i++) if (q[i] == k) return;
	if (k == K_OFF) {             /* nothing else matters once we switch off (but finish a recording) */
		int j = 0;
		for (int i = 0; i < qn; i++) if (q[i] == K_RECSTOP) q[j++] = q[i];
		qn = j;
	}
	if (qn < 16) q[qn++] = k;
}

static int spawn(job *j, int kind, const char **argv)
{
	int p[2];
	if (pipe2(p, O_CLOEXEC) < 0) return 0;
	pid_t pid = fork();
	if (pid < 0) { close(p[0]); close(p[1]); return 0; }
	if (pid == 0) {
		int nul = open("/dev/null", O_RDWR);
		dup2(nul, 0); dup2(p[1], 1); dup2(nul, 2);
		execvp("sudo", (char **)argv);
		_exit(127);
	}
	close(p[1]);
	fcntl(p[0], F_SETFL, O_NONBLOCK);
	j->pid = pid; j->fd = p[0]; j->kind = kind; j->len = 0; j->f0 = freq;
	return 1;
}

static void start_rds(void)
{
	static const char *argv[] = { "sudo", "-n", "mocha-fm", "rds", "4", NULL };
	if (rdsjob.pid > 0 || !playing || !visible) return;
	/* stay off the chip while it seeks, scans or powers up */
	if (mainjob.pid > 0 && (mainjob.kind == K_SCAN || mainjob.kind == K_NEXT || mainjob.kind == K_PREV ||
				mainjob.kind == K_ON || mainjob.kind == K_OFF)) return;
	rds_due = 0;
	spawn(&rdsjob, K_RDS, argv);
}

static void start_next(void)
{
	if (mainjob.pid > 0 || !qn) return;
	int k = q[0];
	memmove(q, q + 1, --qn * sizeof q[0]);
	char a1[16];
	const char *argv[8] = { "sudo", "-n", "mocha-fm", NULL, NULL, NULL, NULL, NULL };
	snprintf(a1, sizeof a1, "%d.%d", freq / 10, freq % 10);
	switch (k) {
	case K_ON:   argv[3] = "on"; argv[4] = a1; argv[5] = output == OUT_HEADPHONES ? "headphones" : "speaker"; break;
	case K_OFF:  argv[3] = "off"; break;
	case K_TUNE: argv[3] = "tune"; argv[4] = a1; break;
	case K_NEXT: argv[3] = "next"; break;
	case K_PREV: argv[3] = "prev"; break;
	case K_VOLUP: argv[3] = "vol"; argv[4] = "up"; break;
	case K_VOLDN: argv[3] = "vol"; argv[4] = "down"; break;
	case K_RSSI: argv[3] = "rssi"; break;
	case K_SCAN: argv[3] = "scan"; break;
	case K_RECSTART: argv[3] = "rec"; argv[4] = "start"; break;
	case K_RECSTOP:  argv[3] = "rec"; argv[4] = "stop"; break;
	}
	if (!spawn(&mainjob, k, argv)) return;
	switch (k) {
	case K_ON:   snprintf(status, sizeof status, "Starting…"); break;
	case K_NEXT: case K_PREV: snprintf(status, sizeof status, "Seeking…"); break;
	case K_SCAN: snprintf(status, sizeof status, "Scanning… (about 17 s)"); break;
	default: break;
	}
	dirty = 1;
}

static const char *base_name(char *s)
{
	char *nl = strchr(s, '\n'), *sl;
	if (nl) *nl = 0;
	sl = strrchr(s, '/');
	return sl ? sl + 1 : s;
}

static void main_done(job *j, int ok)
{
	char *r, *out = j->out;
	status[0] = 0;
	switch (j->kind) {
	case K_ON:
		playing = ok && check_playing();
		if ((r = strstr(out, "RSSI "))) rssi_raw = atoi(r + 5);
		if (!ok) snprintf(status, sizeof status, "mocha-fm on failed");
		if (playing) rds_due = 1;
		break;
	case K_OFF:
		playing = check_playing();
		rssi_raw = 0;
		rds_ps[0] = rds_rt[0] = 0;
		break;
	case K_TUNE:
		if ((r = strstr(out, "RSSI "))) rssi_raw = atoi(r + 5);
		rds_due = 1;
		break;
	case K_NEXT: case K_PREV: {
		int f = parse_freq(out);
		if (ok && f) {
			freq = f;
			if ((r = strstr(out, "MHz"))) { int d = atoi(r + 3); if (d < 0) rssi_raw = d + 256; }
			save_state();
			rds_from_cache();
		} else snprintf(status, sizeof status, "No station found (band end)");
		rds_due = 1;
		break;
	}
	case K_RSSI:
		if (ok && out[0] >= '0' && out[0] <= '9') rssi_raw = atoi(out);
		break;
	case K_SCAN: {
		int found = 0;
		for (int i = 0; i < nst; ) {          /* keep favourites, replace the rest */
			if (!st[i].fav) { st[i] = st[--nst]; } else i++;
		}
		for (char *l = out; l && *l; ) {
			char *nl = strchr(l, '\n');
			if (nl) *nl = 0;
			int f = parse_freq(l);
			if (f && strstr(l, "MHz")) { add_station(f, 0); found++; }
			l = nl ? nl + 1 : NULL;
		}
		if (!nst) {                          /* nothing at all: fall back to the defaults */
			static const int def[] = { 911, 935, 943, 950, 983, 1019, 1028, 1064 };
			for (unsigned i = 0; i < sizeof def / sizeof def[0]; i++) add_station(def[i], 0);
		}
		sort_stations();
		save_stations();
		if (!ok) snprintf(status, sizeof status, "Scan failed");
		else snprintf(status, sizeof status, "Scan: %d station%s", found, found == 1 ? "" : "s");
		rds_due = 1;
		break;
	}
	case K_VOLUP: case K_VOLDN:      /* prints the new level */
		if (ok && out[0] >= '0' && out[0] <= '9') { volume = atoi(out); if (volume > 255) volume = 255; }
		else read_run_vol();
		break;
	case K_RECSTART:
		rec_on = 0;
		check_rec();
		if (rec_on && !strncmp(out, "recording ", 10)) { rec_t0 = time(NULL); snprintf(status, sizeof status, "Recording to %s", base_name(out + 10)); }
		else if (!rec_on && ok) snprintf(status, sizeof status, "Recording did not start");
		break;
	case K_RECSTOP:
		check_rec();
		if (ok && !strncmp(out, "saved ", 6)) snprintf(status, sizeof status, "Saved %s", base_name(out + 6));
		break;
	}
	if (!ok && !status[0]) snprintf(status, sizeof status, "mocha-fm failed (sudo?)");
}

static void job_read(job *j)
{
	for (;;) {
		ssize_t n = read(j->fd, j->out + j->len, sizeof j->out - 1 - j->len);
		if (n > 0) { j->len += n; if (j->len >= sizeof j->out - 1) j->len = sizeof j->out - 2; continue; }
		if (n < 0 && errno == EAGAIN) return;
		break;
	}
	int ws = 0;
	close(j->fd); j->fd = -1;
	waitpid(j->pid, &ws, 0); j->pid = -1;
	j->out[j->len] = 0;
	int ok = WIFEXITED(ws) && WEXITSTATUS(ws) == 0;
	if (j == &rdsjob) {
		/* a result for a station we already left is stale: the next read is due right away */
		if (ok && j->f0 == freq && strstr(j->out, "PS=")) rds_parse(j->out);
		rds_due = now_ms() + (j->f0 == freq ? 15000 : 0);
		if (!rds_due) rds_due = 1;
	} else {
		main_done(j, ok);
		start_next();
	}
	dirty = 1;
}

static int cmd_pending(int k)
{
	if (mainjob.pid > 0 && mainjob.kind == k) return 1;
	for (int i = 0; i < qn; i++) if (q[i] == k) return 1;
	return 0;
}

/* ================= drawing ================= */
static int cx0, cy0, cx1, cy1;   /* clip */

static void clip_set(int x0, int y0, int x1, int y1)
{
	cx0 = x0 < 0 ? 0 : x0; cy0 = y0 < 0 ? 0 : y0;
	cx1 = x1 > bufw ? bufw : x1; cy1 = y1 > bufh ? bufh : y1;
}
static void clip_reset(void) { clip_set(0, 0, bufw, bufh); }

static inline void blend(int x, int y, uint32_t c, int a)
{
	if (x < cx0 || y < cy0 || x >= cx1 || y >= cy1 || a <= 0) return;
	uint32_t *p = &pix[y * bufw + x];
	if (a >= 255) { *p = c; return; }
	uint32_t d = *p;
	uint32_t rb = ((c & 0xff00ff) * a + (d & 0xff00ff) * (255 - a)) >> 8 & 0xff00ff;
	uint32_t g = ((c & 0xff00) * a + (d & 0xff00) * (255 - a)) >> 8 & 0xff00;
	*p = rb | g;
}

static void fill_rect(int x, int y, int w, int h, uint32_t c)
{
	int x0 = x < cx0 ? cx0 : x, x1 = x + w > cx1 ? cx1 : x + w;
	int y0 = y < cy0 ? cy0 : y, y1 = y + h > cy1 ? cy1 : y + h;
	for (int j = y0; j < y1; j++)
		for (int i = x0; i < x1; i++) pix[j * bufw + i] = c;
}

static void round_rect(int x, int y, int w, int h, int r, uint32_t c)
{
	if (r * 2 > h) r = h / 2;
	if (r * 2 > w) r = w / 2;
	fill_rect(x, y + r, w, h - 2 * r, c);
	fill_rect(x + r, y, w - 2 * r, r, c);
	fill_rect(x + r, y + h - r, w - 2 * r, r, c);
	for (int j = 0; j < r; j++)
		for (int i = 0; i < r; i++) {
			float dx = r - i - 0.5f, dy = r - j - 0.5f;
			float cov = r - sqrtf(dx * dx + dy * dy) + 0.5f;
			if (cov <= 0) continue;
			int a = cov >= 1 ? 255 : (int)(cov * 255);
			blend(x + i, y + j, c, a);
			blend(x + w - 1 - i, y + j, c, a);
			blend(x + i, y + h - 1 - j, c, a);
			blend(x + w - 1 - i, y + h - 1 - j, c, a);
		}
}

/* filled anti-aliased triangle (vertices in any order) */
static void triangle(float ax, float ay, float bx, float by, float qx, float qy, uint32_t c)
{
	if ((bx - ax) * (qy - ay) - (by - ay) * (qx - ax) < 0) { float t = bx; bx = qx; qx = t; t = by; by = qy; qy = t; }
	float vx[3] = { ax, bx, qx }, vy[3] = { ay, by, qy }, nx[3], ny[3], off[3];
	for (int k = 0; k < 3; k++) {
		int m = (k + 1) % 3;
		float ex = vx[m] - vx[k], ey = vy[m] - vy[k], l = sqrtf(ex * ex + ey * ey);
		nx[k] = -ey / l; ny[k] = ex / l;   /* inward normal for this winding */
		off[k] = nx[k] * vx[k] + ny[k] * vy[k];
	}
	int x0 = (int)fminf(ax, fminf(bx, qx)) - 1, x1 = (int)fmaxf(ax, fmaxf(bx, qx)) + 2;
	int y0 = (int)fminf(ay, fminf(by, qy)) - 1, y1 = (int)fmaxf(ay, fmaxf(by, qy)) + 2;
	for (int y = y0; y < y1; y++)
		for (int x = x0; x < x1; x++) {
			float px = x + 0.5f, py = y + 0.5f, d = 1e9f;
			for (int k = 0; k < 3; k++) d = fminf(d, nx[k] * px + ny[k] * py - off[k]);
			float cov = d + 0.5f;
			if (cov > 0) blend(x, y, c, cov >= 1 ? 255 : (int)(cov * 255));
		}
}

/* power symbol: open ring + stem */
static void power_icon(int cx, int cy, int R, uint32_t c)
{
	float t = R * 0.22f;
	for (int y = cy - R - 2; y <= cy + R + 2; y++)
		for (int x = cx - R - 2; x <= cx + R + 2; x++) {
			float dx = x + 0.5f - cx, dy = y + 0.5f - cy, dist = sqrtf(dx * dx + dy * dy);
			float cov = t / 2 - fabsf(dist - (R - t / 2)) + 0.5f;
			if (dy < 0) cov = fminf(cov, fabsf(dx) - R * 0.45f + 0.5f);   /* gap at the top */
			/* stem */
			float sx = t / 2 - fabsf(dx) + 0.5f, sy = fminf(dy + R * 1.05f, -dy + R * 0.05f) + 0.5f;
			float sc = fminf(sx, sy);
			cov = fmaxf(cov, sc);
			if (cov > 0) blend(x, y, c, cov >= 1 ? 255 : (int)(cov * 255));
		}
}

static uint32_t utf8(const char **s)
{
	const unsigned char *p = (const unsigned char *)*s;
	uint32_t c = *p++;
	if (c >= 0xf0) { c = (c & 7) << 18 | (p[0] & 63) << 12 | (p[1] & 63) << 6 | (p[2] & 63); p += 3; }
	else if (c >= 0xe0) { c = (c & 15) << 12 | (p[0] & 63) << 6 | (p[1] & 63); p += 2; }
	else if (c >= 0xc0) { c = (c & 31) << 6 | (p[0] & 63); p += 1; }
	*s = (const char *)p;
	return c;
}

static stbtt_fontinfo *pick(uint32_t cp, int *glyph)
{
	int g = stbtt_FindGlyphIndex(&font, cp);
	if (!g && have_fallback && (g = stbtt_FindGlyphIndex(&fallback, cp))) { *glyph = g; return &fallback; }
	*glyph = g;
	return &font;
}

static int text_width(const char *s, int px)
{
	float w = 0;
	int prev = 0;
	stbtt_fontinfo *pf = NULL;
	while (*s) {
		int g;
		stbtt_fontinfo *f = pick(utf8(&s), &g);
		float sc = stbtt_ScaleForPixelHeight(f, px);
		int adv, lsb;
		if (prev && f == pf) w += sc * stbtt_GetGlyphKernAdvance(f, prev, g);
		stbtt_GetGlyphHMetrics(f, g, &adv, &lsb);
		w += sc * adv;
		prev = g; pf = f;
	}
	return (int)(w + 0.5f);
}

static unsigned char gbm[320 * 320];

/* draws text with its baseline-centred box vertically centred on cy; returns width */
static int draw_text(const char *s, int x, int cy, int px, uint32_t c)
{
	float pen = x;
	static int caph;
	if (!caph) { int x0, y0, x1; stbtt_GetCodepointBox(&font, 'H', &x0, &y0, &x1, &caph); if (caph <= 0) caph = 1; }
	int base = cy + (int)(caph * stbtt_ScaleForPixelHeight(&font, px) / 2 + 0.5f);
	int prev = 0;
	stbtt_fontinfo *pf = NULL;
	while (*s) {
		int g;
		stbtt_fontinfo *f = pick(utf8(&s), &g);
		float sc = stbtt_ScaleForPixelHeight(f, px);
		if (prev && f == pf) pen += sc * stbtt_GetGlyphKernAdvance(f, prev, g);
		int adv, lsb, x0, y0, x1, y1;
		stbtt_GetGlyphHMetrics(f, g, &adv, &lsb);
		float sx = pen - floorf(pen);
		stbtt_GetGlyphBitmapBoxSubpixel(f, g, sc, sc, sx, 0, &x0, &y0, &x1, &y1);
		int gw = x1 - x0, gh = y1 - y0;
		if (gw > 0 && gh > 0 && gw <= 320 && gh <= 320) {
			stbtt_MakeGlyphBitmapSubpixel(f, gbm, gw, gh, gw, sc, sc, sx, 0, g);
			int ox = (int)floorf(pen) + x0, oy = base + y0;
			for (int j = 0; j < gh; j++)
				for (int i = 0; i < gw; i++)
					if (gbm[j * gw + i]) blend(ox + i, oy + j, c, gbm[j * gw + i]);
		}
		pen += sc * adv;
		prev = g; pf = f;
	}
	return (int)(pen - x);
}

static void text_centered(const char *s, int cx, int cy, int px, uint32_t c)
{
	draw_text(s, cx - text_width(s, px) / 2, cy, px, c);
}

/* ================= layout & buttons ================= */
enum { B_POWER, B_SEEKDN, B_DOWN, B_UP, B_SEEKUP, B_OUT, B_SCAN, B_VOLDN, B_VOLUP, B_REC, B_STATION };
typedef struct { int x, y, w, h; } rect;
static struct { rect r; int id; } btn[16];
static rect volbox;                  /* volume readout between Vol - and Vol + */
static int nbtn;
static rect hdr, list;               /* header (frequency, signal, status) and station list area */
static int list_cols, row_h, list_scroll, list_content, font_base;
static int pressed_id = -1, pressed_station = -1;

static void add_btn(int id, int x, int y, int w, int h) { btn[nbtn].r = (rect){ x, y, w, h }; btn[nbtn].id = id; nbtn++; }

static void layout(void)
{
	int land = W > H, pad = W < 600 ? 10 : 16, gap = pad;
	int u = land ? H : W;                  /* 768 on the Mi Pad in both orientations */
	font_base = u / 24 > 20 ? u / 24 : 20; /* 32 px at 768 */
	rect ctl;
	nbtn = 0;
	if (land) {
		ctl = (rect){ pad, pad, W * 56 / 100 - pad * 3 / 2, H - 2 * pad };
		list = (rect){ W * 56 / 100 + pad / 2, pad, W - W * 56 / 100 - pad * 3 / 2, H - 2 * pad };
	} else {
		ctl = (rect){ pad, pad, W - 2 * pad, 0 };
	}
	int bh = land ? (H - 2 * pad) * 15 / 100 : H * 10 / 100;
	if (bh < 56) bh = 56;
	if (bh > 130) bh = 130;
	int hh = land ? ctl.h - 3 * (bh + gap) : H * 26 / 100;
	hdr = (rect){ ctl.x, ctl.y, ctl.w, hh };
	int y = ctl.y + hh + gap;
	int w4 = (ctl.w - 3 * gap) / 4;
	add_btn(B_SEEKDN, ctl.x, y, w4, bh);
	add_btn(B_DOWN, ctl.x + (w4 + gap), y, w4, bh);
	add_btn(B_UP, ctl.x + 2 * (w4 + gap), y, w4, bh);
	add_btn(B_SEEKUP, ctl.x + ctl.w - w4, y, w4, bh);
	y += bh + gap;
	int w3 = (ctl.w - 2 * gap) / 3;
	add_btn(B_POWER, ctl.x, y, w3, bh);
	add_btn(B_OUT, ctl.x + w3 + gap, y, w3, bh);
	add_btn(B_SCAN, ctl.x + ctl.w - w3, y, w3, bh);
	y += bh + gap;
	add_btn(B_VOLDN, ctl.x, y, w4, bh);
	volbox = (rect){ ctl.x + (w4 + gap), y, w4, bh };
	add_btn(B_VOLUP, ctl.x + 2 * (w4 + gap), y, w4, bh);
	add_btn(B_REC, ctl.x + ctl.w - w4, y, w4, bh);
	y += bh + gap;
	if (!land) list = (rect){ pad, y + gap / 2, W - 2 * pad, H - y - gap / 2 - pad };
	list_cols = land ? 2 : 3;
	row_h = bh * 85 / 100;
	int rows = (nst + list_cols - 1) / list_cols;
	list_content = rows * (row_h + gap) - gap;
	int maxs = list_content - list.h;
	if (list_scroll > maxs) list_scroll = maxs;
	if (list_scroll < 0) list_scroll = 0;
}

static rect station_rect(int i)
{
	int gap = W < 600 ? 10 : 16;
	int cw = (list.w - (list_cols - 1) * gap) / list_cols;
	int c = i % list_cols, r = i / list_cols;
	return (rect){ list.x + c * (cw + gap), list.y + r * (row_h + gap) - list_scroll, cw, row_h };
}

static void seek_icon(rect r, int dir, uint32_t c)
{
	float s = r.h * 0.22f, cx = r.x + r.w / 2.0f, cy = r.y + r.h / 2.0f;
	for (int k = 0; k < 2; k++) {
		float tip = cx + dir * (k ? s * 1.1f : 0), back = tip - dir * s * 1.1f;
		triangle(tip, cy, back, cy - s, back, cy + s, c);
	}
	float bx = dir > 0 ? cx + s * 1.1f : cx - s * 1.1f - s * 0.25f;
	clip_reset();
	fill_rect((int)bx, (int)(cy - s), (int)(s * 0.25f + 0.5f), (int)(2 * s), c);
}

static void draw(void)
{
	char b[64];
	layout();
	clip_reset();
	fill_rect(0, 0, bufw, bufh, C_BG);
	int fb = font_base;

	/* header: REC clock, frequency, RDS station name, signal bar, status / radio text */
	if (rec_on) {
		long el = (long)(time(NULL) - rec_t0);
		if (el < 0) el = 0;
		if (el >= 3600) snprintf(b, sizeof b, "● REC %ld:%02ld:%02ld", el / 3600, el / 60 % 60, el % 60);
		else snprintf(b, sizeof b, "● REC %02ld:%02ld", el / 60, el % 60);
		draw_text(b, hdr.x + fb / 4, hdr.y + fb / 2, fb * 8 / 10, C_REC);
	}
	uint32_t fc = playing ? C_TEXT : C_DIM;
	int big = hdr.h * 44 / 100;
	if (big > hdr.w / 4) big = hdr.w / 4;
	snprintf(b, sizeof b, "%d.%d", freq / 10, freq % 10);
	int nw = text_width(b, big), mw = text_width(" MHz", big / 3);
	int fx = hdr.x + (hdr.w - nw - mw) / 2, fy = hdr.y + hdr.h * 33 / 100;
	draw_text(b, fx, fy, big, fc);
	draw_text(" MHz", fx + nw, fy + big / 4, big / 3, C_DIM);
	if (playing && rds_ps[0]) {
		int pp = fb;
		while (pp > 12 && text_width(rds_ps, pp) > hdr.w) pp--;
		text_centered(rds_ps, hdr.x + hdr.w / 2, hdr.y + hdr.h * 59 / 100, pp, C_TEXT);
	}

	int bw = hdr.w * 60 / 100, bx = hdr.x + (hdr.w - bw) / 2, by = hdr.y + hdr.h * 71 / 100, bhh = fb / 3;
	round_rect(bx, by, bw, bhh, bhh / 2, C_BARBG);
	if (playing && rssi_raw > 0) {
		float lvl = (rssi_raw - 136) / 26.0f;   /* ~138-141 noise, 150-160 a station */
		if (lvl < 0.04f) lvl = 0.04f;
		if (lvl > 1) lvl = 1;
		round_rect(bx, by, (int)(bw * lvl), bhh, bhh / 2, rssi_raw >= 146 ? C_GOOD : C_WARN);
		snprintf(b, sizeof b, "%d dBm", rssi_raw - 256);
		draw_text(b, bx + bw + fb / 3, by + bhh / 2, fb * 6 / 10, C_DIM);
	}
	const char *line = status;
	char tmp[160];
	uint32_t lc = C_DIM;
	if (!line[0]) {
		if (!playing) line = "Off";
		else if (rds_rt[0]) { line = rds_rt; lc = C_TEXT; }
		else if (rssi_raw && rssi_raw < 146) line = "Weak signal: plug in headphones (the cable is the antenna)";
		else {
			snprintf(tmp, sizeof tmp, "Playing on the %s", output == OUT_HEADPHONES ? "headphones" : "speaker");
			line = tmp;
		}
	}
	int sp = fb * 8 / 10, ly = hdr.y + hdr.h * 89 / 100;
	while (sp > fb * 6 / 10 && text_width(line, sp) > hdr.w) sp--;
	if (text_width(line, sp) <= hdr.w) text_centered(line, hdr.x + hdr.w / 2, ly, sp, lc);
	else {                       /* long radio text: two lines, split at the space nearest the middle */
		char l1[160];
		snprintf(l1, sizeof l1, "%s", line);
		int len = strlen(l1), cut = -1;
		for (int d = 0; d < len / 2 && cut < 0; d++) {
			if (l1[len / 2 + d] == ' ') cut = len / 2 + d;
			else if (l1[len / 2 - d] == ' ') cut = len / 2 - d;
		}
		if (cut < 0) cut = len / 2;
		l1[cut] = 0;
		const char *l2 = l1 + cut + 1;
		if (cut == len / 2 && line[cut] != ' ') { memmove(l1 + cut + 1, line + cut, len - cut + 1); l2 = l1 + cut + 1; }
		int w = text_width(l1, sp) > text_width(l2, sp) ? text_width(l1, sp) : text_width(l2, sp);
		while (sp > 12 && w > hdr.w) { sp--; w = text_width(l1, sp) > text_width(l2, sp) ? text_width(l1, sp) : text_width(l2, sp); }
		text_centered(l1, hdr.x + hdr.w / 2, ly - sp * 6 / 10, sp, lc);
		text_centered(l2, hdr.x + hdr.w / 2, ly + sp * 6 / 10, sp, lc);
	}

	/* buttons */
	for (int i = 0; i < nbtn; i++) {
		rect r = btn[i].r;
		int id = btn[i].id, cx = r.x + r.w / 2, cy = r.y + r.h / 2;
		uint32_t bg = C_BTN;
		if (id == B_POWER && playing) bg = C_ACTIVE;
		if (id == B_SCAN && cmd_pending(K_SCAN)) bg = C_ACTIVE;
		if (id == B_REC && rec_on) bg = C_RECBG;
		if (id == pressed_id) bg = C_PRESS;
		round_rect(r.x, r.y, r.w, r.h, fb / 2, bg);
		clip_set(r.x, r.y, r.x + r.w, r.y + r.h);
		switch (id) {
		case B_SEEKDN: seek_icon(r, -1, C_TEXT); break;
		case B_SEEKUP: seek_icon(r, 1, C_TEXT); break;
		case B_DOWN: text_centered("− 0.1", cx, cy, fb * 11 / 10, C_TEXT); break;
		case B_UP: text_centered("+ 0.1", cx, cy, fb * 11 / 10, C_TEXT); break;
		case B_POWER: {
			int R = r.h * 22 / 100, tw = text_width(playing ? "On" : "Off", fb);
			int x0 = cx - (2 * R + fb / 2 + tw) / 2;
			power_icon(x0 + R, cy, R, C_TEXT);
			draw_text(playing ? "On" : "Off", x0 + 2 * R + fb / 2, cy, fb, C_TEXT);
			break;
		}
		case B_OUT: {
			const char *s = output == OUT_HEADPHONES ? "Headphones" : "Speaker";
			int p = fb;
			while (p > 12 && text_width(s, p) > r.w - fb) p--;
			text_centered(s, cx, cy, p, C_TEXT);
			break;
		}
		case B_SCAN: text_centered(cmd_pending(K_SCAN) ? "Scanning…" : "Scan", cx, cy, fb, C_TEXT); break;
		case B_VOLDN: text_centered("Vol −", cx, cy, fb, C_TEXT); break;
		case B_VOLUP: text_centered("Vol +", cx, cy, fb, C_TEXT); break;
		case B_REC: {
			const char *s = rec_on ? "Stop" : "Record";
			int p = fb, d, tw;
			for (;; p--) { d = p * 6 / 10; tw = text_width(s, p); if (p <= 14 || d + p / 4 + tw <= r.w - fb / 2) break; }
			int x0 = cx - (d + p / 4 + tw) / 2;
			if (rec_on) fill_rect(x0, cy - d / 2, d, d, C_TEXT);
			else round_rect(x0, cy - d / 2, d, d, d / 2, playing ? C_REC : C_DIM);
			draw_text(s, x0 + d + p / 4, cy, p, playing || rec_on ? C_TEXT : C_DIM);
			break;
		}
		}
		clip_reset();
		if (id == B_VOLDN) {     /* volume readout between the two volume buttons */
			int gx = volbox.x, gw = volbox.w;
			snprintf(b, sizeof b, "%d%%", (volume * 100 + 127) / 255);
			text_centered(b, gx + gw / 2, cy - fb / 3, fb, C_TEXT);
			int vw = gw * 70 / 100, vx = gx + (gw - vw) / 2, vy = cy + fb / 2;
			round_rect(vx, vy, vw, fb / 4, fb / 8, C_BARBG);
			if (volume) round_rect(vx, vy, vw * volume / 255 < fb / 4 ? fb / 4 : vw * volume / 255, fb / 4, fb / 8, C_GOOD);
		}
	}

	/* station list */
	clip_set(list.x, list.y, list.x + list.w, list.y + list.h);
	for (int i = 0; i < nst; i++) {
		rect r = station_rect(i);
		if (r.y + r.h < list.y || r.y > list.y + list.h) continue;
		uint32_t bg = C_BTN, tc = C_TEXT;
		if (st[i].f == freq) { bg = C_ACTIVE; }
		if (i == pressed_station) bg = C_PRESS;
		round_rect(r.x, r.y, r.w, r.h, fb / 2, bg);
		snprintf(b, sizeof b, "%d.%d", st[i].f / 10, st[i].f % 10);
		text_centered(b, r.x + r.w / 2, r.y + r.h / 2, fb * 12 / 10, tc);
		if (st[i].fav) draw_text("★", r.x + fb / 3, r.y + fb * 6 / 10, fb * 7 / 10, C_FAV);
	}
	if (list_content > list.h) {                   /* scroll indicator */
		int th = list.h * list.h / list_content, ty = list.y + (list.h - th) * list_scroll / (list_content - list.h);
		clip_reset();
		round_rect(list.x + list.w + 2, ty, 4, th, 2, C_DIM);
	}
	clip_reset();

	wl_surface_attach(surf, buf, 0, 0);
	wl_surface_damage_buffer(surf, 0, 0, bufw, bufh);
	wl_surface_commit(surf);
	busy = 1;
	dirty = 0;
}

/* ================= actions ================= */
static void set_freq(int f)
{
	if (f < 875) f = 1080;
	if (f > 1080) f = 875;
	freq = f;
	rds_from_cache();
	if (playing) enqueue(K_TUNE);
	save_state();
	dirty = 1;
}

static void action(int id, int arg)
{
	status[0] = 0;
	switch (id) {
	case B_POWER:
		if (playing || cmd_pending(K_ON)) {
			if (rec_on && !cmd_pending(K_RECSTOP)) enqueue(K_RECSTOP);
			enqueue(K_OFF); playing = 0;
		}
		else { enqueue(K_ON); }
		break;
	case B_DOWN: set_freq(freq - 1); break;
	case B_UP: set_freq(freq + 1); break;
	case B_SEEKDN: case B_SEEKUP:
		if (!playing && !cmd_pending(K_ON)) { enqueue(K_ON); }
		enqueue(id == B_SEEKUP ? K_NEXT : K_PREV);
		break;
	case B_SCAN:
		if (cmd_pending(K_SCAN)) break;
		if (!playing && !cmd_pending(K_ON)) { enqueue(K_ON); }
		enqueue(K_SCAN);
		break;
	case B_OUT:
		output = !output;
		if (playing) { enqueue(K_ON); }
		save_state();
		break;
	case B_VOLDN: case B_VOLUP:
		enqueue(id == B_VOLUP ? K_VOLUP : K_VOLDN);   /* steps of 16, shared with the volume keys */
		break;
	case B_REC:
		if (rec_on || cmd_pending(K_RECSTART)) { if (!cmd_pending(K_RECSTOP)) enqueue(K_RECSTOP); }
		else if (!playing) snprintf(status, sizeof status, "Turn the radio on to record");
		else enqueue(K_RECSTART);
		break;
	case B_STATION:
		if (arg >= 0 && arg < nst) {
			set_freq(st[arg].f);
			if (!playing && !cmd_pending(K_ON)) { enqueue(K_ON); }
		}
		break;
	}
	dirty = 1;
	start_next();
}

/* ================= input ================= */
static int down, dragging, down_x, down_y, down_scroll;
static long long longpress_at, repeat_at, status_at;
static int repeated;

static int hit(int x, int y, int *station)
{
	*station = -1;
	for (int i = 0; i < nbtn; i++) {
		rect r = btn[i].r;
		if (x >= r.x && y >= r.y && x < r.x + r.w && y < r.y + r.h) return btn[i].id;
	}
	if (x >= list.x && y >= list.y && x < list.x + list.w && y < list.y + list.h)
		for (int i = 0; i < nst; i++) {
			rect r = station_rect(i);
			if (x >= r.x && y >= r.y && x < r.x + r.w && y < r.y + r.h) { *station = i; return B_STATION; }
		}
	return -1;
}

static void press(int x, int y)
{
	int s;
	down = 1; dragging = 0; down_x = x; down_y = y; down_scroll = list_scroll;
	pressed_id = hit(x, y, &s);
	pressed_station = s;
	if (pressed_id == B_STATION) pressed_id = -1;
	longpress_at = s >= 0 ? now_ms() + 600 : 0;
	repeated = 0;
	repeat_at = (pressed_id == B_UP || pressed_id == B_DOWN || pressed_id == B_VOLUP || pressed_id == B_VOLDN) ? now_ms() + 450 : 0;
	dirty = 1;
}

static void motion(int x, int y)
{
	if (!down) return;
	int inlist = down_x >= list.x && down_x < list.x + list.w && down_y >= list.y && down_y < list.y + list.h;
	if (!dragging && inlist && abs(y - down_y) > 12) {
		dragging = 1; pressed_station = -1; longpress_at = 0; dirty = 1;
	}
	if (dragging) {
		list_scroll = down_scroll - (y - down_y);
		dirty = 1;
	} else if (pressed_id >= 0) {        /* slid off a button: cancel it */
		int s, id = hit(x, y, &s);
		if (id != pressed_id) { pressed_id = -1; repeat_at = 0; dirty = 1; }
	}
}

static void release(int x, int y)
{
	(void)x; (void)y;
	if (!down) return;
	down = 0;
	if (!dragging) {
		if (pressed_station >= 0 && longpress_at) action(B_STATION, pressed_station);
		else if (pressed_id >= 0 && !repeated) action(pressed_id, 0);
	}
	pressed_id = pressed_station = -1;
	longpress_at = repeat_at = 0;
	dirty = 1;
}

static void timers(void)
{
	long long t = now_ms();
	if (longpress_at && t >= longpress_at && pressed_station >= 0) {   /* long press: toggle favourite */
		st[pressed_station].fav ^= 1;
		sort_stations();
		save_stations();
		pressed_station = -1; longpress_at = 0; dirty = 1;
	}
	if (repeat_at > 0 && t >= repeat_at && pressed_id >= 0) {
		int id = pressed_id;
		action(id, 0);
		pressed_id = id;                 /* keep it highlighted while held */
		repeated = 1;
		repeat_at = t + (id == B_UP || id == B_DOWN ? 140 : 300);
	}
}

/* ---------- touch ---------- */
static int touch_id = -1;
static void t_down(void *d, struct wl_touch *t, uint32_t serial, uint32_t time, struct wl_surface *s, int32_t id, wl_fixed_t x, wl_fixed_t y)
{
	(void)d; (void)t; (void)serial; (void)time; (void)s;
	if (touch_id >= 0) return;
	touch_id = id;
	press(wl_fixed_to_int(x), wl_fixed_to_int(y));
}
static void t_up(void *d, struct wl_touch *t, uint32_t serial, uint32_t time, int32_t id)
{
	(void)d; (void)t; (void)serial; (void)time;
	if (id != touch_id) return;
	touch_id = -1;
	release(0, 0);
}
static void t_motion(void *d, struct wl_touch *t, uint32_t time, int32_t id, wl_fixed_t x, wl_fixed_t y)
{
	(void)d; (void)t; (void)time;
	if (id == touch_id) motion(wl_fixed_to_int(x), wl_fixed_to_int(y));
}
static void t_frame(void *d, struct wl_touch *t) { (void)d; (void)t; }
static void t_cancel(void *d, struct wl_touch *t)
{
	(void)d; (void)t;
	touch_id = -1; down = 0; pressed_id = pressed_station = -1; longpress_at = repeat_at = 0; dirty = 1;
}
static void t_shape(void *d, struct wl_touch *t, int32_t id, wl_fixed_t a, wl_fixed_t b) { (void)d; (void)t; (void)id; (void)a; (void)b; }
static void t_orient(void *d, struct wl_touch *t, int32_t id, wl_fixed_t o) { (void)d; (void)t; (void)id; (void)o; }
static const struct wl_touch_listener touch_l = { t_down, t_up, t_motion, t_frame, t_cancel, t_shape, t_orient };

/* ---------- pointer (mouse / touchpad) ---------- */
static int px_, py_;
static void p_enter(void *d, struct wl_pointer *p, uint32_t s, struct wl_surface *sf, wl_fixed_t x, wl_fixed_t y)
{ (void)d; (void)p; (void)s; (void)sf; px_ = wl_fixed_to_int(x); py_ = wl_fixed_to_int(y); }
static void p_leave(void *d, struct wl_pointer *p, uint32_t s, struct wl_surface *sf)
{ (void)d; (void)p; (void)s; (void)sf; if (down) { down = 0; pressed_id = pressed_station = -1; longpress_at = repeat_at = 0; dirty = 1; } }
static void p_motion(void *d, struct wl_pointer *p, uint32_t t, wl_fixed_t x, wl_fixed_t y)
{ (void)d; (void)p; (void)t; px_ = wl_fixed_to_int(x); py_ = wl_fixed_to_int(y); motion(px_, py_); }
static void p_button(void *d, struct wl_pointer *p, uint32_t s, uint32_t t, uint32_t b, uint32_t state)
{
	(void)d; (void)p; (void)s; (void)t;
	if (b != 0x110) return;      /* BTN_LEFT */
	if (state) press(px_, py_); else release(px_, py_);
}
static void p_axis(void *d, struct wl_pointer *p, uint32_t t, uint32_t axis, wl_fixed_t v)
{
	(void)d; (void)p; (void)t;
	if (axis == 0) { list_scroll += wl_fixed_to_int(v) * 3; dirty = 1; }
}
static void p_frame(void *d, struct wl_pointer *p) { (void)d; (void)p; }
static void p_asrc(void *d, struct wl_pointer *p, uint32_t s) { (void)d; (void)p; (void)s; }
static void p_astop(void *d, struct wl_pointer *p, uint32_t t, uint32_t a) { (void)d; (void)p; (void)t; (void)a; }
static void p_adisc(void *d, struct wl_pointer *p, uint32_t a, int32_t v) { (void)d; (void)p; (void)a; (void)v; }
static const struct wl_pointer_listener pointer_l = { .enter = p_enter, .leave = p_leave, .motion = p_motion, .button = p_button, .axis = p_axis, .frame = p_frame, .axis_source = p_asrc, .axis_stop = p_astop, .axis_discrete = p_adisc };

static void seat_caps(void *d, struct wl_seat *s, uint32_t caps)
{
	(void)d;
	if ((caps & WL_SEAT_CAPABILITY_TOUCH) && !touch) { touch = wl_seat_get_touch(s); wl_touch_add_listener(touch, &touch_l, NULL); }
	if (!(caps & WL_SEAT_CAPABILITY_TOUCH) && touch) { if (wl_touch_get_version(touch) >= 3) wl_touch_release(touch); else wl_touch_destroy(touch); touch = NULL; touch_id = -1; down = 0; }
	if ((caps & WL_SEAT_CAPABILITY_POINTER) && !pointer) { pointer = wl_seat_get_pointer(s); wl_pointer_add_listener(pointer, &pointer_l, NULL); }
	if (!(caps & WL_SEAT_CAPABILITY_POINTER) && pointer) { if (wl_pointer_get_version(pointer) >= 3) wl_pointer_release(pointer); else wl_pointer_destroy(pointer); pointer = NULL; down = 0; }
}
static void seat_name(void *d, struct wl_seat *s, const char *n) { (void)d; (void)s; (void)n; }
static const struct wl_seat_listener seat_l = { seat_caps, seat_name };

/* ---------- buffer ---------- */
static void buf_release(void *d, struct wl_buffer *b) { (void)d; if (b == buf) busy = 0; else wl_buffer_destroy(b); }
static const struct wl_buffer_listener buf_l = { buf_release };

static void make_buffer(void)
{
	if (buf && bufw == W && bufh == H) return;
	if (buf) {
		if (busy) wl_buffer_set_user_data(buf, NULL), busy = 0; /* destroyed on release (see buf_release) */
		else wl_buffer_destroy(buf);
		buf = NULL;
		munmap(pix, pixsize);
	}
	bufw = W; bufh = H;
	pixsize = (size_t)bufw * bufh * 4;
	int fd = memfd_create("mocha-radio", MFD_CLOEXEC);
	if (fd < 0 || ftruncate(fd, pixsize) < 0) { perror("memfd"); exit(1); }
	pix = mmap(NULL, pixsize, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, pixsize);
	buf = wl_shm_pool_create_buffer(pool, 0, bufw, bufh, bufw * 4, WL_SHM_FORMAT_XRGB8888);
	wl_buffer_add_listener(buf, &buf_l, NULL);
	wl_shm_pool_destroy(pool);
	close(fd);
	dirty = 1;
}

/* ---------- xdg ---------- */
static void wm_ping(void *d, struct xdg_wm_base *w, uint32_t s) { (void)d; xdg_wm_base_pong(w, s); }
static const struct xdg_wm_base_listener wm_l = { wm_ping };

static int pend_w, pend_h;
static void xs_configure(void *d, struct xdg_surface *x, uint32_t s)
{
	(void)d;
	xdg_surface_ack_configure(x, s);
	if (pend_w > 0 && pend_h > 0) { W = pend_w; H = pend_h; }
	configured = 1;
	make_buffer();
	dirty = 1;
}
static const struct xdg_surface_listener xs_l = { xs_configure };

static int activated;
static void top_configure(void *d, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *st_)
{
	(void)d; (void)t;
	pend_w = w; pend_h = h;
	int act = 0;
	uint32_t *s;
	wl_array_for_each(s, st_) if (*s == XDG_TOPLEVEL_STATE_ACTIVATED) act = 1;
	if (act && !activated && read_run_vol()) dirty = 1;   /* got focus: pick up volume-key changes */
	activated = act;
}
static void top_close(void *d, struct xdg_toplevel *t) { (void)d; (void)t; quit = 1; }
static void top_bounds(void *d, struct xdg_toplevel *t, int32_t w, int32_t h) { (void)d; (void)t; (void)w; (void)h; }
static void top_caps(void *d, struct xdg_toplevel *t, struct wl_array *c) { (void)d; (void)t; (void)c; }
static const struct xdg_toplevel_listener top_l = { top_configure, top_close, top_bounds, top_caps };

/* frame callbacks double as a visibility probe: sway stops sending them for hidden windows */
static void frame_done(void *d, struct wl_callback *cb, uint32_t t) { (void)d; (void)t; wl_callback_destroy(cb); frame_pending = 0; }
static const struct wl_callback_listener frame_l = { frame_done };

static void reg_global(void *d, struct wl_registry *r, uint32_t name, const char *iface, uint32_t ver)
{
	(void)d;
	if (!strcmp(iface, wl_compositor_interface.name)) comp = wl_registry_bind(r, name, &wl_compositor_interface, 4);
	else if (!strcmp(iface, wl_shm_interface.name)) shm = wl_registry_bind(r, name, &wl_shm_interface, 1);
	else if (!strcmp(iface, xdg_wm_base_interface.name)) { wm = wl_registry_bind(r, name, &xdg_wm_base_interface, ver < 4 ? ver : 4); xdg_wm_base_add_listener(wm, &wm_l, NULL); }
	else if (!strcmp(iface, wl_seat_interface.name) && !seat) { seat = wl_registry_bind(r, name, &wl_seat_interface, ver < 5 ? ver : 5); wl_seat_add_listener(seat, &seat_l, NULL); }
}
static void reg_remove(void *d, struct wl_registry *r, uint32_t n) { (void)d; (void)r; (void)n; }
static const struct wl_registry_listener reg_l = { reg_global, reg_remove };

/* ================= fonts ================= */
static int load_font(stbtt_fontinfo *fi, const char *const *paths)
{
	for (; *paths; paths++) {
		int fd = open(*paths, O_RDONLY | O_CLOEXEC);
		if (fd < 0) continue;
		struct stat sb;
		if (fstat(fd, &sb) < 0) { close(fd); continue; }
		void *m = mmap(NULL, sb.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
		close(fd);
		if (m == MAP_FAILED) continue;
		if (stbtt_InitFont(fi, m, stbtt_GetFontOffsetForIndex(m, 0))) return 1;
		munmap(m, sb.st_size);
	}
	return 0;
}

int main(void)
{
	static const char *const main_fonts[] = {
		"/usr/share/fonts/Adwaita/AdwaitaSans-Regular.ttf",
		"/usr/share/fonts/adwaita-sans-fonts/AdwaitaSans-Regular.ttf",
		"/usr/share/fonts/dejavu/DejaVuSans.ttf",
		"/usr/share/fonts/TTF/DejaVuSans.ttf",
		"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
		"/usr/share/fonts/droid/DroidSans.ttf",
		NULL };
	static const char *const fb_fonts[] = {
		"/usr/share/fonts/dejavu/DejaVuSans.ttf",
		"/usr/share/fonts/TTF/DejaVuSans.ttf",
		"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
		NULL };
	if (!load_font(&font, main_fonts)) { fprintf(stderr, "mocha-radio: no usable TTF font found\n"); return 1; }
	have_fallback = load_font(&fallback, fb_fonts);

	signal(SIGPIPE, SIG_IGN);
	theme_load();
	char thd[4096];
	theme_dir(thd, sizeof thd);
	mkdir(thd, 0755);
	int thfd = inotify_init1(IN_CLOEXEC | IN_NONBLOCK);
	if (thfd >= 0) inotify_add_watch(thfd, thd, IN_CLOSE_WRITE | IN_MOVED_TO);
	load_config();
	playing = check_playing();
	if (playing) { int f = read_run_freq(); if (f) freq = f; }
	read_run_vol();

	dpy = wl_display_connect(NULL);
	if (!dpy) { fprintf(stderr, "mocha-radio: cannot connect to Wayland\n"); return 1; }
	struct wl_registry *reg = wl_display_get_registry(dpy);
	wl_registry_add_listener(reg, &reg_l, NULL);
	wl_display_roundtrip(dpy);
	if (!comp || !shm || !wm) { fprintf(stderr, "mocha-radio: compositor lacks wl_shm/xdg-shell\n"); return 1; }
	surf = wl_compositor_create_surface(comp);
	xsurf = xdg_wm_base_get_xdg_surface(wm, surf);
	xdg_surface_add_listener(xsurf, &xs_l, NULL);
	top = xdg_surface_get_toplevel(xsurf);
	xdg_toplevel_add_listener(top, &top_l, NULL);
	xdg_toplevel_set_title(top, "FM Radio");
	xdg_toplevel_set_app_id(top, "mocha-radio");
	wl_surface_commit(surf);

	if (playing) { enqueue(K_RSSI); rds_from_cache(); rds_due = 1; }
	check_rec();
	start_next();
	long long next_tick = now_ms() + 2000, sec_tick = 0;
	int fd = wl_display_get_fd(dpy);

	while (!quit) {
		if (configured && dirty && !busy) draw();
		while (wl_display_prepare_read(dpy) != 0) wl_display_dispatch_pending(dpy);
		if (wl_display_flush(dpy) < 0 && errno != EAGAIN) { wl_display_cancel_read(dpy); break; }

		long long t = now_ms(), dl = next_tick;
		if (longpress_at && longpress_at < dl) dl = longpress_at;
		if (repeat_at > 0 && repeat_at < dl) dl = repeat_at;
		if (rds_due && rds_due < dl) dl = rds_due;
		if (rec_on && visible) {          /* the REC clock ticks once a second */
			if (!sec_tick) sec_tick = t + 1000;
			if (sec_tick < dl) dl = sec_tick;
		} else sec_tick = 0;
		int timeout = dl > t ? (int)(dl - t) : 0;

		struct pollfd pf[4] = { { fd, POLLIN, 0 }, { mainjob.fd, POLLIN, 0 }, { rdsjob.fd, POLLIN, 0 }, { thfd, POLLIN, 0 } };
		int n = poll(pf, 4, timeout);    /* fd -1 entries are ignored */
		if (n > 0 && (pf[3].revents & POLLIN)) { char tb[1024]; while (read(thfd, tb, sizeof tb) > 0) {} theme_load(); dirty = 1; }
		if (n > 0 && (pf[0].revents & POLLIN)) {
			if (wl_display_read_events(dpy) < 0) break;
		} else wl_display_cancel_read(dpy);
		if (n > 0 && (pf[0].revents & (POLLERR | POLLHUP))) break;
		if (wl_display_dispatch_pending(dpy) < 0) break;
		if (mainjob.fd >= 0 && n > 0 && (pf[1].revents & (POLLIN | POLLHUP | POLLERR))) job_read(&mainjob);
		if (rdsjob.fd >= 0 && n > 0 && (pf[2].revents & (POLLIN | POLLHUP | POLLERR))) job_read(&rdsjob);

		timers();
		t = now_ms();
		if (sec_tick && t >= sec_tick) { sec_tick = t + 1000; dirty = 1; }
		if (rds_due && t >= rds_due) {
			if (playing && visible) start_rds();
			else rds_due = 0;            /* rescheduled when we play / become visible again */
			if (rds_due && rds_due <= t) rds_due = t + 500;   /* chip busy: retry shortly */
		}
		if (t >= next_tick) {
			next_tick = t + 2000;
			int wasvis = visible;
			visible = !frame_pending;   /* the previous probe never came back: we are not on screen */
			int was = playing;
			int idle = mainjob.pid < 0 && !qn;
			if (idle) playing = check_playing();
			if (playing && idle) {      /* follow changes made elsewhere (another tool, the touchbar) */
				int f = read_run_freq();
				if (f && f != freq) { freq = f; rds_from_cache(); rds_due = 1; dirty = 1; }
			}
			if (playing != was) { rssi_raw = 0; dirty = 1; if (!playing) rds_ps[0] = rds_rt[0] = 0; else rds_due = 1; }
			if (playing && visible && !wasvis && !rds_due && rdsjob.pid < 0) rds_due = 1;
			if (visible && read_run_vol()) dirty = 1;
			check_rec();
			if (playing && visible && idle) { enqueue(K_RSSI); start_next(); }
			if (configured && !frame_pending) {
				struct wl_callback *cb = wl_surface_frame(surf);
				wl_callback_add_listener(cb, &frame_l, NULL);
				frame_pending = 1;
				wl_surface_commit(surf);
			}
			/* one-shot messages ("Scan: 9 stations", errors) fade back to the normal line */
			if (status[0] && idle) {
				if (!status_at) status_at = t + 6000;
				else if (t >= status_at) { status[0] = 0; status_at = 0; dirty = 1; }
			} else status_at = 0;
		}
	}
	/* the radio keeps playing: just let a running command finish on its own */
	return 0;
}
