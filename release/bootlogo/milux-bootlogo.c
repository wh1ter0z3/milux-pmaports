// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 psigod
//
// milux-bootlogo: put the MiLux pictures into the Xiaomi Mi Pad 1 (mocha) stock bootloader, on the tablet, from the
// recovery zip. The zip carries no Xiaomi bytes: only MiLux's own pixels (bootlogo.bin), and this program patches
// the user's own RBL partition and re-signs the user's own BCT (eMMC boot0). It works on files only; the installer
// (release/recovery/bootlogo.sh) reads the partitions into files, runs this and does the writes.
//
// It accepts exactly one bootloader: the stock one MiLux was tested with (RBL/EBT sha256 a5810b32...). Anything
// else is "unknown" and the installer leaves the boot logo alone.
//
//   milux-bootlogo selftest                  AES-128 (FIPS-197), AES-CMAC (RFC 4493), SHA-256 known answers
//   milux-bootlogo check RBL EBT BOOT0       prints stock | milux | milux-v1 | unknown (the reason to stderr);
//                                            milux-v1: the first MiLux pictures (2026-12-28), upgraded like stock
//   milux-bootlogo patch-rbl IN OUT DATA     OUT = IN with the two pictures from DATA; IN: the stock or the v1 RBL
//   milux-bootlogo patch-bct IN OUT NEWRBL   OUT = boot0 IN with BCT entry 2 (RBL) = CMAC(NEWRBL[0:4 MiB]),
//                                            every BCT copy re-signed; nothing else changes
//   milux-bootlogo slots                     the 8 KiB slots of boot0 that hold a BCT copy (for the writer)
//
// Layout (Tegra124 BCT, measured on the dev tablet, notes/boot-logo.md in the workbench): 64 copies of 8 KiB at
// 0x0, 0x2000, then every 0x4000 up to 0xf8000; signature = AES-CMAC with the zero key at 0x310 over
// [0x6b0, 0x2000); 4 bootloader entries of 0x12c bytes from 0x1b4c (version, start block, start page, length,
// load address, entry point, attribute, CMAC[16] at +0x1c, RSA[256]); entry 2 = RBL (block 1408 = 14 MiB into the
// user area), entry 3 = EBT (block 896 = 6 MiB). nvtboot tries entry 2 first and falls back to entry 3.
// Picture records in the bootloader: u16 width, u16 height, u32 stride (w*3), u32 bpp (24), then w*h pixels as
// B G R 0: the 128x120 boot logo at 0x831d0 and the 506x656 fastboot picture at 0x921f8.
//
// AES-128 (encryption only), CMAC and SHA-256 are written here from FIPS-197, RFC 4493 and FIPS 180-4; no
// libraries besides libc. Build: release/bootlogo/build-helper.sh (static, musl, armv7 for the zip).

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define MIB (1024u * 1024u)
#define RBL_SIZE (8u * MIB)          /* EBT and RBL partitions, 16384 sectors */
#define BOOT0_SIZE (4u * MIB)        /* mmcblk0boot0 */
#define BL_LEN 0x400000u             /* hashed span of the bootloader (BCT entry length) */
#define BCT_SIZE 0x2000u
#define SIG_OFF 0x310u
#define SIGNED_START 0x6b0u
#define ENTRY0 0x1b4cu
#define ENTRY_SZ 0x12cu
#define HASH_IN_ENTRY 0x1cu
#define NCOPIES 64
#define LOAD_ADDR 0x80108000u

/* sha256 of the whole 8 MiB stock EBT/RBL partition, of the RBL after patch-rbl (the penguin pictures), and of the
 * first MiLux pictures (v1, 2026-12-28; differs from stock only in the pixels too) */
