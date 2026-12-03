/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Host-side x86 Linux test for the fixed-block write-back cache.
   Build: gcc -std=c11 -Wall -Wextra -O2 -Ihost tests/test_iocache.c host/iocache.c -o /tmp/t_iocache && /tmp/t_iocache */
#include "iocache.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#define BLK IOCACHE_DEFAULT_BLOCK

static int failures = 0;
#define CHECK(cond, msg) do { \
    if (cond) { printf("ok   %s\n", msg); } \
    else { printf("FAIL %s\n", msg); failures++; } \
} while (0)

/* ---------- memory backend ---------- */
typedef struct {
    uint8_t *back;      /* what the backend file actually holds */
    uint8_t *model;    /* naive passthrough ground truth */
    uint64_t size;
    uint64_t wr_off[4096];
    uint64_t wr_len[4096];
    int nwr;
    int readonly;
    int wr_fail;
    int rd_fail;
} Mem;

static int mem_rd(void *opaque, uint64_t off, void *buf, uint64_t len) {
    Mem *m = opaque;
    if (m->rd_fail || off + len > m->size) return -1;
    memcpy(buf, m->back + off, len);
    return 0;
}

static int mem_wr(void *opaque, uint64_t off, const void *buf, uint64_t len) {
    Mem *m = opaque;
    if (m->readonly || m->wr_fail) return -1;
    if (off + len > m->size) return -1;
    memcpy(m->back + off, buf, len);
    if (m->nwr < 4096) {
        m->wr_off[m->nwr] = off;
        m->wr_len[m->nwr] = len;
        m->nwr++;
    }
    return 0;
}

static Mem *mem_new(uint64_t size) {
    Mem *m = calloc(1, sizeof *m);
    m->size = size;
    m->back = calloc(1, size);
    m->model = calloc(1, size);
    return m;
}

static void mem_free(Mem *m) {
    free(m->back); free(m->model); free(m);
}

static void model_write(Mem *m, uint64_t off, const void *buf, uint64_t len) {
    memcpy(m->model + off, buf, len);
}

/* ---------- helpers ---------- */
static void fill_pattern(uint8_t *p, uint64_t len, uint8_t seed) {
    for (uint64_t i = 0; i < len; i++) p[i] = (uint8_t)(seed + (i * 31u));
}

static int flush_and_compare(Mem *m, Iocache *c) {
    if (iocache_flush_all(c) != 0) return -1;
    return memcmp(m->back, m->model, m->size) == 0 ? 0 : -1;
}

/* ---------- tests ---------- */
static void test_full_block(void) {
    Mem *m = mem_new(4 * BLK);
    Iocache *c = iocache_create(IOCACHE_DEFAULT_SLOTS, BLK, mem_rd, mem_wr, m);
    uint8_t buf[BLK];
    fill_pattern(buf, BLK, 0x5a);

    CHECK(iocache_write(c, BLK, buf, BLK) == 0, "full-block write returns 0");
    model_write(m, BLK, buf, BLK);

    uint8_t out[BLK];
    CHECK(iocache_read(c, BLK, out, BLK) == 0, "full-block read returns 0");
    CHECK(memcmp(out, buf, BLK) == 0, "full block read back matches written pattern");
    CHECK(flush_and_compare(m, c) == 0, "backend image matches model after flush");

    IocacheStats st; iocache_stats(c, &st);
    CHECK(st.writes == 1 && st.reads == 1, "full-block: writes/reads counters = 1");
    iocache_destroy(c); mem_free(m);
}

