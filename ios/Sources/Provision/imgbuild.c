/* SPDX-License-Identifier: GPL-2.0-or-later */
#define _FILE_OFFSET_BITS 64
#define _POSIX_C_SOURCE 200809L
#include "imgbuild.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#define SEC            512u
#define SPC            16u          /* 8 KiB 簇：8GiB 卷约 100 万簇 */
#define RESERVED_SEC   32u
#define NFATS          2u
#define PART_LBA       2048ull
#define MAX_DIRS       128

#define FAT_EOC        0x0FFFFFF8u
#define FAT_MASK       0x0FFFFFFFu

typedef struct {
    FILE    *f;
    uint64_t total_bytes;
    uint64_t part_lba;
    uint32_t vol_sectors;
    uint32_t fat_sectors;
    uint32_t clusters;          /* 数据簇总数 */
    uint32_t next_cluster;
    uint8_t *fat;
    int      open;
    struct { char path[256]; uint32_t cluster; } dirs[MAX_DIRS];
    int ndirs;
} Img;

static Img g;

/* ---------------- 小工具 ---------------- */

static void put16(uint8_t *p, uint16_t v) { p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); }
static void put32(uint8_t *p, uint32_t v) { p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)(v >> 16); p[3] = (uint8_t)(v >> 24); }
static uint32_t get32(const uint8_t *p) { return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24); }

static uint32_t crc32_ieee(const uint8_t *buf, size_t len) {
    uint32_t c = 0xFFFFFFFFu;
    for (size_t i = 0; i < len; i++) {
        c ^= buf[i];
        for (int k = 0; k < 8; k++)
            c = (c >> 1) ^ (0xEDB88320u & (uint32_t)(-(int32_t)(c & 1)));
    }
    return ~c;
}

static int wr(uint64_t off, const void *buf, size_t len) {
    if (!g.f) return -EIO;
    if (fseeko(g.f, (off_t)off, SEEK_SET) != 0) return -errno;
    if (fwrite(buf, 1, len, g.f) != len) return -EIO;
    return 0;
}

static int rd(uint64_t off, void *buf, size_t len) {
    if (fseeko(g.f, (off_t)off, SEEK_SET) != 0) return -errno;
    if (fread(buf, 1, len, g.f) != len) return -EIO;
    return 0;
}

static uint64_t cluster_off(uint32_t c) {
    return (uint64_t)(g.part_lba + RESERVED_SEC + (uint64_t)NFATS * g.fat_sectors) * SEC
         + (uint64_t)(c - 2) * SPC * SEC;
}

static uint32_t fat_get(uint32_t c) {
    if (c >= g.clusters + 2) return FAT_EOC;
    return get32(g.fat + (size_t)c * 4) & FAT_MASK;
}

static void fat_set(uint32_t c, uint32_t v) {
    if (c >= g.clusters + 2) return;
    uint8_t *p = g.fat + (size_t)c * 4;
    uint32_t old = get32(p);
    put32(p, (old & 0xF0000000u) | (v & FAT_MASK));
}

static uint32_t alloc_clusters(uint32_t n) {
    if (n == 0) return 0;
    if (g.next_cluster + n > g.clusters + 2) return 0;
    uint32_t first = g.next_cluster;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t c = first + i;
        fat_set(c, (i + 1 == n) ? FAT_EOC : c + 1);
    }
    g.next_cluster += n;
    return first;
}

/* ---------------- GPT ---------------- */

static void put64(uint8_t *p, uint64_t v) {
    for (int i = 0; i < 8; i++) p[i] = (uint8_t)(v >> (8 * i));
}

/* 类型 GUID 按 GPT 磁盘上的小端形式直接写：EFI System Partition */
static const uint8_t kEspType[16] = {
    0x28,0x73,0x2A,0xC1,0x1F,0xF8,0xD2,0x11,0xBA,0x4B,0x00,0xA0,0xC9,0x3E,0xC9,0x3B };
static const uint8_t kDiskGuid[16] = {
    0x02,0x12,0x26,0x20,0x57,0x49,0x4E,0x49,0x4F,0x53,0x32,0x30,0x32,0x36,0x00,0x00 };
static const uint8_t kPartGuid[16] = {
    0x11,0x22,0x33,0x44,0x55,0x66,0x77,0x88,0x99,0xAA,0xBB,0xCC,0xDD,0xEE,0xFF,0x01 };