static const char STOCK_RBL_SHA[] = "a5810b329bf8b6e6649ad4d5b74f6998004731a7a6efe740a0cf3fd9815c41e0";
static const char MILUX_RBL_SHA[] = "1362bf4b010e9a22ce87dd372470565871a6c1f6893eb128a35ddef63798220b";
static const char V1_RBL_SHA[] = "5e661c6c810799eb496f41e6a2bedd2d0c6ae72757d8da0d319432a84cc52891";
/* zero-key AES-CMAC of the first 4 MiB of each, as the BCT stores it */
static const char STOCK_CMAC[] = "d554334cc0a238828511bcd8949ab352";
static const char MILUX_CMAC[] = "fcfcd68df118c10dff281fff4fbd0bfe";
static const char V1_CMAC[] = "d9425ee4fa0fbec8efad2a997f5ff70f";
/* sha256 of bootlogo.bin (the two MiLux pixel arrays, the penguin logo then the fastboot picture) */
static const char DATA_SHA[] = "ac0ad42a5cbb1cbc0b9e71cf11ff9c3465bc461f69efd250092bc6f7decf18dd";

struct pic { uint32_t rec, w, h; };
static const struct pic PICS[2] = { { 0x831d0, 128, 120 }, { 0x921f8, 506, 656 } };
#define DATA_SIZE ((128u * 120u + 506u * 656u) * 4u)

struct entry { uint32_t index, blk, attr; };
static const struct entry RBL_E = { 2, 1408, 9 }, EBT_E = { 3, 896, 8 };

/* ------------------------------------------------------------------ AES-128 (encrypt) */
static const uint8_t SBOX[256] = {
	0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76,
	0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0,
	0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15,
	0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75,
	0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84,
	0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf,
	0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8,
	0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2,
	0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73,
	0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb,
	0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79,
	0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08,
	0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a,
	0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e,
	0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf,
	0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16,
};

static uint8_t xt(uint8_t x) { return (uint8_t)((x << 1) ^ ((x & 0x80) ? 0x1b : 0)); }

static void aes_expand(const uint8_t key[16], uint8_t rk[176])
{
	uint8_t rcon = 1;
	memcpy(rk, key, 16);
	for (int i = 16; i < 176; i += 4) {
		uint8_t t[4];
		memcpy(t, rk + i - 4, 4);
		if (i % 16 == 0) {
			uint8_t u = t[0];
			t[0] = SBOX[t[1]] ^ rcon; t[1] = SBOX[t[2]]; t[2] = SBOX[t[3]]; t[3] = SBOX[u];
			rcon = xt(rcon);
		}
		for (int k = 0; k < 4; k++) rk[i + k] = rk[i - 16 + k] ^ t[k];
	}
}

static void aes_encrypt(const uint8_t rk[176], const uint8_t in[16], uint8_t out[16])
{
	uint8_t s[16], t[16];
	for (int i = 0; i < 16; i++) s[i] = in[i] ^ rk[i];
	for (int r = 1; r <= 10; r++) {
		for (int i = 0; i < 16; i++) t[i] = SBOX[s[(i + 4 * (i % 4)) % 16]];   /* SubBytes + ShiftRows */
		if (r < 10) {
			for (int c = 0; c < 4; c++) {                                    /* MixColumns */
				uint8_t *a = t + 4 * c, a0 = a[0], a1 = a[1], a2 = a[2], a3 = a[3], x = a0 ^ a1 ^ a2 ^ a3;
				a[0] ^= x ^ xt(a0 ^ a1); a[1] ^= x ^ xt(a1 ^ a2);
				a[2] ^= x ^ xt(a2 ^ a3); a[3] ^= x ^ xt(a3 ^ a0);
			}
		}
		for (int i = 0; i < 16; i++) s[i] = t[i] ^ rk[16 * r + i];
	}
	memcpy(out, s, 16);
}

/* ------------------------------------------------------------------ AES-CMAC (RFC 4493) */
static void dbl(uint8_t b[16])
{
	uint8_t c = b[0] & 0x80;
	for (int i = 0; i < 15; i++) b[i] = (uint8_t)((b[i] << 1) | (b[i + 1] >> 7));
	b[15] = (uint8_t)(b[15] << 1);
	if (c) b[15] ^= 0x87;
}

