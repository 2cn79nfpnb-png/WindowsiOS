/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef HENGEVM_IOCACHE_H
#define HENGEVM_IOCACHE_H

#include <stdint.h>

/*
 * Fixed-block write-back + read cache sitting between the guest block layer
 * and the raw host file. Pure host logic: no machine.h, no Darwin headers,
 * only <stdint.h>/<string.h>/<stdlib.h> are allowed in the .c file.
 *
 * Semantics:
 *  - Writes are buffered in dirty blocks and hit the backend through wr_cb
 *    only when a block is evicted, flushed, or destroyed. A block modified N
 *    times in place goes to the backend once: this is write coalescing.
 *  - Partial-block writes are read-modify-write: the block is first filled
 *    from the backend (rmw_fills), then the touched slice is overwritten.
 *    This RMW cost shows up in read_fills/rmw_fills.
 *  - read() fills a whole resident-missing block from the backend even when
 *    only a few bytes are requested (read amplification); cross-block reads
 *    are split per block.
 *  * A dirty block is never silently dropped: eviction, flush_all, and
 *    invalidate all write it back first.
 */

#define IOCACHE_DEFAULT_BLOCK 65536u /* 64 KiB per block */
#define IOCACHE_DEFAULT_SLOTS 24u   /* 24 blocks ~= 1.5 MiB resident */

/* Backend transport. Offsets are relative to whatever the opaque context
   maps (the HvDisk adds its own image offset inside the callback).
   Return 0 on success, -1 on I/O error. */
typedef int (*iocache_rd_fn)(void *opaque, uint64_t off, void *buf, uint64_t len);
typedef int (*iocache_wr_fn)(void *opaque, uint64_t off, const void *buf, uint64_t len);

typedef struct {
    uint64_t reads;         /* iocache_read() calls entered */
    uint64_t read_hits;     /* block accesses served from a resident block */
    uint64_t read_fills;   /* blocks filled from the backend on a read */
    uint64_t writes;        /* iocache_write() calls entered */
    uint64_t write_hits;    /* block accesses that landed on a resident block */
    uint64_t rmw_fills;     /* blocks filled from the backend before a partial-block write */
    uint64_t evicts;        /* resident blocks evicted (dirty or clean) */
    uint64_t dirty_evicts;  /* evictions that wrote a dirty block back to the backend */
    uint64_t written_bytes; /* payload bytes sent to wr_cb on eviction/coalesced paths */
    uint64_t flushed_bytes; /* payload bytes sent to wr_cb by flush_all() */
    uint64_t coalesced;     /* writes absorbed by a block already dirty resident (backend write avoided) */
} IocacheStats;

typedef struct Iocache Iocache;

/* Allocate `slots` blocks of `block_bytes` each. rd/wr may be NULL only if
   the cache never reads/writes the backend; normally both are required.
   Returns NULL on allocation failure or bad arguments. */
Iocache *iocache_create(uint32_t slots, uint32_t block_bytes,
                        iocache_rd_fn rd, iocache_wr_fn wr, void *opaque);

/* Flushes any dirty blocks, frees all buffers. Never returns an error that
   the caller can act on; backend write failures are counted but not raised
   here (the close path still closes the fd). */
void iocache_destroy(Iocache *c);

/* Write every dirty block back to the backend, ordered by block offset so a
   run of random small writes becomes one sequential flush. Clears dirty flags
   on success. Returns 0, or -1 if any backend write failed. */
int iocache_flush_all(Iocache *c);

/* Drop every block intersecting [off, off+len). Dirty blocks in the range are
   written back first (consistency hook for TRIM / Dataset Management and for
   flush boundaries). Returns 0, or -1 if a write-back failed. */
int iocache_invalidate(Iocache *c, uint64_t off, uint64_t len);

/* Read len bytes at off. Splits across blocks; fills missing blocks from the
   backend. Returns 0, or -1 on a backend read failure / bad arguments. */
int iocache_read(Iocache *c, uint64_t off, void *buf, uint64_t len);

/* Write len bytes at off. Full aligned block writes overwrite in place;
   partial blocks go through read-modify-write. Returns 0, or -1 on a backend
   failure / bad arguments. */
int iocache_write(Iocache *c, uint64_t off, const void *buf, uint64_t len);

/* Copy the current counters into `out`. */
void iocache_stats(Iocache *c, IocacheStats *out);

#endif
