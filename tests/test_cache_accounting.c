/* SPDX-License-Identifier: GPL-2.0-or-later */
/* What a JIT region really costs (core/cache_accounting.h). The iOS side picks
   the region from a memory budget; the region is only ~70-80% of the total, so
   sizing it against itself overcommits RAM by ~0.3-0.5 GB at the 512 MB tier. */
#include <stdio.h>

#include "cache_accounting.h"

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

static const size_t mb = 1u << 20;

static void test_components(void) {
    /* 512 MB region, 2 CPUs: one block per 160 bytes of code at 64 B (0.4R),
       two exits per block at 40 B (0.5R), a fixed 16 MB block hash, and 68 MB of
       per-CPU branch caches. */
    size_t r = 512 * mb;
    size_t blocks = r / 160;
    size_t want = r + blocks * 64 + blocks * 2 * 40 + 16 * mb + 2 * (68 * mb);
    size_t got = hv_cache_bytes_for_region(r, 2);
    CHECK(got + 4096 > want && got <= want, "512 MB / 2 cpu: got %zu want ~%zu", got, want);
    printf("ok components: 512 MB region, 2 cpu -> %.0f MB total\n", (double)got / (double)mb);
}

static void test_monotonic(void) {
    size_t sizes[] = {64, 128, 256, 384, 512, 640, 768, 1024};
    size_t prev = 0;
    for (unsigned i = 0; i < sizeof sizes / sizeof sizes[0]; i++) {
        size_t v = hv_cache_bytes_for_region(sizes[i] * mb, 2);
        CHECK(v > prev, "monotonic at %zu MB", sizes[i]);
        CHECK(v > sizes[i] * mb, "always more than the region");
        CHECK(v < 6 * sizes[i] * mb, "overhead under 6x at %zu MB", sizes[i]);
        if (sizes[i] >= 256) CHECK(v < 4 * sizes[i] * mb, "overhead under 4x at %zu MB", sizes[i]);
        if (sizes[i] >= 512) CHECK(v < 3 * sizes[i] * mb, "overhead under 3x at %zu MB", sizes[i]);
        prev = v;
    }
    printf("ok monotonic 64..1024 MB\n");
}

static void test_cpu_cost(void) {
    size_t r = 512 * mb;
    size_t a = hv_cache_bytes_for_region(r, 1);
    size_t b = hv_cache_bytes_for_region(r, 4);
    CHECK(b - a == 3 * (68 * mb), "each CPU adds 68 MB of branch caches, got %zu", (b - a) / mb);
    /* 0 is treated as 1: a machine always has CPU 0. */
    CHECK(hv_cache_bytes_for_region(r, 0) == a, "ncpus 0 == 1");
    printf("ok per-cpu cost: %.0f MB each\n", (double)(b - a) / 3.0 / (double)mb);
}

static void test_tiny(void) {
    /* Below the 4096-entry floor the tables stop shrinking, so the fixed part
       dominates: the function must still be sane (used by the 256 MB fallback). */
    size_t v = hv_cache_bytes_for_region(256 * mb, 2);
    CHECK(v > 256 * mb, "256 MB tier still costs more than the region");
    printf("ok tiny tier\n");
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    test_components();
    test_monotonic();
    test_cpu_cost();
    test_tiny();
    /* The table the docs quote: total cost per tier, so nobody has to guess. */
    printf("\n  tier  1 cpu  2 cpu  4 cpu   (MB, total incl. bookkeeping)\n");
    for (size_t t = 256; t <= 1024; t += 128) {
        printf("  %4zu  %6.0f %6.0f %6.0f\n", t,
               (double)hv_cache_bytes_for_region(t * mb, 1) / (double)mb,
               (double)hv_cache_bytes_for_region(t * mb, 2) / (double)mb,
               (double)hv_cache_bytes_for_region(t * mb, 4) / (double)mb);
    }
    if (failures) {
        printf("test_cache_accounting: %d failure(s)\n", failures);
        return 1;
    }
    printf("test_cache_accounting: all ok\n");
    return 0;
}