static void cmac_key(const uint8_t key[16], const uint8_t *m, size_t n, uint8_t mac[16])
{
	uint8_t rk[176], k1[16] = { 0 }, x[16] = { 0 }, last[16];
	aes_expand(key, rk);
	aes_encrypt(rk, k1, k1);
	dbl(k1);                                    /* k1 */
	size_t nb = n ? (n + 15) / 16 : 1;
	int complete = n && n % 16 == 0;
	for (size_t i = 0; i + 1 < nb; i++) {
		for (int k = 0; k < 16; k++) x[k] ^= m[16 * i + k];
		aes_encrypt(rk, x, x);
	}
	size_t rem = n - 16 * (nb - 1);
	memset(last, 0, 16);
	memcpy(last, m + 16 * (nb - 1), rem);
	if (!complete) { last[rem] = 0x80; dbl(k1); }   /* k2 = dbl(k1) */
	for (int k = 0; k < 16; k++) x[k] ^= last[k] ^ k1[k];
	aes_encrypt(rk, x, mac);
}

static const uint8_t ZERO_KEY[16];
static void cmac0(const uint8_t *m, size_t n, uint8_t mac[16]) { cmac_key(ZERO_KEY, m, n, mac); }

/* ------------------------------------------------------------------ SHA-256 (FIPS 180-4) */
static const uint32_t K256[64] = {
	0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
	0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
	0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
	0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
	0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
	0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
	0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
	0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2,
};
#define ROR(x, n) (((x) >> (n)) | ((x) << (32 - (n))))

static void sha256_block(uint32_t h[8], const uint8_t *p)
{
	uint32_t w[64], a, b, c, d, e, f, g, hh;
	for (int i = 0; i < 16; i++)
		w[i] = (uint32_t)p[4 * i] << 24 | (uint32_t)p[4 * i + 1] << 16 | (uint32_t)p[4 * i + 2] << 8 | p[4 * i + 3];
	for (int i = 16; i < 64; i++) {
		uint32_t s0 = ROR(w[i - 15], 7) ^ ROR(w[i - 15], 18) ^ (w[i - 15] >> 3);
		uint32_t s1 = ROR(w[i - 2], 17) ^ ROR(w[i - 2], 19) ^ (w[i - 2] >> 10);
		w[i] = w[i - 16] + s0 + w[i - 7] + s1;
	}
	a = h[0]; b = h[1]; c = h[2]; d = h[3]; e = h[4]; f = h[5]; g = h[6]; hh = h[7];
	for (int i = 0; i < 64; i++) {
		uint32_t t1 = hh + (ROR(e, 6) ^ ROR(e, 11) ^ ROR(e, 25)) + ((e & f) ^ (~e & g)) + K256[i] + w[i];
		uint32_t t2 = (ROR(a, 2) ^ ROR(a, 13) ^ ROR(a, 22)) + ((a & b) ^ (a & c) ^ (b & c));
		hh = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
	}
	h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
}

static void sha256(const uint8_t *m, size_t n, uint8_t out[32])
{
	uint32_t h[8] = { 0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19 };
	uint8_t blk[128];
	size_t i = 0;
	for (; i + 64 <= n; i += 64) sha256_block(h, m + i);
	size_t r = n - i;
	memset(blk, 0, sizeof(blk));
	memcpy(blk, m + i, r);
	blk[r] = 0x80;
	size_t tot = r + 1 + 8 <= 64 ? 64 : 128;
	uint64_t bits = (uint64_t)n * 8;
	for (int k = 0; k < 8; k++) blk[tot - 1 - k] = (uint8_t)(bits >> (8 * k));
	sha256_block(h, blk);
	if (tot == 128) sha256_block(h, blk + 64);
	for (int k = 0; k < 8; k++) {
		out[4 * k] = (uint8_t)(h[k] >> 24); out[4 * k + 1] = (uint8_t)(h[k] >> 16);
		out[4 * k + 2] = (uint8_t)(h[k] >> 8); out[4 * k + 3] = (uint8_t)h[k];
	}
}

