/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef HENGEVM_CACHE_ACCOUNTING_H
#define HENGEVM_CACHE_ACCOUNTING_H

#include <stddef.h>
#include <stdint.h>

/* What the translation cache really costs. The executable region is only part
   of it: init_rest sizes three tables from the region (blocks, chainable exits,
   their patch sites), each CPU has an indirect-branch cache of its own, and the
   block hash is fixed. On iOS this total competes with the guest's RAM, so the
   region should be chosen against the total, not against itself.

   The sizes here are the same arithmetic init_rest uses (max_blocks =
   region_bytes/160, max_slots = 2*max_blocks); machine.c asserts at compile time
   that the constants still match sizeof(HvBlock) and the per-exit entry. */
#define HV_ACC_BLOCK_BYTES 64u          /* sizeof(HvBlock), asserted in machine.c */
#define HV_ACC_SLOT_BYTES 40u           /* slots(8) + site/stub/cond(4 each) + xa/xpa(8 each) + xchained(4) */
#define HV_ACC_HASH_BUCKETS (1u << 21)  /* HV_BLOCK_HASH */
#define HV_ACC_POINTER_BYTES 8u
#define HV_ACC_IJC_PER_CPU (64u << 20)  /* 16 tables x 4 MB */
#define HV_ACC_UCODE_PER_CPU (2u << 20) /* (1 << 18) * 8 */
#define HV_ACC_CIDCHUNKS_PER_CPU (2u << 20) /* 65536 * 32 */

static inline size_t hv_cache_bytes_for_region(size_t region_bytes, int ncpus) {
    size_t blocks = region_bytes / 160 < 4096 ? 4096 : region_bytes / 160;
    size_t slots = blocks * 2;
    size_t b = region_bytes + blocks * HV_ACC_BLOCK_BYTES + slots * HV_ACC_SLOT_BYTES +
               (size_t)HV_ACC_HASH_BUCKETS * HV_ACC_POINTER_BYTES;
    if (ncpus < 1) ncpus = 1;
    b += (size_t)ncpus * (HV_ACC_IJC_PER_CPU + HV_ACC_UCODE_PER_CPU + HV_ACC_CIDCHUNKS_PER_CPU);
    return b;
}

#endif
