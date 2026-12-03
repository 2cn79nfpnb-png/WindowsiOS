/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "iocache.h"

#include <stdlib.h>
#include <string.h>

typedef struct {
    uint64_t off;     /* block base offset, multiple of block_bytes; UINT64_MAX when free */
    int valid;
    int dirty;
    uint64_t tick;    /* LRU stamp, last access */
    uint8_t *data;
} Slot;

struct Iocache {
    uint32_t slots;
    uint32_t block;
    iocache_rd_fn rd;
    iocache_wr_fn wr;
    void *opaque;
    Slot *s;
    uint64_t now;
    IocacheStats st;
};

static int slot_find(Iocache *c, uint64_t base) {
    for (uint32_t i = 0; i < c->slots; i++)
        if (c->s[i].valid && c->s[i].off == base) return (int)i;
    return -1;
}

/* Pick a victim: LRU resident slot, falling back to a free slot. Writes a
   dirty victim back first. Returns the slot index, or -1 on backend error. */
static int evict_lru(Iocache *c) {
    int victim = -1;
    uint64_t min_tick = 0;
    int free_slot = -1;

    for (uint32_t i = 0; i < c->slots; i++) {
        if (!c->s[i].valid) {
            if (free_slot < 0) free_slot = (int)i;
            continue;
        }
        if (victim < 0 || c->s[i].tick < min_tick) {
            victim = (int)i;
            min_tick = c->s[i].tick;
        }
    }
    /* Prefer an empty slot; only evict a resident block when the table is full. */
    if (free_slot >= 0) return free_slot;

    Slot *v = &c->s[victim];
    if (v->dirty) {
        if (!c->wr || c->wr(c->opaque, v->off, v->data, c->block) != 0) return -1;
        c->st.dirty_evicts++;
        c->st.written_bytes += c->block;
        v->dirty = 0;
    }
    v->valid = 0;
    v->off = UINT64_MAX;
    c->st.evicts++;
    return victim;
}

/* Return a resident slot for block `base`, filling it from the backend on a
   miss. *hit is set to 1 when the block was already resident. */
static int acquire(Iocache *c, uint64_t base, int *hit) {
    int idx = slot_find(c, base);
    if (idx >= 0) {
        *hit = 1;
        return idx;
    }
    *hit = 0;

    idx = evict_lru(c);
    if (idx < 0) return -1;
    if (!c->rd) return -1;

    Slot *v = &c->s[idx];
    if (!v->data) {
        v->data = (uint8_t *)malloc(c->block);
        if (!v->data) return -1;
    }
    if (c->rd(c->opaque, base, v->data, c->block) != 0) return -1;
    v->off = base;
    v->valid = 1;
    v->dirty = 0;
    c->st.read_fills++;
    return idx;
}

Iocache *iocache_create(uint32_t slots, uint32_t block_bytes,
                        iocache_rd_fn rd, iocache_wr_fn wr, void *opaque) {
    if (slots == 0 || block_bytes == 0) return NULL;
    Iocache *c = (Iocache *)calloc(1, sizeof *c);
    if (!c) return NULL;
    c->slots = slots;
    c->block = block_bytes;
    c->rd = rd;
    c->wr = wr;
    c->opaque = opaque;
    c->s = (Slot *)calloc(slots, sizeof(Slot));
    if (!c->s) { free(c); return NULL; }
    for (uint32_t i = 0; i < slots; i++) c->s[i].off = UINT64_MAX;
    return c;
}

void iocache_destroy(Iocache *c) {
    if (!c) return;
    iocache_flush_all(c);
    for (uint32_t i = 0; i < c->slots; i++) free(c->s[i].data);
    free(c->s);
    free(c);
}