/* ------------------------------------------------------------------ helpers */
static void hex(const uint8_t *b, size_t n, char *out)
{
	for (size_t i = 0; i < n; i++) sprintf(out + 2 * i, "%02x", b[i]);
	out[2 * n] = 0;
}

static int sha_is(const uint8_t *m, size_t n, const char *want)
{
	uint8_t d[32]; char s[65];
	sha256(m, n, d); hex(d, 32, s);
	return strcmp(s, want) == 0;
}

static int mac_is(const uint8_t mac[16], const char *want)
{
	char s[33];
	hex(mac, 16, s);
	return strcmp(s, want) == 0;
}

static void unhex(const char *s, uint8_t *b, size_t n)
{
	for (size_t i = 0; i < n; i++) { unsigned v; sscanf(s + 2 * i, "%2x", &v); b[i] = (uint8_t)v; }
}

static uint32_t le32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }
static uint32_t le16(const uint8_t *p) { return p[0] | p[1] << 8; }

static uint8_t *load(const char *path, size_t want)
{
	int fd = open(path, O_RDONLY);
	if (fd < 0) { fprintf(stderr, "cannot open %s: %s\n", path, strerror(errno)); return NULL; }
	uint8_t *b = malloc(want + 1);
	size_t got = 0;
	while (b && got < want + 1) {
		ssize_t r = read(fd, b + got, want + 1 - got);
		if (r < 0 && errno == EINTR) continue;
		if (r <= 0) break;
		got += (size_t)r;
	}
	close(fd);
	if (!b || got != want) {
		fprintf(stderr, "%s: %zu bytes, expected %zu\n", path, got, want);
		free(b);
		return NULL;
	}
	return b;
}

static int save(const char *path, const uint8_t *b, size_t n)
{
	int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd < 0) { fprintf(stderr, "cannot create %s: %s\n", path, strerror(errno)); return -1; }
	size_t done = 0;
	while (done < n) {
		ssize_t w = write(fd, b + done, n - done);
		if (w < 0 && errno == EINTR) continue;
		if (w <= 0) { fprintf(stderr, "write %s: %s\n", path, strerror(errno)); close(fd); return -1; }
		done += (size_t)w;
	}
	if (fsync(fd) != 0 || close(fd) != 0) { fprintf(stderr, "fsync %s: %s\n", path, strerror(errno)); return -1; }
	return 0;
}

static uint32_t copy_off(int i) { return i == 0 ? 0 : i == 1 ? 0x2000u : 0x4000u * (uint32_t)(i - 1); }
static uint32_t entry_off(uint32_t idx) { return ENTRY0 + idx * ENTRY_SZ; }
static uint32_t hash_off(uint32_t idx) { return entry_off(idx) + HASH_IN_ENTRY; }

/* every BCT copy: identical to copy 0, validly signed, bootloader entries 2 and 3 as on the tested tablet.
 * The CMACs of entries 2 and 3 go to e2/e3. Returns 0 or prints why not and returns -1. */