static void build_gpt_header(uint8_t *hdr, uint64_t total_lba, uint64_t current_lba,
                             uint64_t backup_lba, uint64_t entries_lba, uint32_t entries_crc) {
    memset(hdr, 0, SEC);
    memcpy(hdr, "EFI PART", 8);
    put32(hdr + 8, 0x00010000u);
    put32(hdr + 12, 92);
    put32(hdr + 20, 0);
    put64(hdr + 24, current_lba);
    put64(hdr + 32, backup_lba);
    put64(hdr + 40, 34);
    put64(hdr + 48, total_lba - 34);
    memcpy(hdr + 56, kDiskGuid, 16);
    put64(hdr + 72, entries_lba);
    put32(hdr + 80, 128);
    put32(hdr + 84, 128);
    put32(hdr + 88, entries_crc);
    put32(hdr + 16, crc32_ieee(hdr, 92));
}

static int write_gpt(uint64_t total_bytes) {
    uint8_t sec_[SEC];
    const uint64_t total_lba = total_bytes / SEC;
    if (total_lba < 8192) return -ENOSPC;

    const uint64_t part_start = PART_LBA;
    const uint64_t last_usable = total_lba - 34;          /* 备份表项占 33 扇区 + 头 1 */
    uint64_t avail = last_usable - part_start + 1;
    uint64_t part_sectors = avail - (avail % SPC);
    if (part_sectors < (uint64_t)SPC * 65536) return -ENOSPC;   /* 至少 512MiB，保证 FAT32 簇数达标 */

    g.part_lba = part_start;
    g.vol_sectors = (uint32_t)part_sectors;

    /* 保护 MBR */
    memset(sec_, 0, sizeof sec_);
    sec_[446] = 0x00; sec_[447] = 0x00; sec_[448] = 0x02; sec_[449] = 0x00;
    sec_[450] = 0xEE; sec_[451] = 0xFF; sec_[452] = 0xFF; sec_[453] = 0xFF;
    put32(sec_ + 454, 1);
    put32(sec_ + 458, (uint32_t)(total_lba - 1 > 0xFFFFFFFFull ? 0xFFFFFFFFull : total_lba - 1));
    sec_[510] = 0x55; sec_[511] = 0xAA;
    int rc = wr(0, sec_, SEC);
    if (rc) return rc;

    /* 分区表项：一个 ESP 占满可用区 */
    uint8_t entries[128 * 128];
    memset(entries, 0, sizeof entries);
    memcpy(entries + 0, kEspType, 16);
    memcpy(entries + 16, kPartGuid, 16);
    put64(entries + 32, part_start);
    put64(entries + 40, part_start + part_sectors - 1);
    put64(entries + 48, 0);
    static const uint16_t label[] = { 'W','I','N','I','N','S','T','A','L','L' };
    for (int i = 0; i < 10; i++) put16(entries + 56 + i * 2, label[i]);
    uint32_t entries_crc = crc32_ieee(entries, sizeof entries);

    uint8_t hdr[SEC];
    build_gpt_header(hdr, total_lba, 1, total_lba - 1, 2, entries_crc);
    if ((rc = wr(1ull * SEC, hdr, SEC))) return rc;
    if ((rc = wr(2ull * SEC, entries, sizeof entries))) return rc;

    /* 备份表项（最后 33 个扇区）与备份头（末扇区） */
    if ((rc = wr((total_lba - 33) * SEC, entries, sizeof entries))) return rc;
    uint8_t bh[SEC];
    build_gpt_header(bh, total_lba, total_lba - 1, 1, total_lba - 33, entries_crc);
    return wr((total_lba - 1) * SEC, bh, SEC);
}

/* ---------------- FAT32 ---------------- */

/* UTF-8 → UTF-16（BMP 足够，Windows 文件名不涉及代理对时不会出问题） */
static int utf8_to_utf16(const char *s, uint16_t *out, int max) {
    int n = 0;
    const unsigned char *p = (const unsigned char *)s;
    while (*p && n < max) {
        uint32_t cp;
        if (*p < 0x80) { cp = *p++; }
        else if ((*p & 0xE0) == 0xC0) { cp = (uint32_t)(p[0] & 0x1F) << 6 | (p[1] & 0x3F); p += 2; }
        else if ((*p & 0xF0) == 0xE0) { cp = (uint32_t)(p[0] & 0x0F) << 12 | (uint32_t)(p[1] & 0x3F) << 6 | (p[2] & 0x3F); p += 3; }
        else if ((*p & 0xF8) == 0xF0) {
            cp = (uint32_t)(p[0] & 0x07) << 18 | (uint32_t)(p[1] & 0x3F) << 12 | (uint32_t)(p[2] & 0x3F) << 6 | (p[3] & 0x3F);
            p += 4;
            if (cp > 0x10FFFF) cp = 0xFFFD;
        } else { cp = 0xFFFD; p++; }
        if (cp > 0xFFFF) {
            cp -= 0x10000;
            if (n + 2 > max) break;
            out[n++] = (uint16_t)(0xD800 | (cp >> 10));
            out[n++] = (uint16_t)(0xDC00 | (cp & 0x3FF));
        } else {
            out[n++] = (uint16_t)cp;
        }
    }
    return n;
}

