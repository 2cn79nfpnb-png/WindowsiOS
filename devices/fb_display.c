#include "fb_display.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* RAMFBCfg written by EDK2 QemuRamFbDxe via fw_cfg DMA to "etc/ramfb" (28 bytes, big-endian):
   struct RAMFBCfg {
       uint64_t addr;
       uint32_t fourcc;
       uint32_t flags;
       uint32_t width;
       uint32_t height;
       uint32_t stride;
   } __attribute__((packed));
*/

static uint32_t be32(const uint8_t *p) {
    uint32_t v;
    memcpy(&v, p, 4);
    return __builtin_bswap32(v);
}

static uint64_t be64(const uint8_t *p) {
    uint64_t v;
    memcpy(&v, p, 8);
    return __builtin_bswap64(v);
}

/* HV_FB_TILES=0 is the escape hatch for a device where partial uploads look
   wrong: upload the whole frame on every tick instead of trusting the tile
   hashes. Correct but wasteful (8 MB at 60 Hz), so only as a fallback. */
static int tiles_disabled(void) {
    static int off = -1;
    if (off < 0) {
        const char *v = getenv("HV_FB_TILES");
        off = (v && v[0] == '0' && !v[1]);
    }
    return off;
}

/* Reconfigure the tile tracker to the current geometry; caller holds mu. */
static void tiles_reconfigure(HvFbDisplay *fb) {
    if (fb->tiles) {
        if (hv_fb_tiles_width(fb->tiles) == fb->width &&
            hv_fb_tiles_height(fb->tiles) == fb->height &&
            hv_fb_tiles_stride(fb->tiles) == fb->stride) {
            hv_fb_tiles_reset(fb->tiles);
            return;
        }
        hv_fb_tiles_destroy(fb->tiles);
        fb->tiles = NULL;
    }
    fb->tiles = hv_fb_tiles_create(fb->width, fb->height, fb->stride, 0);
}

static void on_ramfb_write(void *opaque, const uint8_t *data, uint32_t len) {
    HvFbDisplay *fb = opaque;
    if (len < 28) return;

    uint64_t addr = be64(data + 0);
    uint32_t fourcc = be32(data + 8);
    uint32_t width = be32(data + 16);
    uint32_t height = be32(data + 20);
    uint32_t stride = be32(data + 24);

    if (width < 64 || width > 8192 || height < 64 || height > 8192) return;
    if (stride == 0) stride = width * 4;
    if (stride < width * 2 || stride > 65536) return;

    uint64_t total_bytes = (uint64_t)stride * (height - 1) + (uint64_t)width * 4;
    void *host_ptr = hv_phys_ptr(fb->m, addr, total_bytes);
    if (!host_ptr) {
        fprintf(stderr, "winvm: ramfb ignored invalid PA 0x%llx (%ux%u stride %u)\n",
                (unsigned long long)addr, width, height, stride);
        return;
    }

    pthread_mutex_lock(&fb->mu);
    fb->fb_pa = addr;
    fb->fb_host = (const uint8_t *)host_ptr;
    fb->width = width;
    fb->height = height;
    fb->stride = stride;
    fb->fourcc = fourcc;
    fb->active = 1;
    tiles_reconfigure(fb);
    pthread_mutex_unlock(&fb->mu);

    fprintf(stderr, "winvm: ramfb configured %ux%u stride=%u fourcc=0x%08x at PA 0x%llx\n",
            width, height, stride, fourcc, (unsigned long long)addr);
}

HvFbDisplay *hv_fb_display_create(HvMachine *m, HvFwCfg *fw_cfg) {
    HvFbDisplay *fb = calloc(1, sizeof *fb);
    fb->m = m;
    pthread_mutex_init(&fb->mu, NULL);
    if (fw_cfg) {
        hv_fw_cfg_add_writable_file(fw_cfg, "etc/ramfb", 28, on_ramfb_write, fb);
    }
    return fb;
}

int hv_fb_display_get_frame(HvFbDisplay *fb, const uint8_t **pixels, uint32_t *w, uint32_t *h, uint32_t *stride) {
    if (!fb) return -1;
    pthread_mutex_lock(&fb->mu);
    if (!fb->active || !fb->fb_host || !fb->width || !fb->height) {
        pthread_mutex_unlock(&fb->mu);
        return -1;
    }
    *pixels = fb->fb_host;
    *w = fb->width;
    *h = fb->height;
    *stride = fb->stride;
    pthread_mutex_unlock(&fb->mu);
    return 0;
}

int hv_fb_display_dirty(HvFbDisplay *fb, HvFbRect *rects, int max, int *full) {
    if (!fb || !rects || max <= 0) return -1;
    pthread_mutex_lock(&fb->mu);
    if (!fb->active || !fb->fb_host || !fb->width || !fb->height) {
        pthread_mutex_unlock(&fb->mu);
        return -1;
    }
    if (tiles_disabled()) {
        rects[0].x = 0;
        rects[0].y = 0;
        rects[0].w = fb->width;
        rects[0].h = fb->height;
        if (full) *full = 1;
        pthread_mutex_unlock(&fb->mu);
        return 1;
    }
    tiles_reconfigure(fb);
    if (!fb->tiles) {
        pthread_mutex_unlock(&fb->mu);
        return -1;
    }
    int n = 0, f = 0;
    if (hv_fb_tiles_scan(fb->tiles, fb->fb_host, rects, max, &n, &f) < 0) {
        pthread_mutex_unlock(&fb->mu);
        return -1;
    }
    if (full) *full = f;
    pthread_mutex_unlock(&fb->mu);
    return n;
}

void hv_fb_display_bind_host(HvFbDisplay *fb, const uint8_t *host, uint32_t w, uint32_t h,
                             uint32_t stride, uint32_t fourcc) {
    if (!fb || !host || !w || !h || stride < w * 4) return;
    pthread_mutex_lock(&fb->mu);
    fb->fb_pa = 0;
    fb->fb_host = host;
    fb->width = w;
    fb->height = h;
    fb->stride = stride;
    fb->fourcc = fourcc;
    fb->active = 1;
    tiles_reconfigure(fb);
    pthread_mutex_unlock(&fb->mu);
}

void hv_fb_display_geometry(HvFbDisplay *fb, uint32_t *w, uint32_t *h) {
    if (!fb) { *w = 1280; *h = 720; return; }
    pthread_mutex_lock(&fb->mu);
    if (fb->active && fb->width && fb->height) {
        *w = fb->width;
        *h = fb->height;
    } else {
        *w = 1280;
        *h = 720;
    }
    pthread_mutex_unlock(&fb->mu);
}

void hv_fb_display_get_tile_stats(HvFbDisplay *fb, HvFbTileStats *out) {    if (!out) return;
    memset(out, 0, sizeof *out);
    if (!fb) return;
    pthread_mutex_lock(&fb->mu);
    if (fb->tiles) hv_fb_tiles_get_stats(fb->tiles, out);
    pthread_mutex_unlock(&fb->mu);
}
