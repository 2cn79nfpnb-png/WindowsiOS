/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "fb_tiles.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures = 0;

#define CHECK(cond, msg) do { \
    if (cond) { printf("ok  - %s\n", msg); } \
    else { printf("FAIL- %s\n", msg); failures++; } \
} while (0)

static uint8_t *make_fb(uint32_t w, uint32_t h, uint32_t stride, uint32_t seed) {
    uint8_t *fb = calloc(stride, h);
    if (!fb) return NULL;
    for (uint32_t y = 0; y < h; y++) {
        for (uint32_t x = 0; x < w; x++) {
            uint8_t *px = fb + (size_t)y * stride + (size_t)x * 4;
            px[0] = (uint8_t)(seed + x);
            px[1] = (uint8_t)(seed + y);
            px[2] = (uint8_t)(seed ^ 0x55);
            px[3] = 0xff;
        }
    }
    return fb;
}

static void fill_tile(uint8_t *fb, uint32_t stride, uint32_t w, uint32_t h,
                      uint32_t c0, uint32_t c1, uint32_t r0, uint32_t r1,
                      uint32_t tile_px, uint32_t color) {
    uint32_t x0 = c0 * tile_px, x1 = c1 * tile_px;
    uint32_t y0 = r0 * tile_px, y1 = r1 * tile_px;
    if (x1 > w) x1 = w;
    if (y1 > h) y1 = h;
    for (uint32_t y = y0; y < y1; y++) {
        for (uint32_t x = x0; x < x1; x++) {
            uint8_t *px = fb + (size_t)y * stride + (size_t)x * 4;
            px[0] = (uint8_t)color;
            px[1] = (uint8_t)(color >> 8);
            px[2] = (uint8_t)(color >> 16);
            px[3] = 0xff;
        }
    }
}

static void fill_rect(uint8_t *fb, uint32_t stride, uint32_t x, uint32_t y,
                      uint32_t w, uint32_t h, uint32_t color) {
    for (uint32_t yy = y; yy < y + h; yy++) {
        for (uint32_t xx = x; xx < x + w; xx++) {
            uint8_t *px = fb + (size_t)yy * stride + (size_t)xx * 4;
            px[0] = (uint8_t)color;
            px[1] = (uint8_t)(color >> 8);
            px[2] = (uint8_t)(color >> 16);
            px[3] = 0xff;
        }
    }
}

static int rect_contains(const HvFbRect *r, int n, uint32_t x, uint32_t y) {
    for (int i = 0; i < n; i++) {
        if (x >= r[i].x && x < r[i].x + r[i].w &&
            y >= r[i].y && y < r[i].y + r[i].h) return 1;
    }
    return 0;
}