int iocache_flush_all(Iocache *c) {
    if (!c) return -1;

    /* Collect dirty blocks, then write them back in ascending offset order:
       the random small writes buffered during operation become one sequential
       flush run. */
    int *dirty = (int *)malloc(c->slots * sizeof *dirty);
    if (!dirty) return -1;
    uint32_t n = 0;
    for (uint32_t i = 0; i < c->slots; i++)
        if (c->s[i].valid && c->s[i].dirty) dirty[n++] = (int)i;

    for (uint32_t i = 1; i < n; i++) {
        int key = dirty[i];
        uint64_t key_off = c->s[key].off;
        uint32_t j = i;
        while (j > 0 && c->s[dirty[j - 1]].off > key_off) {
            dirty[j] = dirty[j - 1];
            j--;
        }
        dirty[j] = key;
    }

    int rc = 0;
    for (uint32_t k = 0; k < n; k++) {
        Slot *v = &c->s[dirty[k]];
        if (!c->wr || c->wr(c->opaque, v->off, v->data, c->block) != 0) {
            rc = -1;
            break;
        }
        c->st.flushed_bytes += c->block;
        v->dirty = 0;
    }
    free(dirty);
    return rc;
}

int iocache_invalidate(Iocache *c, uint64_t off, uint64_t len) {
    if (!c) return -1;
    if (len == 0) return 0;
    uint64_t end = off + len;
    int rc = 0;

    for (uint32_t i = 0; i < c->slots; i++) {
        Slot *v = &c->s[i];
        if (!v->valid) continue;
        uint64_t vend = v->off + c->block;
        if (vend <= off || v->off >= end) continue; /* no overlap */

        if (v->dirty) {
            if (!c->wr || c->wr(c->opaque, v->off, v->data, c->block) != 0) {
                rc = -1;
                continue;
            }
            c->st.dirty_evicts++;
            c->st.written_bytes += c->block;
            v->dirty = 0;
        }
        v->valid = 0;
        v->off = UINT64_MAX;
        c->st.evicts++;
    }
    return rc;
}

int iocache_read(Iocache *c, uint64_t off, void *buf, uint64_t len) {
    if (!c || !buf || len == 0) return len == 0 ? 0 : -1;
    c->st.reads++;

    uint64_t pos = off;
    uint64_t end = off + len;
    uint8_t *p = (uint8_t *)buf;

    while (pos < end) {
        uint64_t base = (pos / c->block) * c->block;
        uint64_t next = base + c->block;
        uint64_t slice = end < next ? end - pos : next - pos;

        int hit = 0;
        int idx = acquire(c, base, &hit);
        if (idx < 0) return -1;
        if (hit) c->st.read_hits++;

        memcpy(p, c->s[idx].data + (pos - base), slice);
        c->s[idx].tick = ++c->now;
        p += slice;
        pos += slice;
    }
    return 0;
}

int iocache_write(Iocache *c, uint64_t off, const void *buf, uint64_t len) {
    if (!c || !buf || len == 0) return len == 0 ? 0 : -1;
    c->st.writes++;

    uint64_t pos = off;
    uint64_t end = off + len;
    const uint8_t *p = (const uint8_t *)buf;

    while (pos < end) {
        uint64_t base = (pos / c->block) * c->block;
        uint64_t next = base + c->block;
        uint64_t slice = end < next ? end - pos : next - pos;
        int full_block = (slice == c->block && pos == base);

        int idx = slot_find(c, base);
        if (idx < 0) {
            idx = evict_lru(c);
            if (idx < 0) return -1;
            Slot *v = &c->s[idx];
            if (!v->data) {
                v->data = (uint8_t *)malloc(c->block);
                if (!v->data) return -1;
            }
            if (!full_block) {
                /* Read-modify-write: pull the rest of the block from the
                   backend before overwriting the touched slice. */
                if (!c->rd || c->rd(c->opaque, base, v->data, c->block) != 0) return -1;
                c->st.rmw_fills++;
            }
            v->off = base;
            v->valid = 1;
        } else {
            c->st.write_hits++;
            if (c->s[idx].dirty) c->st.coalesced++;
        }

        Slot *v = &c->s[idx];
        memcpy(v->data + (pos - base), p, slice);
        v->dirty = 1;
        v->tick = ++c->now;
        p += slice;
        pos += slice;
    }
    return 0;
}

void iocache_stats(Iocache *c, IocacheStats *out) {
    if (!c || !out) return;
    *out = c->st;
}