static uint8_t make_sfn(const char *name, char out[11], int counter) {
    char base[9] = {0}, ext[4] = {0};
    const char *dot = strrchr(name, '.');
    size_t blen = dot ? (size_t)(dot - name) : strlen(name);
    int need_tilde = 0;
    uint8_t flags = 0;

    size_t bi = 0;
    for (size_t i = 0; i < blen && bi < 8; i++) {
        unsigned char c = (unsigned char)name[i];
        if (c >= 0x80) { need_tilde = 1; continue; }
        if (c >= 'a' && c <= 'z') { flags |= 0x08; c = (unsigned char)(c - 32); }
        else if (!((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || strchr("$%'-_@~`!(){}^#&", c))) {
            need_tilde = 1; c = '_';
        }
        base[bi++] = (char)c;
    }
    if (blen > 8) need_tilde = 1;

    if (dot) {
        size_t ei = 0;
        for (size_t i = 0; dot[1 + i] && ei < 3; i++) {
            unsigned char c = (unsigned char)dot[1 + i];
            if (c >= 0x80) { need_tilde = 1; continue; }
            if (c >= 'a' && c <= 'z') { flags |= 0x10; c = (unsigned char)(c - 32); }
            else if (!((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || strchr("$%'-_@~`!(){}^#&", c))) {
                need_tilde = 1; c = '_';
            }
            ext[ei++] = (char)c;
        }
        if (strlen(dot + 1) > 3) need_tilde = 1;
    }

    memset(out, ' ', 11);
    if (need_tilde) {
        char tail[8];
        snprintf(tail, sizeof tail, "~%d", counter > 9 ? 9 : counter);
        size_t keep = 8 - strlen(tail);
        char b2[9] = {0};
        memcpy(b2, base, keep < bi ? keep : bi);
        strcat(b2, tail);
        memcpy(out, b2, strlen(b2) > 8 ? 8 : strlen(b2));
    } else {
        memcpy(out, base, strlen(base));
    }
    memcpy(out + 8, ext, strlen(ext) > 3 ? 3 : strlen(ext));
    return need_tilde ? 0 : flags;
}

static uint8_t sfn_checksum(const char sfn[11]) {
    uint8_t s = 0;
    for (int i = 0; i < 11; i++) s = (uint8_t)(((s & 1) << 7) + (s >> 1) + (uint8_t)sfn[i]);
    return s;
}

static void set_entry(uint8_t *e, const char sfn[11], uint8_t attr, uint32_t cluster, uint32_t size) {
    memcpy(e, sfn, 11);
    e[11] = attr;
    e[12] = 0;
    e[13] = 0;
    put16(e + 14, 0);        /* 创建时间 */
    put16(e + 16, 0x5A21);   /* 2026-01-01 */
    put16(e + 18, 0x5A21);   /* 访问日期 */
    put16(e + 20, (uint16_t)(cluster >> 16));
    put16(e + 22, 0);
    put16(e + 24, 0);
    put16(e + 26, (uint16_t)(cluster & 0xFFFF));
    put32(e + 28, size);
}

static int sfn_exists(uint32_t dir, const char sfn[11]) {
    int per = (int)(SPC * SEC / 32);
    uint8_t buf[SPC * SEC];
    for (uint32_t c = dir; c >= 2 && c < g.clusters + 2; ) {
        if (rd(cluster_off(c), buf, sizeof buf)) return 0;
        for (int i = 0; i < per; i++) {
            uint8_t *e = buf + i * 32;
            if (e[0] == 0x00) return 0;
            if (e[0] == 0xE5 || e[11] == 0x0F) continue;
            if (memcmp(e, sfn, 11) == 0) return 1;
        }
        uint32_t nx = fat_get(c);
        if (nx >= FAT_EOC) return 0;
        c = nx;
    }
    return 0;
}

/* 在 dir 里找一个能放下 need 个连续项的位置，返回所在簇与簇内索引（通过出参） */
static int dir_find_free(uint32_t dir, int need, uint32_t *out_cluster, int *out_index) {
    int per = (int)(SPC * SEC / 32);
    uint8_t buf[SPC * SEC];
    uint32_t c = dir;
    while (1) {
        if (rd(cluster_off(c), buf, sizeof buf)) return -EIO;
        int run = 0, start = 0;
        for (int i = 0; i < per; i++) {
            uint8_t first = buf[i * 32];
            int free_slot = (first == 0x00 || first == 0xE5);
            if (free_slot) {
                if (run == 0) start = i;
                if (++run >= need) { *out_cluster = c; *out_index = start; return 0; }
            } else {
                run = 0;
            }
        }
        uint32_t nx = fat_get(c);
        if (nx >= FAT_EOC) {
            uint32_t nc = alloc_clusters(1);
            if (!nc) return -ENOSPC;
            fat_set(c, nc);
            fat_set(nc, FAT_EOC);
            uint8_t zero[SPC * SEC];
            memset(zero, 0, sizeof zero);
            if (wr(cluster_off(nc), zero, sizeof zero)) return -EIO;
            c = nc;
            continue;
        }
        c = nx;
    }
}

static int dir_add(uint32_t dir, const char *name, uint8_t attr, uint32_t cluster, uint32_t size) {
    uint16_t u16[256];
    int n = utf8_to_utf16(name, u16, 256);

    char sfn[11];
    uint8_t ntres = 0;
    int counter = 1;
    do {
        ntres = make_sfn(name, sfn, counter++);
    } while (sfn_exists(dir, sfn) && counter <= 9);
    uint8_t cksum = sfn_checksum(sfn);

    int lfn_count = (n + 12) / 13;
    int need = lfn_count + 1;

    uint32_t c; int idx;
    int rc = dir_find_free(dir, need, &c, &idx);
    if (rc) return rc;

    uint8_t buf[SPC * SEC];
    if (rd(cluster_off(c), buf, sizeof buf)) return -EIO;

    int slot = idx;
    for (int i = lfn_count - 1; i >= 0; i--) {
        uint8_t *e = buf + slot * 32;
        memset(e, 0, 32);
        e[0] = (uint8_t)(i + 1);
        if (i == lfn_count - 1) e[0] |= 0x40;
        e[11] = 0x0F;
        e[13] = cksum;
        put16(e + 26, 0);
        uint16_t chunk[13];
        for (int k = 0; k < 13; k++) {
            int src = i * 13 + k;
            chunk[k] = (src < n) ? u16[src] : (uint16_t)(src == n ? 0x0000 : 0xFFFF);
        }
        for (int k = 0; k < 5; k++) put16(e + 1 + k * 2, chunk[k]);
        for (int k = 5; k < 11; k++) put16(e + 14 + (k - 5) * 2, chunk[k]);
        put16(e + 28, chunk[11]);
        put16(e + 30, chunk[12]);
        slot++;
    }
    set_entry(buf + slot * 32, sfn, attr, cluster, size);
    buf[slot * 32 + 12] = ntres;
    return wr(cluster_off(c), buf, sizeof buf);
}

static uint32_t dir_lookup(const char *path) {
    for (int i = 0; i < g.ndirs; i++)
        if (strcmp(g.dirs[i].path, path) == 0) return g.dirs[i].cluster;
    return 0;
}

static uint32_t dir_root(void) { return 2; }

/* 逐级建目录，返回最深一级的簇 */
static int ensure_dir(const char *path, uint32_t *out) {
    char work[256];
    snprintf(work, sizeof work, "%s", path);
    uint32_t cur = dir_root();
    char acc[256] = "";
    char *save = NULL;
    for (char *tok = strtok_r(work, "/", &save); tok; tok = strtok_r(NULL, "/", &save)) {
        strcat(acc, "/");
        strcat(acc, tok);
        uint32_t found = dir_lookup(acc);
        if (found) { cur = found; continue; }
        uint32_t cl = alloc_clusters(1);
        if (!cl) return -ENOSPC;
        uint8_t zero[SPC * SEC];
        memset(zero, 0, sizeof zero);
        if (wr(cluster_off(cl), zero, sizeof zero)) return -EIO;
        int rc = dir_add(cur, tok, 0x10, cl, 0);
        if (rc) return rc;
        if (g.ndirs < MAX_DIRS) {
            snprintf(g.dirs[g.ndirs].path, sizeof g.dirs[g.ndirs].path, "%s", acc);
            g.dirs[g.ndirs].cluster = cl;
            g.ndirs++;
        }
        cur = cl;
    }
    *out = cur;
    return 0;
}

static void write_bpb(uint32_t fat_sectors, uint32_t clusters) {
    uint8_t bs[SEC];
    memset(bs, 0, SEC);
    bs[0] = 0xEB; bs[1] = 0x58; bs[2] = 0x90;
    memcpy(bs + 3, "MSWIN4.1", 8);
    put16(bs + 11, SEC);
    bs[13] = (uint8_t)SPC;
    put16(bs + 14, RESERVED_SEC);
    bs[16] = (uint8_t)NFATS;
    put16(bs + 17, 0);
    put16(bs + 19, 0);
    bs[21] = 0xF8;
    put16(bs + 22, 0);
    put16(bs + 24, 63);
    put16(bs + 26, 255);
    put32(bs + 28, 0);                    /* 分区内相对扇区 */
    put32(bs + 32, g.vol_sectors);
    put32(bs + 36, fat_sectors);
    put16(bs + 40, 0);
    put16(bs + 42, 0);
    put32(bs + 44, 2);                    /* 根目录簇 */
    put16(bs + 48, 1);                    /* FSInfo 扇区 */
    put16(bs + 50, 6);                    /* 备份引导扇区 */
    bs[64] = 0x80;
    bs[66] = 0x29;
    put32(bs + 67, 0x20261202u);
    memcpy(bs + 71, "WININSTALL ", 11);
    memcpy(bs + 82, "FAT32   ", 8);
    bs[510] = 0x55; bs[511] = 0xAA;
    wr((uint64_t)g.part_lba * SEC, bs, SEC);
    wr((uint64_t)(g.part_lba + 6) * SEC, bs, SEC);

    uint8_t fsi[SEC];
    memset(fsi, 0, SEC);
    put32(fsi + 0, 0x41615252u);
    put32(fsi + 484, 0x61417272u);
    put32(fsi + 488, clusters - (g.next_cluster - 2));
    put32(fsi + 492, g.next_cluster);
    put32(fsi + 508, 0xAA550000u);
    wr((uint64_t)(g.part_lba + 1) * SEC, fsi, SEC);
    wr((uint64_t)(g.part_lba + 7) * SEC, fsi, SEC);
}

int winimg_create(const char *path, uint64_t total_bytes, char *err, size_t errlen) {
    memset(&g, 0, sizeof g);
    if (total_bytes < (1ull << 30)) {
        if (err) snprintf(err, errlen, "镜像至少要 1GiB");
        return -EINVAL;
    }
    g.f = fopen(path, "wb+");
    if (!g.f) {
        if (err) snprintf(err, errlen, "无法创建 %s: %s", path, strerror(errno));
        return -errno;
    }
    g.total_bytes = total_bytes;
    if (ftruncate(fileno(g.f), (off_t)total_bytes) != 0) {
        if (err) snprintf(err, errlen, "ftruncate 失败: %s", strerror(errno));
        return -errno;
    }

    int rc = write_gpt(total_bytes);
    if (rc) { if (err) snprintf(err, errlen, "GPT 写入失败 (%d)", rc); return rc; }

    /* 反推 FAT 大小 */
    uint32_t clusters = (g.vol_sectors - RESERVED_SEC) / SPC;
    uint32_t fat_sectors = 0;
    for (int i = 0; i < 4; i++) {
        fat_sectors = ((uint64_t)(clusters + 2) * 4 + SEC - 1) / SEC;
        clusters = (uint32_t)((g.vol_sectors - RESERVED_SEC - NFATS * fat_sectors) / SPC);
    }
    if (clusters < 65525) {
        if (err) snprintf(err, errlen, "卷太小，簇数 %u 不足以做 FAT32", clusters);
        return -ENOSPC;
    }
    g.fat_sectors = fat_sectors;
    g.clusters = clusters;
    g.next_cluster = 3;                       /* 2 = 根目录，已占 */

    g.fat = calloc((size_t)fat_sectors * SEC, 1);
    if (!g.fat) return -ENOMEM;
    fat_set(0, 0x0FFFFFF8u);
    fat_set(1, 0x0FFFFFFFu);
    fat_set(2, FAT_EOC);

    uint8_t zero[SPC * SEC];
    memset(zero, 0, sizeof zero);
    wr(cluster_off(2), zero, sizeof zero);
    write_bpb(fat_sectors, clusters);

    snprintf(g.dirs[0].path, sizeof g.dirs[0].path, "/");
    g.dirs[0].cluster = 2;
    g.ndirs = 1;
    g.open = 1;
    return 0;
}

int winimg_mkdir(const char *vpath) {
    if (!g.open) return -EINVAL;
    char p[256];
    snprintf(p, sizeof p, "%s", vpath);
    for (char *q = p; *q; q++) if (*q == '\\') *q = '/';
    uint32_t cl = 0;
    return ensure_dir(p, &cl);
}

int winimg_add_file(const char *vpath, const char *src_path,
                    winimg_progress_cb cb, void *opaque) {
    if (!g.open) return -EINVAL;
    char p[256];
    snprintf(p, sizeof p, "%s", vpath);
    for (char *q = p; *q; q++) if (*q == '\\') *q = '/';

    char *slash = strrchr(p, '/');
    if (!slash) return -EINVAL;
    const char *name = slash + 1;
    *slash = 0;
    uint32_t dir = 0;
    int rc = ensure_dir(p[0] ? p : "/", &dir);
    if (rc) return rc;

    FILE *in = fopen(src_path, "rb");
    if (!in) return -errno;
    fseeko(in, 0, SEEK_END);
    uint64_t size = (uint64_t)ftello(in);
    fseeko(in, 0, SEEK_SET);
    if (size > 0xFFFFFFFFull - SPC * SEC) { fclose(in); return -EFBIG; }  /* FAT32 单文件 <4GiB */

    uint32_t ncl = (uint32_t)((size + SPC * SEC - 1) / (SPC * SEC));
    uint32_t first = ncl ? alloc_clusters(ncl) : 0;
    if (ncl && !first) { fclose(in); return -ENOSPC; }

    uint8_t buf[SPC * SEC];
    uint64_t done = 0;
    for (uint32_t i = 0; i < ncl; i++) {
        size_t want = (size_t)((size - done) > sizeof buf ? sizeof buf : (size - done));
        memset(buf, 0, sizeof buf);
        if (want && fread(buf, 1, want, in) != want) { fclose(in); return -EIO; }
        rc = wr(cluster_off(first + i), buf, sizeof buf);
        if (rc) { fclose(in); return rc; }
        done += want;
        if (cb) cb(done, size, opaque);
    }
    fclose(in);

    return dir_add(dir, name, 0x20, first, (uint32_t)size);
}

int winimg_close(char *err, size_t errlen) {
    if (!g.open) return -EINVAL;
    /* 双 FAT + FSInfo 回写 */
    size_t fat_bytes = (size_t)g.fat_sectors * SEC;
    uint64_t fat1 = (uint64_t)(g.part_lba + RESERVED_SEC) * SEC;
    uint64_t fat2 = fat1 + fat_bytes;
    if (wr(fat1, g.fat, fat_bytes) || wr(fat2, g.fat, fat_bytes)) {
        if (err) snprintf(err, errlen, "FAT 回写失败");
        return -EIO;
    }
    uint8_t fsi[SEC];
    memset(fsi, 0, SEC);
    put32(fsi + 0, 0x41615252u);
    put32(fsi + 484, 0x61417272u);
    put32(fsi + 488, g.clusters - (g.next_cluster - 2));
    put32(fsi + 492, g.next_cluster);
    put32(fsi + 508, 0xAA550000u);
    wr((uint64_t)(g.part_lba + 1) * SEC, fsi, SEC);
    wr((uint64_t)(g.part_lba + 7) * SEC, fsi, SEC);

    fflush(g.f);
    fsync(fileno(g.f));
    fclose(g.f);
    g.f = NULL;
    free(g.fat);
    g.fat = NULL;
    g.open = 0;
    return 0;
}

void winimg_abort(void) {
    if (g.f) fclose(g.f);
    free(g.fat);
    memset(&g, 0, sizeof g);
}

uint64_t winimg_free_bytes(void) {
    if (!g.open) return 0;
    return (uint64_t)(g.clusters + 2 - g.next_cluster) * SPC * SEC;
}

uint64_t winimg_partition_offset(void) {
    return g.part_lba * SEC;
}

int winimg_create_blank(const char *path, uint64_t total_bytes, char *err, size_t errlen) {
    if (!path || total_bytes < (1ull << 30)) {
        if (err) snprintf(err, errlen, "目标盘至少 1GiB");
        return -EINVAL;
    }
    FILE *f = fopen(path, "wb+");
    if (!f) {
        if (err) snprintf(err, errlen, "无法创建 %s: %s", path, strerror(errno));
        return -errno;
    }
    if (ftruncate(fileno(f), (off_t)total_bytes) != 0) {
        if (err) snprintf(err, errlen, "ftruncate 失败: %s", strerror(errno));
        fclose(f);
        unlink(path);
        return -errno;
    }
    fflush(f);
    fsync(fileno(f));
    fclose(f);
    return 0;
}

/* ---------------- 目标盘装机状态探针（只读） ---------------- */

/* Microsoft Basic Data（NTFS 数据分区），GPT 磁盘小端形式 */
static const uint8_t kBasicDataType[16] = {
    0xA2,0xA0,0xD0,0xEB,0xE5,0xB9,0x33,0x44,0x87,0xC0,0x68,0xB6,0xB7,0x26,0x99,0xC7 };

static uint16_t get16(const uint8_t *p) { return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8)); }
static uint64_t get64(const uint8_t *p) {
    uint64_t v = 0;
    for (int i = 7; i >= 0; i--) v = (v << 8) | p[i];
    return v;
}

