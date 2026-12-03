/* SPDX-License-Identifier: GPL-2.0-or-later */
/* The chainable-exit patch sites are stored as 32-bit word indexes into the JIT
   region instead of host pointers (core/slotref.h): three arrays of one entry
   per exit, so this halves ~80 MB at a 512 MB region. The encoding has to be
   exact in both directions or chaining patches the wrong instruction. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "slotref.h"

static int failures;

#define CHECK(cond, ...)                                        \
    do {                                                        \
        if (!(cond)) {                                          \
            printf("FAIL %s:%d: ", __FILE__, __LINE__);          \
            printf(__VA_ARGS__);                                \
            printf("\n");                                       \
            failures++;                                         \
        }                                                       \
    } while (0)

static uint64_t rng_state = 0x9e3779b97f4a7c15ull;
static uint32_t rnd(uint32_t n) {
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return (uint32_t)(rng_state % n);
}

static void test_none(void) {
    static uint32_t region[64];
    CHECK(hv_sref_of(NULL, region) == HV_SREF_NONE, "NULL encodes as NONE");
    CHECK(hv_sref_at(HV_SREF_NONE, region) == NULL, "NONE decodes as NULL");
    /* The first word of the region is 1, never 0: 0 is the empty slot. */
    CHECK(hv_sref_of(region, region) == 1, "first word is 1");
    CHECK(hv_sref_at(1, region) == region, "1 is the first word");
    printf("ok none/first-word\n");
}

static void test_roundtrip(void) {
    enum { WORDS = 1 << 20 }; /* 4 MB of code: a stand-in for a whole region */
    uint32_t *region = calloc(WORDS, sizeof *region);
    if (!region) { printf("FAIL calloc\n"); failures++; return; }
    int bad = 0;
    for (int i = 0; i < 200000; i++) {
        uint32_t at = rnd(WORDS);
        uint32_t s = hv_sref_of(region + at, region);
        if (s == HV_SREF_NONE || hv_sref_at(s, region) != region + at) bad++;
        if (s != at + 1u) bad++;
    }
    CHECK(bad == 0, "%d of 200000 round-trips wrong", bad);
    /* Every offset in the region, not just samples: the last word must fit. */
    CHECK(hv_sref_of(region + WORDS - 1, region) == WORDS, "last word encodes as capacity");
    CHECK(hv_sref_at(WORDS, region) == region + WORDS - 1, "and back");
    free(region);
    printf("ok round-trip (200000 samples + last word)\n");
}

static void test_delta(void) {
    static uint32_t region[4096];
    /* hv_sref_delta is what a B's imm26 measures: (a - b) in words, signed. */
    for (int i = 0; i < 1000; i++) {
        uint32_t a = rnd(4096), b = rnd(4096);
        int32_t d = hv_sref_delta(a + 1u, b + 1u);
        CHECK(d == (int32_t)a - (int32_t)b, "delta a=%u b=%u", a, b);
        /* and a forward branch patched from b to a keeps its sign */
        int64_t off = (int64_t)(region + a) - (int64_t)(region + b);
        CHECK(off / 4 == d, "delta matches pointer difference");
    }
    printf("ok delta\n");
}

static void test_fits(void) {
    CHECK(hv_sref_fits(134217728u), "512 MB of code fits");
    CHECK(hv_sref_fits(201326592u), "768 MB of code fits");
    CHECK(!hv_sref_fits(0xffffffffu), "4G words does not");
    printf("ok capacity guard\n");
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    test_none();
    test_roundtrip();
    test_delta();
    test_fits();
    if (failures) {
        printf("test_slotref: %d failure(s)\n", failures);
        return 1;
    }
    printf("test_slotref: all ok\n");
    return 0;
}