static int bct_valid(const uint8_t *b0, uint8_t e2[16], uint8_t e3[16])
{
	const uint8_t *c0 = b0;
	for (int i = 0; i < NCOPIES; i++) {
		const uint8_t *c = b0 + copy_off(i);
		uint8_t mac[16];
		cmac0(c + SIGNED_START, BCT_SIZE - SIGNED_START, mac);
		if (memcmp(mac, c + SIG_OFF, 16) != 0) {
			fprintf(stderr, "BCT copy %d at 0x%x: signature does not verify with the zero key\n", i, copy_off(i));
			return -1;
		}
		if (memcmp(c, c0, BCT_SIZE) != 0) {
			fprintf(stderr, "BCT copy %d at 0x%x differs from copy 0\n", i, copy_off(i));
			return -1;
		}
	}
	const struct entry *es[2] = { &RBL_E, &EBT_E };
	for (int k = 0; k < 2; k++) {
		const uint8_t *e = c0 + entry_off(es[k]->index);
		uint32_t ver = le32(e), blk = le32(e + 4), page = le32(e + 8), len = le32(e + 12);
		uint32_t ld = le32(e + 16), ep = le32(e + 20), attr = le32(e + 24);
		if (ver != 1 || blk != es[k]->blk || page != 0 || len != BL_LEN || ld != LOAD_ADDR || ep != LOAD_ADDR ||
		    attr != es[k]->attr) {
			fprintf(stderr, "BCT bootloader entry %u is not the expected one (blk %u page %u len 0x%x load 0x%x attr %u)\n",
				es[k]->index, blk, page, len, ld, attr);
			return -1;
		}
	}
	memcpy(e2, c0 + hash_off(RBL_E.index), 16);
	memcpy(e3, c0 + hash_off(EBT_E.index), 16);
	return 0;
}