/* 把普通文件名压成 8.3 目录项名（大写、空格补齐）。不支持长文件名。 */
static void sfn_of(const char *name, uint8_t out[11]) {
    memset(out, ' ', 11);
    int i = 0, o = 0;
    while (name[i] && name[i] != '.' && o < 8) {
        char c = name[i++];
        if (c >= 'a' && c <= 'z') c = (char)(c - 'a' + 'A');
        out[o++] = (uint8_t)c;
    }
    if (name[i] == '.') i++;
    o = 8;
    while (name[i] && o < 11) {
        char c = name[i++];
        if (c >= 'a' && c <= 'z') c = (char)(c - 'a' + 'A');
        out[o++] = (uint8_t)c;
    }
}

typedef struct {
    int      fd;
    uint32_t bps, spc, rsv, nfats, fatsz32, root, maxclus;
    uint64_t part_off;                 /* 分区起始绝对偏移（字节） */
    uint64_t fat_off, data_off;        /* 均相对文件开头 */
    uint64_t cl_bytes;
} FatProbe;

static int fat_cluster_off(const FatProbe *p, uint32_t c, uint64_t *off) {
    if (c < 2 || c > p->maxclus + 1) return -1;
    *off = p->data_off + (uint64_t)(c - 2) * p->cl_bytes;
    return 0;
}

