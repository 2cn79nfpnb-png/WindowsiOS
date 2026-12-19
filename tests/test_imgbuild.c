/* SPDX-License-Identifier: GPL-2.0-or-later
 *
 * imgbuild 的宿主端测试：造 1.5GiB 镜像，塞几个文件，再用外部解析器校验。
 *   make test-imgbuild
 *   python3 tests/verify_imgbuild.py /tmp/winimg-test.img
 */
#define _FILE_OFFSET_BITS 64
#define _POSIX_C_SOURCE 200809L
#include "imgbuild.h"

#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define IMG "/tmp/winimg-test.img"
#define SRC_DIR "/tmp/winimg-src"

static void progress(uint64_t done, uint64_t total, void *opaque) {
    (void)opaque;
    int pct = total ? (int)(done * 100 / total) : 100;
    if (pct % 25 == 0) printf("  %3d%%\n", pct);
}

static void mkfile(const char *name, size_t bytes, unsigned seed) {
    char path[512];
    snprintf(path, sizeof path, "%s/%s", SRC_DIR, name);
    FILE *f = fopen(path, "wb");
    if (!f) { perror(path); exit(1); }
    unsigned x = seed;
    unsigned char buf[8192];
    size_t left = bytes;
    while (left) {
        size_t k = left > sizeof buf ? sizeof buf : left;
        for (size_t i = 0; i < k; i++) { x = x * 1103515245u + 12345u; buf[i] = (unsigned char)(x >> 16); }
        fwrite(buf, 1, k, f);
        left -= k;
    }
    fclose(f);
}

static int add(const char *vpath, const char *name) {
    char src[512];
    snprintf(src, sizeof src, "%s/%s", SRC_DIR, name);
    int rc = winimg_add_file(vpath, src, progress, NULL);
    printf("add %-46s -> %d\n", vpath, rc);
    return rc;
}

/* 独立于 imgbuild 的写出路径，手工拼一块「Windows Setup 装完之后」的盘：
 * GPT（ESP + NTFS 两个分区）+ Windows 风格 BPB（bps=512, spc=1, rsv=32）
 * + ESP 里 \EFI\BOOT\BOOTAA64.EFI。用来验证探针不是只认自己写的盘。 */
static void w16(uint8_t *p, uint16_t v) { p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); }
static void w32(uint8_t *p, uint32_t v) { for (int i = 0; i < 4; i++) p[i] = (uint8_t)(v >> (8 * i)); }
static void w64(uint8_t *p, uint64_t v) { for (int i = 0; i < 8; i++) p[i] = (uint8_t)(v >> (8 * i)); }

static int build_windows_like(const char *path, int with_loader) {
    const uint32_t SEC = 512, RSV = 32, NFATS = 2, FATSZ = 1280, TOT = 163840;
    const uint64_t ESP_LBA = 2048;
    const size_t IMG_SZ = 128u << 20;
    static const uint8_t esp_guid[16] = {0x28,0x73,0x2A,0xC1,0x1F,0xF8,0xD2,0x11,0xBA,0x4B,0x00,0xA0,0xC9,0x3E,0xC9,0x3B};
    static const uint8_t ntfs_guid[16] = {0xA2,0xA0,0xD0,0xEB,0xE5,0xB9,0x33,0x44,0x87,0xC0,0x68,0xB6,0xB7,0x26,0x99,0xC7};
    FILE *f = fopen(path, "wb+");
    if (!f) return -1;
    if (ftruncate(fileno(f), (off_t)IMG_SZ)) { fclose(f); return -1; }
    uint8_t sec[512], ent[128];
    memset(sec, 0, sizeof sec); memcpy(sec, "EFI PART", 8); w64(sec + 72, 2); w32(sec + 80, 128); w32(sec + 84, 128);
    fseeko(f, 512, SEEK_SET); fwrite(sec, 1, 512, f);
    memset(ent, 0, 128);
    memcpy(ent, esp_guid, 16); w64(ent + 32, ESP_LBA); w64(ent + 40, ESP_LBA + TOT - 1);
    fseeko(f, 2 * 512, SEEK_SET); fwrite(ent, 1, 128, f);
    memset(ent, 0, 128);
    memcpy(ent, ntfs_guid, 16); w64(ent + 32, ESP_LBA + TOT); w64(ent + 40, IMG_SZ / SEC - 1);
    fseeko(f, 2 * 512 + 128, SEEK_SET); fwrite(ent, 1, 128, f);
    memset(sec, 0, sizeof sec);
    sec[0] = 0xEB; sec[1] = 0x58; sec[2] = 0x90;
    w16(sec + 11, SEC); sec[13] = 1; w16(sec + 14, RSV); sec[16] = NFATS;
    w32(sec + 32, TOT); w32(sec + 36, FATSZ); w32(sec + 44, 2);
    memcpy(sec + 82, "FAT32   ", 8); sec[510] = 0x55; sec[511] = 0xAA;
    uint64_t esp_off = ESP_LBA * SEC;
    fseeko(f, (off_t)esp_off, SEEK_SET); fwrite(sec, 1, 512, f);
    uint8_t *fat = calloc(1, FATSZ * SEC);
    for (int c = 2; c <= 5; c++) w32(fat + c * 4, 0x0FFFFFFFu);
    fseeko(f, (off_t)(esp_off + (uint64_t)RSV * SEC), SEEK_SET); fwrite(fat, 1, FATSZ * SEC, f);
    fseeko(f, (off_t)(esp_off + (uint64_t)(RSV + FATSZ) * SEC), SEEK_SET); fwrite(fat, 1, FATSZ * SEC, f);
    free(fat);
    uint64_t cl0 = esp_off + (uint64_t)(RSV + NFATS * FATSZ) * SEC;
    uint8_t cl[512];
    memset(cl, 0, 512); memcpy(cl, "EFI        ", 11); cl[11] = 0x10; w16(cl + 26, 3);
    fseeko(f, (off_t)(cl0 + 0 * 512), SEEK_SET); fwrite(cl, 1, 512, f);
    memset(cl, 0, 512); memcpy(cl, "BOOT       ", 11); cl[11] = 0x10; w16(cl + 26, 4);
    fseeko(f, (off_t)(cl0 + 1 * 512), SEEK_SET); fwrite(cl, 1, 512, f);
    memset(cl, 0, 512);
    if (with_loader) { memcpy(cl, "BOOTAA64EFI", 11); cl[11] = 0x20; w16(cl + 26, 5); w32(cl + 28, 1u << 20); }
    fseeko(f, (off_t)(cl0 + 2 * 512), SEEK_SET); fwrite(cl, 1, 512, f);
    memset(cl, 0, 512); memcpy(cl, "MZ", 2);
    fseeko(f, (off_t)(cl0 + 3 * 512), SEEK_SET); fwrite(cl, 1, 512, f);
    fflush(f); fclose(f);
    return 0;
}