static void test_partial_rmw_unaligned(void) {
    Mem *m = mem_new(4 * BLK);
    Iocache *c = iocache_create(IOCACHE_DEFAULT_SLOTS, BLK, mem_rd, mem_wr, m);

    /* 100 bytes at offset 10 inside block 0: untouched bytes must survive RMW. */
    uint8_t small[100]; fill_pattern(small, sizeof small, 0x11);
    CHECK(iocache_write(c, 10, small, sizeof small) == 0, "partial-block write returns 0");
    model_write(m, 10, small, sizeof small);

    uint8_t out[100];
    CHECK(iocache_read(c, 10, out, 100) == 0, "partial-block read returns 0");
    CHECK(memcmp(out, small, 100) == 0, "partial block RMW data matches");

    /* bytes 0..9 and 110..BLK-1 must still be zero (backend was zeroed). */
    uint8_t probe;
    CHECK(iocache_read(c, 0, &probe, 1) == 0 && probe == 0, "RMW preserved untouched head byte");
    CHECK(iocache_read(c, 110, &probe, 1) == 0 && probe == 0, "RMW preserved untouched tail byte");

    /* write crossing a block boundary: 70000 bytes from offset 30000. */
    uint8_t *big = malloc(70000); fill_pattern(big, 70000, 0x77);
    CHECK(iocache_write(c, 30000, big, 70000) == 0, "cross-block write returns 0");
    model_write(m, 30000, big, 70000);

    uint8_t *bout = malloc(70000);
    CHECK(iocache_read(c, 30000, bout, 70000) == 0, "cross-block read returns 0");
    CHECK(memcmp(bout, big, 70000) == 0, "cross-block read matches across boundary");
    free(big); free(bout);

    IocacheStats st; iocache_stats(c, &st);
    CHECK(st.rmw_fills >= 2, "partial writes counted in rmw_fills");
    CHECK(flush_and_compare(m, c) == 0, "backend image matches model after RMW workload");

    iocache_destroy(c); mem_free(m);
}

static void test_cross_block_read(void) {
    Mem *m = mem_new(4 * BLK);
    Iocache *c = iocache_create(IOCACHE_DEFAULT_SLOTS, BLK, mem_rd, mem_wr, m);
    uint8_t buf[BLK];

    for (int b = 0; b < 3; b++) {
        fill_pattern(buf, BLK, (uint8_t)(0x20 + b));
        iocache_write(c, (uint64_t)b * BLK, buf, BLK);
        model_write(m, (uint64_t)b * BLK, buf, BLK);
    }

    /* read an unaligned span that crosses block 1 and block 2. */
    uint64_t off = BLK - 500;
    uint64_t len = BLK + 1000;
    uint8_t *out = malloc(len);
    CHECK(iocache_read(c, off, out, len) == 0, "cross-block read split returns 0");
    CHECK(memcmp(out, m->model + off, len) == 0, "cross-block split read matches model");
    free(out);

    iocache_destroy(c); mem_free(m);
}

static void test_lru_dirty_evict(void) {
    Mem *m = mem_new(4 * BLK);
    Iocache *c = iocache_create(2, BLK, mem_rd, mem_wr, m); /* only 2 slots */
    uint8_t buf[BLK];

    fill_pattern(buf, BLK, 0x0a); iocache_write(c, 0, buf, BLK); model_write(m, 0, buf, BLK);
    fill_pattern(buf, BLK, 0x0b); iocache_write(c, BLK, buf, BLK); model_write(m, BLK, buf, BLK);

    /* third block pushes the LRU (block 0) out; it is dirty, must go back once. */
    fill_pattern(buf, BLK, 0x0c); iocache_write(c, 2 * BLK, buf, BLK); model_write(m, 2 * BLK, buf, BLK);

    IocacheStats st; iocache_stats(c, &st);
    CHECK(st.evicts == 1, "one eviction recorded");
    CHECK(st.dirty_evicts == 1, "evicted dirty block written back once");
    CHECK(st.written_bytes == BLK, "only the evicted block reached the backend");
    CHECK(memcmp(m->back, m->model, BLK) == 0, "evicted block backend copy matches model");

    /* block 1 is still dirty resident: backend must NOT hold it yet. */
    uint8_t zero = 0;
    CHECK(memcmp(m->back + BLK, &zero, 1) == 0, "still-resident dirty block not flushed early");

    CHECK(iocache_flush_all(c) == 0, "flush after eviction returns 0");
    CHECK(memcmp(m->back, m->model, 3 * BLK) == 0, "final backend image matches model");

    iocache_destroy(c); mem_free(m);
}