static uint32_t fat_next(const FatProbe *p, uint32_t c) {
    uint8_t b[4];
    off_t o = (off_t)(p->fat_off + (uint64_t)c * 4);
    if (pread(p->fd, b, 4, o) != 4) return 0x0FFFFFFFu;
    return get32(b) & FAT_MASK;
}

/* 在目录簇链里找 8.3 名匹配项。命中返回 0；未命中或读失败返回 -1。 */
static int fat_dir_find(const FatProbe *p, uint32_t dir, const uint8_t sfn[11],
                        uint32_t *out_cluster, uint8_t *out_attr, uint8_t *buf) {
    uint32_t c = dir;
    int hops = 0;
    while (c >= 2 && c < 0x0FFFFFF8u && hops++ < 65536) {
        uint64_t off;
        if (fat_cluster_off(p, c, &off)) return -1;
        if (pread(p->fd, buf, (size_t)p->cl_bytes, (off_t)off) != (ssize_t)p->cl_bytes) return -1;
        for (size_t e = 0; e + 32 <= (size_t)p->cl_bytes; e += 32) {
            uint8_t *d = buf + e;
            if (d[0] == 0x00) return -1;              /* 目录结束 */
            if (d[0] == 0xE5) continue;               /* 已删除 */
            uint8_t attr = d[11];
            if (attr == 0x0F) continue;               /* LFN 槽 */
            if (attr & 0x08) continue;                /* 卷标 */
            if (memcmp(d, sfn, 11) == 0) {
                *out_cluster = ((uint32_t)get16(d + 20) << 16) | get16(d + 26);
                *out_attr = attr;
                return 0;
            }
        }
        c = fat_next(p, c);
    }
    return -1;
}