int main(void) {
    char cmd[512], err[256] = {0};
    snprintf(cmd, sizeof cmd, "rm -rf %s && mkdir -p %s", SRC_DIR, SRC_DIR);
    if (system(cmd) != 0) return 1;

    mkfile("BOOTAA64.EFI", 1u << 20, 7);
    mkfile("boot.wim", 3u << 20, 11);
    mkfile("install.swm", 5u << 20, 13);
    mkfile("readme.txt", 12345, 17);

    remove(IMG);
    int rc = winimg_create(IMG, 1536ull << 20, err, sizeof err);
    printf("create rc=%d %s\n", rc, err);
    if (rc) return 1;

    winimg_mkdir("/EFI");
    winimg_mkdir("/EFI/BOOT");
    winimg_mkdir("/sources");
    winimg_mkdir("/EFI/Microsoft/Boot");

    if (add("/EFI/BOOT/BOOTAA64.EFI", "BOOTAA64.EFI")) return 1;
    if (add("/sources/boot.wim", "boot.wim")) return 1;
    if (add("/sources/install.swm", "install.swm")) return 1;
    if (add("/sources/Windows 11 ARM64 安装说明.txt", "readme.txt")) return 1;

    printf("free after writes: %llu bytes\n", (unsigned long long)winimg_free_bytes());
    rc = winimg_close(err, sizeof err);
    printf("close rc=%d %s\n", rc, err);
    if (rc) return rc;

    {
        int st = winimg_probe_disk(IMG);
        printf("probe installer media -> 0x%x (expect 0xb)\n", st);
        if (st != (WINIMG_DISK_HAS_GPT | WINIMG_DISK_HAS_ESP | WINIMG_DISK_ESP_BOOT)) return 1;

        const char *blank = "/tmp/winimg-blank.img";
        remove(blank);
        if (winimg_create_blank(blank, 1ull << 30, err, sizeof err)) { printf("blank: %s\n", err); return 1; }
        st = winimg_probe_disk(blank);
        printf("probe blank disk -> 0x%x (expect 0x0)\n", st);
        remove(blank);
        if (st != 0) return 1;

        printf("probe missing file -> %d (expect negative)\n", winimg_probe_disk("/tmp/winimg-nonexistent.img"));
        if (winimg_probe_disk("/tmp/winimg-nonexistent.img") >= 0) return 1;

        const char *wl = "/tmp/winimg-windows-like.img";
        if (build_windows_like(wl, 1)) { printf("synthetic build failed\n"); return 1; }
        st = winimg_probe_disk(wl);
        printf("probe Windows-like installed disk -> 0x%x (expect 0xf)\n", st);
        if (st != 0xf) return 1;
        build_windows_like(wl, 0);
        st = winimg_probe_disk(wl);
        printf("probe Windows-like disk without loader -> 0x%x (expect 0x7)\n", st);
        if (st != 0x7) return 1;
        remove(wl);
    }

    printf("\nnow run: python3 tests/verify_imgbuild.py %s\n", IMG);
    return rc;
}
