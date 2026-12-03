/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "fb_tiles.h"

#include <stdlib.h>
#include <string.h>

#define TILE_DEFAULT_PX      64u
#define TILE_DEFAULT_KEYFRAME 60u
#define TILE_SAMPLES         8u
#define HASH_MIX             0x9e3779b97f4a7c15ull

typedef struct HvFbRun {
    uint32_t x0, x1;
} HvFbRun;

struct HvFbTiles {
    uint32_t width;
    uint32_t height;
    uint32_t stride;
    uint32_t tile_px;
    uint32_t cols;
    uint32_t rows;
    uint32_t ntiles;
    uint32_t keyframe_period;
    uint32_t frame_no;
    int reset_pending;
    int degraded;

    uint64_t *hashes;
    uint8_t  *dirty;

    HvFbRun *runs;      /* rows * (cols + 1) horizontal runs, per tile row */
    uint32_t *run_n;

    HvFbTileStats stats;
};

static uint32_t clamp_u32(uint32_t v, uint32_t lo, uint32_t hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static uint64_t hash_tile(const uint8_t *px, uint32_t stride,
                          uint32_t x0, uint32_t y0, uint32_t x1, uint32_t y1,
                          uint32_t tile_id) {
    /*
     * Eight horizontal bands per tile; one qword per band, x alternating between
     * 20% and 80% of the tile width. An 8x16 glyph cell dropped at a random
     * offset inside a 64px tile spans ~2 bands, so it is missed only when every
     * sampled band row falls outside it: under an independent-row model the
     * per-tile miss odds are roughly (1 - 16/64)^8 ~= 10% (estimate, not a
     * proof); the 60-frame keyframe bounds any residual miss to ~1 second.
     */
    const uint32_t tw = x1 - x0;
    const uint32_t th = y1 - y0;
    uint64_t h = ((uint64_t)tile_id << 32) ^ ((uint64_t)x0 << 16) ^ y0;

    for (uint32_t b = 0; b < TILE_SAMPLES; b++) {
        uint32_t sy = y0 + (th * (2u * b + 1u)) / (2u * TILE_SAMPLES);
        uint32_t fx = (b & 1u) ? 80u : 20u;
        uint32_t sx = x0 + (tw * fx) / 100u;
        if (sx + 2u > x1) sx = x1 > 2u ? x1 - 2u : x0;
        /* Keep the 8-byte qword read inside the row stride. */
        if ((uint64_t)sx * 4u + 8u > stride) {
            sx = stride >= 8u ? (stride - 8u) / 4u : 0u;
        }
        if (sy >= y1) sy = y1 > 0u ? y1 - 1u : 0u;
        uint64_t q = 0;
        memcpy(&q, px + (size_t)sy * stride + (size_t)sx * 4u, 8);
        h = (h ^ q) * HASH_MIX;
    }
    return h ? h : 1u;
}

HvFbTiles *hv_fb_tiles_create(uint32_t width, uint32_t height, uint32_t stride,
                              uint32_t tile_px) {
    if (!width || !height) return NULL;

    HvFbTiles *t = calloc(1, sizeof *t);
    if (!t) return NULL;

    t->width = width;
    t->height = height;
    t->stride = stride;
    t->tile_px = tile_px ? tile_px : TILE_DEFAULT_PX;
    t->keyframe_period = TILE_DEFAULT_KEYFRAME;
    t->frame_no = 0;
    t->reset_pending = 1;

    /*
     * Unsupported geometry degrades to whole-frame upload: a stride narrower
     * than width*4 cannot hold packed BGRX rows, and a zero tile parameter
     * disables tiling entirely.
     */
    t->degraded = (stride < width * 4u) || (tile_px == 0u);

    if (!t->degraded) {
        t->cols = (width + t->tile_px - 1u) / t->tile_px;
        t->rows = (height + t->tile_px - 1u) / t->tile_px;
        t->ntiles = t->cols * t->rows;

        t->hashes = calloc(t->ntiles, sizeof *t->hashes);
        t->dirty  = calloc(t->ntiles, sizeof *t->dirty);
        t->runs   = calloc((size_t)t->rows * (t->cols + 1u), sizeof *t->runs);
        t->run_n  = calloc(t->rows, sizeof *t->run_n);
        if (!t->hashes || !t->dirty || !t->runs || !t->run_n) {
            hv_fb_tiles_destroy(t);
            return NULL;
        }
    } else {
        t->cols = 1;
        t->rows = 1;
        t->ntiles = 1;
    }

    t->stats.tiles = t->ntiles;
    t->stats.bytes_frame = (uint64_t)width * 4u * height;
    return t;
}

void hv_fb_tiles_destroy(HvFbTiles *t) {
    if (!t) return;
    free(t->hashes);
    free(t->dirty);
    free(t->runs);
    free(t->run_n);
    free(t);
}

void hv_fb_tiles_reset(HvFbTiles *t) {
    if (!t) return;
    t->reset_pending = 1;
}

void hv_fb_tiles_set_keyframe_period(HvFbTiles *t, uint32_t frames) {
    if (!t) return;
    t->keyframe_period = frames ? frames : TILE_DEFAULT_KEYFRAME;
}

static void tile_bounds(const HvFbTiles *t, uint32_t tile,
                        uint32_t *x0, uint32_t *y0, uint32_t *x1, uint32_t *y1) {
    uint32_t c = tile % t->cols;
    uint32_t r = tile / t->cols;
    *x0 = c * t->tile_px;
    *y0 = r * t->tile_px;
    *x1 = clamp_u32((c + 1u) * t->tile_px, *x0, t->width);
    *y1 = clamp_u32((r + 1u) * t->tile_px, *y0, t->height);
}

int hv_fb_tiles_scan(HvFbTiles *t, const uint8_t *px, HvFbRect *rects, int max,
                      int *out_rects, int *out_full) {
    if (!t || !px || !rects || !out_rects || max <= 0) return -1;
    *out_rects = 0;
    if (out_full) *out_full = 0;

    t->stats.frames++;

    const int full = t->degraded || t->reset_pending ||
                     (t->frame_no % t->keyframe_period == 0u);
    if (out_full && full) *out_full = 1;

    if (t->degraded) {
        /* Unsupported geometry: emit a single whole-frame rectangle. */
        t->stats.full_frames++;
        t->stats.dirty_tiles++;
        t->stats.rects++;
        t->stats.bytes_uploaded += t->stats.bytes_frame;
        if (out_full) *out_full = 1;
        rects[0].x = 0;
        rects[0].y = 0;
        rects[0].w = t->width;
        rects[0].h = t->height;
        *out_rects = 1;
        t->frame_no++;
        t->reset_pending = 0;
        return 1;
    }

    /* Hash every tile, mark dirty on mismatch (or on a forced full frame). */
    uint32_t dirty_count = 0;
    for (uint32_t i = 0; i < t->ntiles; i++) {
        uint32_t x0, y0, x1, y1;
        tile_bounds(t, i, &x0, &y0, &x1, &y1);
        uint64_t h = hash_tile(px, t->stride, x0, y0, x1, y1, i);
        int dirty = full || t->hashes[i] != h;
        t->hashes[i] = h;
        t->dirty[i] = (uint8_t)dirty;
        if (dirty) dirty_count++;
    }

    if (full) {
        t->stats.full_frames++;
    }
    t->stats.dirty_tiles += dirty_count;

    /* Pass 1: merge consecutive dirty tiles in each tile row into horizontal runs. */
    for (uint32_t r = 0; r < t->rows; r++) {
        uint32_t n = 0;
        uint32_t c = 0;
        while (c < t->cols) {
            if (!t->dirty[r * t->cols + c]) { c++; continue; }
            uint32_t c0 = c;
            while (c + 1 < t->cols && t->dirty[r * t->cols + c + 1u]) c++;
            t->runs[r * (t->cols + 1u) + n].x0 = c0 * t->tile_px;
            t->runs[r * (t->cols + 1u) + n].x1 =
                clamp_u32((c + 1u) * t->tile_px, 0u, t->width);
            n++;
            c++;
        }
        t->run_n[r] = n;
    }

    /* Pass 2: merge adjacent rows whose horizontal run shares an identical x0/x1. */
    HvFbRect out[64];
    int nout = 0;
    /* Open rectangles carried from the previous row: index aligned to previous run. */
    uint32_t open_x0[64], open_x1[64];
    uint32_t open_y0[64];
    int open_n = 0;

    for (uint32_t r = 0; r < t->rows; r++) {
        const uint32_t y0 = r * t->tile_px;
        const uint32_t y1 = clamp_u32((r + 1u) * t->tile_px, 0u, t->height);
        int matched[64] = { 0 };
        HvFbRun *row = &t->runs[r * (t->cols + 1u)];

        for (uint32_t k = 0; k < t->run_n[r]; k++) {
            int found = -1;
            for (int o = 0; o < open_n; o++) {
                if (!matched[o] && open_x0[o] == row[k].x0 && open_x1[o] == row[k].x1) {
                    found = o;
                    break;
                }
            }
            if (found >= 0) {
                matched[found] = 1;
                /* y0 preserved; the rectangle's bottom advances with each matched row. */
            } else {
                if (open_n < 64) {
                    open_x0[open_n] = row[k].x0;
                    open_x1[open_n] = row[k].x1;
                    open_y0[open_n] = y0;
                    open_n++;
                    matched[open_n - 1] = 1;
                }
            }
        }

        /* Flush open slots that did not match this row. */
        int new_open = 0;
        for (int o = 0; o < open_n; o++) {
            if (matched[o]) {
                /* Keep open; remember this row as its current bottom. */
                open_x0[new_open] = open_x0[o];
                open_x1[new_open] = open_x1[o];
                open_y0[new_open] = open_y0[o];
                new_open++;
            } else {
                if (nout < 64) {
                    out[nout].x = open_x0[o];
                    out[nout].y = open_y0[o];
                    out[nout].w = open_x1[o] - open_x0[o];
                    out[nout].h = y0 - open_y0[o];
                    nout++;
                }
            }
        }
        open_n = new_open;
        /* Remember the bottom row of each still-open rectangle. */
        /* (Stored implicitly: next flush compares against the next row's y0.) */
        (void)y1;
    }

    /* Flush remaining open rectangles against the frame bottom. */
    for (int o = 0; o < open_n; o++) {
        if (nout < 64) {
            out[nout].x = open_x0[o];
            out[nout].y = open_y0[o];
            out[nout].w = open_x1[o] - open_x0[o];
            out[nout].h = t->height - open_y0[o];
            nout++;
        }
    }

    /* Overflow safety: collapse to a full-frame rectangle rather than drop tiles. */
    if (nout > max || nout == 0) {
        if (dirty_count > 0) {
            out[0].x = 0;
            out[0].y = 0;
            out[0].w = t->width;
            out[0].h = t->height;
            nout = 1;
            if (out_full) *out_full = 1;
            t->stats.full_frames++;
        } else {
            nout = 0;
        }
    }

    int copy = nout < max ? nout : max;
    for (int i = 0; i < copy; i++) rects[i] = out[i];

    t->stats.rects += copy;
    if (full) {
        t->stats.bytes_uploaded += t->stats.bytes_frame;
    } else {
        for (int i = 0; i < copy; i++) {
            t->stats.bytes_uploaded += (uint64_t)out[i].w * 4u * out[i].h;
        }
    }

    *out_rects = copy;
    t->frame_no++;
    t->reset_pending = 0;
    return (int)dirty_count;
}

void hv_fb_tiles_get_stats(const HvFbTiles *t, HvFbTileStats *out) {
    if (!t || !out) return;
    *out = t->stats;
}

uint32_t hv_fb_tiles_width(const HvFbTiles *t)  { return t ? t->width : 0u; }
uint32_t hv_fb_tiles_height(const HvFbTiles *t) { return t ? t->height : 0u; }
uint32_t hv_fb_tiles_stride(const HvFbTiles *t) { return t ? t->stride : 0u; }