/* 顺序下钻若干级目录，最后一级必须是普通文件。 */
static int fat_has_file(FatProbe *p, const char *const *parts, int n, uint8_t *buf) {
    uint32_t c = p->root;
    for (int i = 0; i < n; i++) {
        uint8_t sfn[11];
        sfn_of(parts[i], sfn);
        uint32_t nc = 0;
        uint8_t attr = 0;
        if (fat_dir_find(p, c, sfn, &nc, &attr, buf)) return 0;
        if (i == n - 1) return (attr & 0x10) ? 0 : 1;
        if (!(attr & 0x10)) return 0;
        c = nc;
    }
    return 0;
}

/* ESP 的 FAT32 里是否存在后备引导器 \EFI\BOOT\BOOTAA64.EFI（或 bootmgfw 的备份路径）。 */
static int esp_has_boot_loader(int fd, uint64_t part_lba) {
    uint8_t bs[SEC];
    if (pread(fd, bs, SEC, (off_t)(part_lba * SEC)) != (ssize_t)SEC) return 0;
    if (bs[510] != 0x55 || bs[511] != 0xAA) return 0;
    if (memcmp(bs + 82, "FAT32", 5) != 0) return 0;

    FatProbe p;
    memset(&p, 0, sizeof p);
    p.fd = fd;
    p.bps = get16(bs + 11);
    p.spc = bs[13];
    p.rsv = get16(bs + 14);
    p.nfats = bs[16];
    p.fatsz32 = get32(bs + 36);
    p.root = get32(bs + 44);
    uint32_t tot32 = get32(bs + 32);
    if ((p.bps != 512 && p.bps != 1024 && p.bps != 2048 && p.bps != 4096)) return 0;
    if (p.spc == 0 || (p.spc & (p.spc - 1)) != 0 || p.spc > 128) return 0;
    if (p.rsv == 0 || p.nfats == 0 || p.fatsz32 == 0 || tot32 == 0) return 0;
    uint64_t meta = (uint64_t)p.rsv + (uint64_t)p.nfats * p.fatsz32;
    if (meta >= tot32) return 0;
    uint32_t data_secs = tot32 - (uint32_t)meta;
    p.maxclus = data_secs / p.spc;
    if (p.maxclus < 65525u) return 0;                 /* 不是 FAT32 簇量 */
    p.cl_bytes = (uint64_t)p.bps * p.spc;
    if (p.cl_bytes > (1u << 20)) return 0;
    p.part_off = part_lba * SEC;
    p.fat_off = p.part_off + (uint64_t)p.rsv * p.bps;
    p.data_off = p.part_off + meta * p.bps;

    uint8_t *buf = malloc((size_t)p.cl_bytes);
    if (!buf) return 0;
    static const char *const kFallback[] = { "EFI", "BOOT", "BOOTAA64.EFI" };
    static const char *const kMgr[] = { "EFI", "BOOT", "BOOTMGFW.EFI" };
    int ok = fat_has_file(&p, kFallback, 3, buf) || fat_has_file(&p, kMgr, 3, buf);
    free(buf);
    return ok;
}