static void test_coalescing(void) {
    Mem *m = mem_new(2 * BLK);
    Iocache *c = iocache_create(4, BLK, mem_rd, mem_wr, m);
    uint8_t buf[BLK];

    for (int i = 0; i < 16; i++) {
        fill_pattern(buf, BLK, (uint8_t)i);
        CHECK(iocache_write(c, 0, buf, BLK) == 0, "repeated same-block write");
    }
    model_write(m, 0, buf, BLK);

    IocacheStats st; iocache_stats(c, &st);
    CHECK(st.writes == 16, "16 write calls recorded");
    CHECK(st.coalesced == 15, "15 repeats absorbed by the already-dirty resident block");
    CHECK(st.written_bytes == 0 && st.dirty_evicts == 0, "no backend write before flush (coalesced)");

    CHECK(iocache_flush_all(c) == 0, "coalesced workload flush returns 0");
    iocache_stats(c, &st);
    CHECK(st.flushed_bytes == BLK, "flush writes the merged block exactly once");
    CHECK(memcmp(m->back, m->model, BLK) == 0, "merged backend block matches final model");

    iocache_destroy(c); mem_free(m);
}

static void test_flush_order(void) {
    Mem *m = mem_new(8 * BLK);
    Iocache *c = iocache_create(8, BLK, mem_rd, mem_wr, m);
    uint8_t buf[BLK];

    /* dirty blocks written in reverse-ish offset order */
    int order[] = {4, 1, 6, 2, 7, 3};
    for (size_t k = 0; k < sizeof order / sizeof order[0]; k++) {
        fill_pattern(buf, BLK, (uint8_t)order[k]);
        iocache_write(c, (uint64_t)order[k] * BLK, buf, BLK);
        model_write(m, (uint64_t)order[k] * BLK, buf, BLK);
    }
    m->nwr = 0; /* ignore eviction-path writes; slots fit all blocks */

    CHECK(iocache_flush_all(c) == 0, "ordered flush returns 0");
    CHECK(m->nwr == 6, "six dirty blocks flushed");
    int sorted = 1;
    for (int i = 1; i < m->nwr; i++)
        if (m->wr_off[i] < m->wr_off[i - 1]) sorted = 0;
    CHECK(sorted, "flush_all writes back in ascending offset order");
    CHECK(memcmp(m->back, m->model, 8 * BLK) == 0, "ordered flush image matches model");

    iocache_destroy(c); mem_free(m);
}

static void test_invalidate(void) {
    Mem *m = mem_new(4 * BLK);
    Iocache *c = iocache_create(4, BLK, mem_rd, mem_wr, m);
    uint8_t buf[BLK];

    fill_pattern(buf, BLK, 0x31); iocache_write(c, 0, buf, BLK); model_write(m, 0, buf, BLK);
    fill_pattern(buf, BLK, 0x32); iocache_write(c, BLK, buf, BLK); model_write(m, BLK, buf, BLK);

    /* drop block 0; its dirty data must be written back before eviction. */
    CHECK(iocache_invalidate(c, 0, BLK) == 0, "invalidate range returns 0");
    CHECK(memcmp(m->back, m->model, BLK) == 0, "invalidated dirty block flushed to backend");

    /* block 1 still resident and readable with correct data. */
    uint8_t out[BLK];
    CHECK(iocache_read(c, BLK, out, BLK) == 0, "read surviving resident block");
    CHECK(memcmp(out, m->model + BLK, BLK) == 0, "surviving block data intact after invalidate");

    /* re-read invalidated block: must come back from the backend copy. */
    CHECK(iocache_read(c, 0, out, BLK) == 0, "re-read invalidated block from backend");
    CHECK(memcmp(out, m->model, BLK) == 0, "backend copy after invalidate is correct");

    iocache_destroy(c); mem_free(m);
}

