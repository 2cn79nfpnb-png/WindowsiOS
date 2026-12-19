/* SPDX-License-Identifier: GPL-2.0-or-later
 *
 * imgbuild 的宿主端测试：造 1.5GiB 镜像，塞几个文件，再用外部解析器校验。
 *   make test-imgbuild
 *   python3 tests/verify_imgbuild.py /tmp/winimg-test.img
 */
#include "imgbuild.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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
    }

    printf("\nnow run: python3 tests/verify_imgbuild.py %s\n", IMG);
    return rc;
}