int winimg_probe_disk(const char *path) {
    if (!path) return -EINVAL;
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -errno;
    int state = 0;
    uint8_t hdr[SEC];
    if (pread(fd, hdr, SEC, (off_t)SEC) != (ssize_t)SEC || memcmp(hdr, "EFI PART", 8) != 0) {
        close(fd);
        return 0;                                     /* 空盘 / 未分区 */
    }
    state |= WINIMG_DISK_HAS_GPT;

    uint64_t entries_lba = get64(hdr + 72);
    uint32_t nent = get32(hdr + 80), esz = get32(hdr + 84);
    if (nent > 256) nent = 256;
    if (entries_lba == 0 || entries_lba > (1ull << 40)) entries_lba = 0;
    if (esz >= 128 && esz <= 1024 && entries_lba) {
        uint64_t esp_first = 0;
        uint8_t ent[128];
        for (uint32_t i = 0; i < nent; i++) {
            off_t o = (off_t)(entries_lba * SEC + (uint64_t)i * esz);
            if (pread(fd, ent, 128, o) != 128) break;
            int zero = 1;
            for (int k = 0; k < 16; k++) if (ent[k]) { zero = 0; break; }
            if (zero) continue;
            uint64_t first = get64(ent + 32), last = get64(ent + 40);
            if (first == 0 || last < first) continue;
            if (memcmp(ent, kEspType, 16) == 0) {
                state |= WINIMG_DISK_HAS_ESP;
                if (!esp_first) esp_first = first;
            } else if (memcmp(ent, kBasicDataType, 16) == 0) {
                state |= WINIMG_DISK_HAS_NTFS;
            }
        }
        if (esp_first && esp_has_boot_loader(fd, esp_first)) state |= WINIMG_DISK_ESP_BOOT;
    }
    close(fd);
    return state;
}
