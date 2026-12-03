/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef WINVM_FB_TILES_H
#define WINVM_FB_TILES_H

#include <stdint.h>

/* Axis-aligned dirty rectangle in framebuffer pixel coordinates. */
typedef struct HvFbRect {
    uint32_t x;
    uint32_t y;
    uint32_t w;
    uint32_t h;
} HvFbRect;

/* Cumulative counters exposed to the host diagnostics snapshot. */
typedef struct HvFbTileStats {
    uint64_t frames;         /* scans handed to the tracker */
    uint64_t full_frames;     /* scans forced to a whole-frame upload */
    uint64_t tiles;           /* tiles in the current geometry */
    uint64_t dirty_tiles;     /* cumulative dirty tiles across scans */
    uint64_t rects;           /* cumulative emitted dirty rectangles */
    uint64_t bytes_uploaded;  /* cumulative pixel bytes covered by emitted rects */
    uint64_t bytes_frame;     /* pixel bytes in one full frame (width*4*height) */
} HvFbTileStats;

typedef struct HvFbTiles HvFbTiles;

/*
 * Create a tile dirty-region tracker for a 32-bit-per-pixel linear framebuffer.
 * tile_px == 0 selects the default tile size; unsupported geometry (e.g.
 * stride < width*4) degrades to whole-frame dirty on every scan.
 */
HvFbTiles *hv_fb_tiles_create(uint32_t width, uint32_t height, uint32_t stride,
                               uint32_t tile_px);
void hv_fb_tiles_destroy(HvFbTiles *t);

/* Force the next scan to treat the whole frame as dirty (geometry/buffer change). */
void hv_fb_tiles_reset(HvFbTiles *t);

/* Override the forced-full-frame interval; 0 restores the default (120 frames). */
void hv_fb_tiles_set_keyframe_period(HvFbTiles *t, uint32_t frames);

/*
 * Scan `px` and collect dirty rectangles into `rects[0..max)`.
 *
 * Returns the number of dirty tiles on success, or -1 on invalid arguments.
 * *out_rects receives the number of emitted rectangles (0..max); *out_full is
 * set to 1 when the scan was treated as a full frame (first frame, reset,
 * keyframe, unsupported geometry, or rectangle-list overflow).
 */
int hv_fb_tiles_scan(HvFbTiles *t, const uint8_t *px, HvFbRect *rects, int max,
                     int *out_rects, int *out_full);

void hv_fb_tiles_get_stats(const HvFbTiles *t, HvFbTileStats *out);

uint32_t hv_fb_tiles_width(const HvFbTiles *t);
uint32_t hv_fb_tiles_height(const HvFbTiles *t);
uint32_t hv_fb_tiles_stride(const HvFbTiles *t);

#endif
