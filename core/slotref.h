/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef HENGEVM_SLOTREF_H
#define HENGEVM_SLOTREF_H

#include <stddef.h>
#include <stdint.h>

/* Where a chained exit's patch sites are, as a 32-bit word index into the JIT
   region instead of a 64-bit host pointer: three arrays of one entry per
   chainable exit (about two per block), so at a 512 MB region the pointers
   alone were ~80 MB that the guest never sees.

   Encoding: (address - base) / 4 + 1, so 0 is "none" and no valid site is 0.
   The region is at most a few hundred MB of code (768 MB / 4 = 192M words), so
   the index fits; hv_sref_fits() is asserted where the region is sized. */
#define HV_SREF_NONE 0u

static inline uint32_t hv_sref_of(const uint32_t *p, const uint32_t *base) {
    if (!p) return HV_SREF_NONE;
    return (uint32_t)(p - base) + 1u;
}

static inline uint32_t *hv_sref_at(uint32_t s, uint32_t *base) {
    return s ? base + (s - 1u) : 0;
}

/* Word distance from b to a, for the two encodings: what a B's imm26 would be
   measured in. Both must be real sites. */
static inline int32_t hv_sref_delta(uint32_t a, uint32_t b) {
    return (int32_t)(a - b);
}

static inline int hv_sref_fits(size_t words) {
    return words < 0xffffffffu;
}

#endif