/* ------------------------------------------------------------------ self-test */
static int selftest(void)
{
	/* FIPS-197 appendix C.1 */
	uint8_t key[16], pt[16], ct[16], rk[176], mac[16];
	unhex("000102030405060708090a0b0c0d0e0f", key, 16);
	unhex("00112233445566778899aabbccddeeff", pt, 16);
	aes_expand(key, rk); aes_encrypt(rk, pt, ct);
	if (!mac_is(ct, "69c4e0d86a7b0430d8cdb78070b4c55a")) return -1;
	/* RFC 4493 section 4, examples 1-4 */
	static const char *msg = "6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51"
				 "30c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710";
	static const struct { size_t n; const char *t; } v[4] = {
		{ 0, "bb1d6929e95937287fa37d129b756746" }, { 16, "070a16b46b4d4144f79bdd9dd04a287c" },
		{ 40, "dfa66747de9ae63030ca32611497c827" }, { 64, "51f0bebf7e3b9d92fc49741779363cfe" } };
	uint8_t m[64];
	unhex("2b7e151628aed2a6abf7158809cf4f3c", key, 16);
	unhex(msg, m, 64);
	for (int i = 0; i < 4; i++) {
		cmac_key(key, m, v[i].n, mac);
		if (!mac_is(mac, v[i].t)) return -1;
	}
	/* FIPS 180-4 examples ("abc", the 56-byte two-block message, the empty string) */
	if (!sha_is((const uint8_t *)"abc", 3, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")) return -1;
	if (!sha_is((const uint8_t *)"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq", 56,
		    "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")) return -1;
	if (!sha_is((const uint8_t *)"", 0, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")) return -1;
	return 0;
}

/* ------------------------------------------------------------------ commands */
static int cmd_check(const char *rblp, const char *ebtp, const char *b0p)
{
	uint8_t *rbl = load(rblp, RBL_SIZE), *ebt = load(ebtp, RBL_SIZE), *b0 = load(b0p, BOOT0_SIZE);
	uint8_t e2[16], e3[16], mac[16];
	const char *state = "unknown";
	if (!rbl || !ebt || !b0) goto out;
	if (!sha_is(ebt, RBL_SIZE, STOCK_RBL_SHA)) { fprintf(stderr, "EBT is not the tested stock bootloader\n"); goto out; }
	if (bct_valid(b0, e2, e3) != 0) goto out;
	cmac0(ebt, BL_LEN, mac);
	if (!mac_is(mac, STOCK_CMAC) || memcmp(mac, e3, 16) != 0) {
		fprintf(stderr, "BCT entry 3 (EBT) does not hold the stock EBT's CMAC\n");
		goto out;
	}
	cmac0(rbl, BL_LEN, mac);
	if (memcmp(mac, e2, 16) != 0) { fprintf(stderr, "BCT entry 2 does not match RBL\n"); goto out; }
	if (sha_is(rbl, RBL_SIZE, STOCK_RBL_SHA) && mac_is(mac, STOCK_CMAC)) state = "stock";
	else if (sha_is(rbl, RBL_SIZE, MILUX_RBL_SHA) && mac_is(mac, MILUX_CMAC)) state = "milux";
	else if (sha_is(rbl, RBL_SIZE, V1_RBL_SHA) && mac_is(mac, V1_CMAC)) state = "milux-v1";
	else fprintf(stderr, "RBL is neither the stock nor the MiLux bootloader\n");
out:
	printf("%s\n", state);
	free(rbl); free(ebt); free(b0);
	return 0;
}

static int cmd_patch_rbl(const char *inp, const char *outp, const char *datap)
{
	int rc = 1;
	uint8_t *in = load(inp, RBL_SIZE), *data = load(datap, DATA_SIZE), *out = NULL;
	if (!in || !data) goto done;
	if (!sha_is(in, RBL_SIZE, STOCK_RBL_SHA) && !sha_is(in, RBL_SIZE, V1_RBL_SHA)) {
		fprintf(stderr, "%s is neither the stock nor the v1 RBL\n", inp);
		goto done;
	}
	if (!sha_is(data, DATA_SIZE, DATA_SHA)) { fprintf(stderr, "%s is not the MiLux picture data\n", datap); goto done; }
	out = malloc(RBL_SIZE);
	if (!out) goto done;
	memcpy(out, in, RBL_SIZE);
	uint32_t d = 0, prev = 0;
	for (int i = 0; i < 2; i++) {
		const uint8_t *r = in + PICS[i].rec;
		if (le16(r) != PICS[i].w || le16(r + 2) != PICS[i].h || le32(r + 4) != PICS[i].w * 3 || le32(r + 8) != 24) {
			fprintf(stderr, "picture record %d at 0x%x is not %ux%u\n", i, PICS[i].rec, PICS[i].w, PICS[i].h);
			goto done;
		}
		uint32_t px = PICS[i].rec + 12, n = PICS[i].w * PICS[i].h * 4;
		/* everything between the pictures must be unchanged */
		if (memcmp(out + prev, in + prev, px - prev) != 0) goto done;
		memcpy(out + px, data + d, n);
		d += n; prev = px + n;
		if (memcmp(out + PICS[i].rec, in + PICS[i].rec, 12) != 0) goto done;   /* header untouched */
	}
	if (d != DATA_SIZE || memcmp(out + prev, in + prev, RBL_SIZE - prev) != 0) goto done;
	if (!sha_is(out, RBL_SIZE, MILUX_RBL_SHA)) { fprintf(stderr, "the patched RBL is not the tested image\n"); goto done; }
	uint8_t mac[16];
	cmac0(out, BL_LEN, mac);
	if (!mac_is(mac, MILUX_CMAC)) { fprintf(stderr, "the patched RBL's CMAC is wrong\n"); goto done; }
	if (save(outp, out, RBL_SIZE) != 0) goto done;
	printf("%s\n", MILUX_RBL_SHA);
	rc = 0;
done:
	if (rc) fprintf(stderr, "patch-rbl failed\n");
	free(in); free(data); free(out);
	return rc;
}

static int cmd_patch_bct(const char *inp, const char *outp, const char *newrblp)
{
	int rc = 1;
	uint8_t *in = load(inp, BOOT0_SIZE), *rbl = load(newrblp, RBL_SIZE), *out = NULL, *undo = NULL;
	uint8_t e2[16], e3[16], nm[16], sm[16], mac[16];
	if (!in || !rbl) goto done;
	if (!sha_is(rbl, RBL_SIZE, MILUX_RBL_SHA)) { fprintf(stderr, "%s is not the MiLux RBL\n", newrblp); goto done; }
	cmac0(rbl, BL_LEN, nm);
	unhex(STOCK_CMAC, sm, 16);
	if (!mac_is(nm, MILUX_CMAC)) goto done;
	/* the input: a valid stock BCT (also proves the zero key and the offsets are right for this unit) */
	if (bct_valid(in, e2, e3) != 0) goto done;
	uint8_t v1[16];
	unhex(V1_CMAC, v1, 16);
	if ((memcmp(e2, sm, 16) != 0 && memcmp(e2, v1, 16) != 0) || memcmp(e3, sm, 16) != 0) {
		fprintf(stderr, "the BCT does not hash the stock (or v1) bootloader in entry 2 and the stock one in entry 3\n");
		goto done;
	}
	out = malloc(BOOT0_SIZE); undo = malloc(BOOT0_SIZE);
	if (!out || !undo) goto done;
	memcpy(out, in, BOOT0_SIZE);
	for (int i = 0; i < NCOPIES; i++) {
		uint8_t *c = out + copy_off(i);
		memcpy(c + hash_off(RBL_E.index), nm, 16);
		cmac0(c + SIGNED_START, BCT_SIZE - SIGNED_START, c + SIG_OFF);
	}
	/* nothing but the 64 x (entry 2 CMAC + signature) may differ */
	memcpy(undo, out, BOOT0_SIZE);
	for (int i = 0; i < NCOPIES; i++) {
		uint32_t o = copy_off(i);
		memcpy(undo + o + hash_off(RBL_E.index), in + o + hash_off(RBL_E.index), 16);
		memcpy(undo + o + SIG_OFF, in + o + SIG_OFF, 16);
	}
	if (memcmp(undo, in, BOOT0_SIZE) != 0) { fprintf(stderr, "internal error: other bytes changed\n"); goto done; }
	/* the output: every copy signed, entry 2 = the MiLux RBL, entry 3 = stock EBT */
	if (bct_valid(out, e2, e3) != 0) goto done;
	if (memcmp(e2, nm, 16) != 0 || memcmp(e3, sm, 16) != 0) goto done;
	for (int i = 0; i < NCOPIES; i++) {
		const uint8_t *c = out + copy_off(i);
		cmac0(c + SIGNED_START, BCT_SIZE - SIGNED_START, mac);
		if (memcmp(mac, c + SIG_OFF, 16) != 0) goto done;
	}
	if (save(outp, out, BOOT0_SIZE) != 0) goto done;
	uint8_t d[32]; char s[65];
	sha256(out, BOOT0_SIZE, d); hex(d, 32, s);
	printf("%s\n", s);
	rc = 0;
done:
	if (rc) fprintf(stderr, "patch-bct failed\n");
	free(in); free(rbl); free(out); free(undo);
	return rc;
}

int main(int argc, char **argv)
{
	if (selftest() != 0) { fprintf(stderr, "milux-bootlogo: self-test FAILED (AES/CMAC/SHA-256)\n"); return 3; }
	if (argc == 2 && !strcmp(argv[1], "selftest")) { printf("ok\n"); return 0; }
	if (argc == 2 && !strcmp(argv[1], "slots")) {
		for (int i = 0; i < NCOPIES; i++) printf("%u%c", copy_off(i) / BCT_SIZE, i + 1 < NCOPIES ? ' ' : '\n');
		return 0;
	}
	if (argc == 5 && !strcmp(argv[1], "check")) return cmd_check(argv[2], argv[3], argv[4]);
	if (argc == 5 && !strcmp(argv[1], "patch-rbl")) return cmd_patch_rbl(argv[2], argv[3], argv[4]);
	if (argc == 5 && !strcmp(argv[1], "patch-bct")) return cmd_patch_bct(argv[2], argv[3], argv[4]);
	fprintf(stderr, "usage: milux-bootlogo selftest | slots | check RBL EBT BOOT0 | patch-rbl IN OUT DATA |"
			" patch-bct IN OUT NEWRBL\n");
	return 2;
}
