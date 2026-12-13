#ifndef WINVM_FB_DISPLAY_H
#define WINVM_FB_DISPLAY_H

#include <pthread.h>
#include <stdint.h>

#include "fb_tiles.h"
#include "fw_cfg.h"
#include "machine.h"
#include "pcie.h"

/* Linear framebuffer display supporting QEMU `ramfb` (etc/ramfb in fw_cfg, used by
   EDK2 ArmVirtQemu GOP -> winload.efi -> Windows 11 BasicDisplay.sys + DWM)
   as well as optional VBE/bochs scanout. Zero MMIO exits per pixel write! */

typedef struct HvFbDisplay {
    HvMachine *m;
    pthread_mutex_t mu;

    /* Active scanout geometry (protected by mu) */
    uint64_t fb_pa;
    const uint8_t *fb_host;
    uint32_t width;
    uint32_t height;
    uint32_t stride;
    uint32_t fourcc; /* DRM fourcc, e.g. XR24 / AR24 (32-bit BGRX) */
    int active;

    /* Dirty-region tile tracker (lazily reconfigured on geometry change) */
    HvFbTiles *tiles;

    /* Metal presenter handle (created lazily by fb_metal.m) */
    void *metal;
} HvFbDisplay;

HvFbDisplay *hv_fb_display_create(HvMachine *m, HvFwCfg *fw_cfg);
/* Thread-safe snapshot of current scanout pointer and dimensions; returns 0 if active, -1 if not yet set. */
int hv_fb_display_get_frame(HvFbDisplay *fb, const uint8_t **pixels, uint32_t *w, uint32_t *h, uint32_t *stride);

/* Bind a host-owned linear buffer (virtio-gpu 2D scanout) as the active
   framebuffer. The buffer stays owned by the caller; the display only reads it. */
void hv_fb_display_bind_host(HvFbDisplay *fb, const uint8_t *host, uint32_t w, uint32_t h,
                             uint32_t stride, uint32_t fourcc);

/* Snapshot the current geometry; defaults to 1280x720 before any scanout exists. */
void hv_fb_display_geometry(HvFbDisplay *fb, uint32_t *w, uint32_t *h);

/*
 * Scan the current framebuffer under `mu` and fill `rects[0..max)` with dirty
 * rectangles. Returns the rectangle count, or -1 when the display is inactive.
 * *full is set to 1 when the whole frame must be re-uploaded (first frame,
 * geometry change, keyframe, or unsupported geometry).
 */
int hv_fb_display_dirty(HvFbDisplay *fb, HvFbRect *rects, int max, int *full);

/* Copy the tile tracker counters; zeroed when no scanout has been configured. */
void hv_fb_display_get_tile_stats(HvFbDisplay *fb, HvFbTileStats *out);

/* Metal layer presentation & PNG screenshot helpers (implemented in devices/fb_metal.m) */
void hv_fb_metal_set_layer(HvFbDisplay *fb, void *ca_metal_layer);
uint64_t hv_fb_metal_frames(HvFbDisplay *fb);
int hv_fb_save_png(HvFbDisplay *fb, const char *path);

#endif