int main(void) {
    const uint32_t W = 192, H = 128, STRIDE = W * 4, TILE = 64;

    /* 1. First frame is forced dirty as one whole-frame rectangle. */
    {
        uint8_t *fb = make_fb(W, H, STRIDE, 1);
        HvFbTiles *t = hv_fb_tiles_create(W, H, STRIDE, TILE);
        HvFbRect rects[64];
        int n = 0, full = 0;
        int dt = hv_fb_tiles_scan(t, fb, rects, 64, &n, &full);
        CHECK(dt > 0 && n == 1 && full == 1, "first scan: one full-frame rect");
        CHECK(rects[0].x == 0 && rects[0].y == 0 &&
              rects[0].w == W && rects[0].h == H, "full-frame rect bounds");

        /* Unchanged second scan: nothing dirty. */
        n = 0; full = 0;
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full);
        CHECK(n == 0 && full == 0, "unchanged frame: zero rects");

        hv_fb_tiles_destroy(t);
        free(fb);
    }

    /* 2. Single tile change: exactly one rect matching that tile's bounds. */
    {
        uint8_t *fb = make_fb(W, H, STRIDE, 2);
        HvFbTiles *t = hv_fb_tiles_create(W, H, STRIDE, TILE);
        HvFbRect rects[64];
        int n = 0, full = 0;
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full); /* baseline */

        fill_tile(fb, STRIDE, W, H, 1, 2, 0, 1, TILE, 0x0a0b0c);
        n = 0; full = 0;
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full);
        CHECK(n == 1, "single tile change: one rect");
        CHECK(rects[0].x == 64 && rects[0].y == 0 &&
              rects[0].w == 64 && rects[0].h == 64, "single tile rect pixel range");
        hv_fb_tiles_destroy(t);
        free(fb);
    }

    /* 2b. An 8x16 glyph cell inside one band of a tile is detected and covered. */
    {
        uint8_t *fb = make_fb(W, H, STRIDE, 21);
        HvFbTiles *t = hv_fb_tiles_create(W, H, STRIDE, TILE);
        HvFbRect rects[64];
        int n = 0, full = 0;
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full); /* baseline */

        /* Tile (row 0, col 1): x0=64, y0=0. Band 1 center row = 12, sample x
           at 80% = 115; place an 8x16 cell over that sample point. */
        fill_rect(fb, STRIDE, 111, 8, 8, 16, 0x13579b);
        n = 0; full = 0;
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full);
        CHECK(n >= 1, "glyph cell: at least one rect emitted");
        CHECK(rect_contains(rects, n, 115, 12), "glyph cell: covered by a dirty rect");
        hv_fb_tiles_destroy(t);
        free(fb);
    }

    /* 3. Two adjacent dirty tiles in one row merge into a horizontal run. */
    {
        uint8_t *fb = make_fb(W, H, STRIDE, 3);
        HvFbTiles *t = hv_fb_tiles_create(W, H, STRIDE, TILE);
        HvFbRect rects[64];
        int n = 0, full = 0;
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full);

        fill_tile(fb, STRIDE, W, H, 0, 2, 0, 1, TILE, 0x112233);
        n = 0; full = 0;
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full);
        CHECK(n == 1, "same-row two tiles: merged into one rect");
        CHECK(rects[0].x == 0 && rects[0].w == 128 &&
              rects[0].y == 0 && rects[0].h == 64, "horizontal run bounds");
        hv_fb_tiles_destroy(t);
        free(fb);
    }

    /* 4. Same x-range dirty tiles in two rows merge vertically. */
    {
        uint8_t *fb = make_fb(W, H, STRIDE, 4);
        HvFbTiles *t = hv_fb_tiles_create(W, H, STRIDE, TILE);
        HvFbRect rects[64];
        int n = 0, full = 0;
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full);

        fill_tile(fb, STRIDE, W, H, 1, 2, 0, 2, TILE, 0x445566);
        n = 0; full = 0;
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full);
        CHECK(n == 1, "same-x two rows: merged vertically");
        CHECK(rects[0].x == 64 && rects[0].w == 64 &&
              rects[0].y == 0 && rects[0].h == 128, "vertical run bounds");
        hv_fb_tiles_destroy(t);
        free(fb);
    }

    /* 5. Forced keyframe: every N frames the whole frame is dirty again. */
    {
        uint8_t *fb = make_fb(W, H, STRIDE, 5);
        HvFbTiles *t = hv_fb_tiles_create(W, H, STRIDE, TILE);
        hv_fb_tiles_set_keyframe_period(t, 3);
        HvFbRect rects[64];
        int n = 0, full = 0;
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full); /* frame 0: full */
        CHECK(full == 1, "keyframe frame 0: full");
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full); /* frame 1: clean */
        CHECK(full == 0 && n == 0, "keyframe frame 1: clean");
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full); /* frame 2: clean */
        CHECK(full == 0 && n == 0, "keyframe frame 2: clean");
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full); /* frame 3: forced */
        CHECK(full == 1 && n == 1, "keyframe frame 3: forced full");
        hv_fb_tiles_destroy(t);
        free(fb);
    }

    /* 6. Padded stride: dirty rectangles never reach the padding columns. */
    {
        const uint32_t PW = 100, PSTRIDE = 128 * 4;
        uint8_t *fb = make_fb(PW, H, PSTRIDE, 6);
        HvFbTiles *t = hv_fb_tiles_create(PW, H, PSTRIDE, TILE);
        HvFbRect rects[64];
        int n = 0, full = 0;
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full);

        fill_tile(fb, PSTRIDE, PW, H, 0, 1, 0, 1, TILE, 0x778899);
        n = 0; full = 0;
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full);
        CHECK(n == 1, "padded stride: one rect");
        CHECK(rects[0].x + rects[0].w <= PW, "padded stride: rect stays inside width");
        CHECK(rects[0].w <= TILE, "padded stride: no padding columns uploaded");
        hv_fb_tiles_destroy(t);
        free(fb);
    }

    /* 7. Degenerate geometry (stride < width*4) degrades to full frame. */
    {
        uint8_t *fb = calloc(W * 2, H);
        HvFbTiles *t = hv_fb_tiles_create(W, H, W * 2, TILE);
        HvFbRect rects[64];
        int n = 0, full = 0;
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full);
        CHECK(n == 1 && full == 1 && rects[0].w == W, "degenerate stride: full frame");
        hv_fb_tiles_destroy(t);
        free(fb);
    }

    /* 8. Fuzz: every mutated tile must be covered by an emitted rectangle. */
    {
        uint8_t *fb = make_fb(W, H, STRIDE, 8);
        HvFbTiles *t = hv_fb_tiles_create(W, H, STRIDE, TILE);
        HvFbRect rects[64];
        int n = 0, full = 0;
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full); /* baseline */

        const uint32_t COLS = W / TILE, ROWS = H / TILE;
        unsigned int rng = 123456789u;
        int covered = 1;
        for (int round = 0; round < 1000; round++) {
            rng = rng * 1103515245u + 12345u;
            uint32_t c0 = rng % COLS;
            uint32_t c1 = c0 + 1 + (rng >> 8) % (COLS - c0);
            rng = rng * 1103515245u + 12345u;
            uint32_t r0 = rng % ROWS;
            uint32_t r1 = r0 + 1 + (rng >> 8) % (ROWS - r0);
            fill_tile(fb, STRIDE, W, H, c0, c1, r0, r1, TILE,
                      (uint32_t)round * 2654435761u);

            n = 0; full = 0;
            hv_fb_tiles_scan(t, fb, rects, 64, &n, &full);
            if (n == 0) { covered = 0; break; }
            for (uint32_t r = r0; r < r1; r++) {
                for (uint32_t c = c0; c < c1; c++) {
                    uint32_t cx = c * TILE + TILE / 2;
                    uint32_t cy = r * TILE + TILE / 2;
                    if (!rect_contains(rects, n, cx, cy)) { covered = 0; }
                }
            }
            if (!covered) break;
        }
        CHECK(covered, "fuzz 1000 rounds: mutated tiles covered by rects");
        hv_fb_tiles_destroy(t);
        free(fb);
    }

    /* 9. Statistics counters are self-consistent. */
    {
        uint8_t *fb = make_fb(W, H, STRIDE, 9);
        HvFbTiles *t = hv_fb_tiles_create(W, H, STRIDE, TILE);
        HvFbRect rects[64];
        int n = 0, full = 0;
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full);
        fill_tile(fb, STRIDE, W, H, 0, 1, 0, 1, TILE, 0xabcdef);
        hv_fb_tiles_scan(t, fb, rects, 64, &n, &full);

        HvFbTileStats st;
        hv_fb_tiles_get_stats(t, &st);
        CHECK(st.frames == 2, "stats: frames counted");
        CHECK(st.full_frames == 1, "stats: one full frame");
        CHECK(st.tiles == (W / TILE) * (H / TILE), "stats: tile count");
        CHECK(st.dirty_tiles >= 1, "stats: dirty tiles accumulated");
        CHECK(st.rects >= 1, "stats: rects accumulated");
        CHECK(st.bytes_frame == (uint64_t)W * 4u * H, "stats: bytes_frame");
        CHECK(st.bytes_uploaded > 0 &&
              st.bytes_uploaded <= st.bytes_frame * 2, "stats: bytes_uploaded sane");
        hv_fb_tiles_destroy(t);
        free(fb);
    }

    if (failures) {
        printf("\n%d check(s) failed\n", failures);
        return 1;
    }
    printf("\nall fb_tiles checks passed\n");
    return 0;
}