static void test_backend_failure_propagates(void) {
    /* A write-back cache buffers dirty data; the HvDisk layer rejects
       read-only writes before the cache sees them. Here we check that a
       failing backend surfaces on the paths that actually touch it: dirty
       eviction, RMW fill, and flush_all. */
    Mem *m = mem_new(4 * BLK);
    Iocache *c = iocache_create(2, BLK, mem_rd, mem_wr, m);
    uint8_t buf[BLK]; memset(buf, 0x42, BLK);

    CHECK(iocache_write(c, 0, buf, BLK) == 0, "buffered write accepted");
    CHECK(iocache_write(c, BLK, buf, BLK) == 0, "buffered write accepted");

    /* Evict a dirty block against a write-failing backend: must report -1. */
    m->wr_fail = 1;
    CHECK(iocache_write(c, 2 * BLK, buf, BLK) != 0, "dirty eviction to failing backend reports error");

    /* RMW fill against a read-failing backend: must report -1. */
    m->wr_fail = 0; m->rd_fail = 1;
    uint8_t small[16] = {0};
    CHECK(iocache_write(c, 3 * BLK, small, 16) != 0, "RMW fill from failing read backend reports error");

    /* flush_all against a write-failing backend: must report -1. */
    m->rd_fail = 0; m->wr_fail = 1;
    CHECK(iocache_flush_all(c) != 0, "flush to failing backend reports error");

    iocache_destroy(c); mem_free(m);
}

static uint64_t rng_state = 1234567890ull;
static uint32_t xrng(void) {
    rng_state ^= rng_state << 13; rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17; return (uint32_t)rng_state;
}

static void test_random_fuzz(void) {
    const uint64_t size = 512 * 1024;
    Mem *m = mem_new(size);
    /* 4 slots under pressure: evictions happen mid-run, exercising dirty
       writeback on the random workload, not just in the dedicated LRU test. */
    Iocache *c = iocache_create(4, BLK, mem_rd, mem_wr, m);

    uint8_t wbuf[65536], rbuf[65536];
    for (int round = 0; round < 2000; round++) {
        int do_write = (xrng() % 100) < 60;
        uint64_t len = 1 + (xrng() % 4096);
        if (xrng() % 20 == 0) len = BLK; /* occasionally a full block */
        uint64_t off = xrng() % (size - len);

        if (do_write) {
            fill_pattern(wbuf, len, (uint8_t)xrng());
            if (iocache_write(c, off, wbuf, len) != 0) { failures++; printf("FAIL fuzz write round %d\n", round); break; }
            model_write(m, off, wbuf, len);
        } else {
            if (iocache_read(c, off, rbuf, len) != 0) { failures++; printf("FAIL fuzz read round %d\n", round); break; }
            if (memcmp(rbuf, m->model + off, len) != 0) {
                failures++; printf("FAIL fuzz data mismatch round %d off %llu len %llu\n",
                                   round, (unsigned long long)off, (unsigned long long)len);
                break;
            }
        }
    }

    CHECK(iocache_flush_all(c) == 0, "fuzz: final flush returns 0");
    CHECK(memcmp(m->back, m->model, size) == 0, "fuzz: backend image byte-identical to passthrough model");

    IocacheStats st; iocache_stats(c, &st);
    printf("     fuzz stats: reads=%llu read_hits=%llu read_fills=%llu writes=%llu "
           "write_hits=%llu rmw_fills=%llu evicts=%llu dirty_evicts=%llu coalesced=%llu\n",
           (unsigned long long)st.reads, (unsigned long long)st.read_hits,
           (unsigned long long)st.read_fills, (unsigned long long)st.writes,
           (unsigned long long)st.write_hits, (unsigned long long)st.rmw_fills,
           (unsigned long long)st.evicts, (unsigned long long)st.dirty_evicts,
           (unsigned long long)st.coalesced);

    iocache_destroy(c); mem_free(m);
}

int main(void) {
    test_full_block();
    test_partial_rmw_unaligned();
    test_cross_block_read();
    test_lru_dirty_evict();
    test_coalescing();
    test_flush_order();
    test_invalidate();
    test_backend_failure_propagates();
    test_random_fuzz();

    if (failures == 0) {
        printf("all iocache tests passed\n");
        return 0;
    }
    printf("%d iocache test(s) failed\n", failures);
    return 1;
}
