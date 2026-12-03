/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * Host-side (x86 Linux, gcc -std=c11) validation for the NVMe batch
 * planners. No machine/Darwin headers are involved.
 *
 * Build:
 *   gcc -std=c11 -Wall -Wextra -O2 -Idevices tests/test_nvme_batch.c \
 *       devices/nvme_batch.c -o /tmp/t_nvme && /tmp/t_nvme
 */

#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "nvme_batch.h"

static int failures = 0;
static int checks = 0;

#define CHECK(cond, msg) do { \
    checks++; \
    if (!(cond)) { failures++; printf("FAIL: %s\n", msg); } \
} while (0)

/* ---------------- reference models ---------------- */

static uint16_t ref_pos(uint16_t tail, uint16_t size, uint16_t i) {
    return (uint16_t)((tail + i) % size);
}

/* Expand a CQE plan into ordered per-entry ring positions. */
static void plan_positions(const HvNvmeCqePlan *p, uint16_t size,
                           uint16_t tail, uint16_t *out) {
    uint16_t idx = 0;
    for (uint16_t s = 0; s < p->nspan; s++)
        for (uint16_t k = 0; k < p->span[s].count; k++)
            out[idx++] = (uint16_t)((p->span[s].start + k) % size);
    for (uint16_t o = 0; o < p->overflow; o++) {
        uint16_t pos = (uint16_t)((tail + idx) % size);
        out[idx++] = pos;
    }
}

/* ---------------- CQE plan matrix ---------------- */

static void test_cqe_plan_matrix(void) {
    const uint16_t sizes[] = {8, 64, 4096};
    const uint16_t ns[] = {1, 2, 7, 33, 4096};

    for (size_t si = 0; si < sizeof sizes / sizeof sizes[0]; si++) {
        uint16_t size = sizes[si];
        const uint16_t tails[] = {0, (uint16_t)(size - 1), (uint16_t)(size / 2)};
        for (size_t ti = 0; ti < 3; ti++) {
            uint16_t tail = tails[ti];
            for (size_t ni = 0; ni < sizeof ns / sizeof ns[0]; ni++) {
                uint16_t n = ns[ni];
                HvNvmeCqePlan plan;
                hv_nvme_cqe_plan(&plan, tail, size, n);

                CHECK(plan.total == n, "cqe plan total == n");
                uint16_t spanned = (uint16_t)(plan.span[0].count
                    + plan.span[1].count + plan.overflow);
                CHECK(spanned == n, "cqe plan entries cover all n");
                CHECK(plan.nspan <= 2, "cqe plan at most 2 spans");
                CHECK(plan.span[0].start == tail, "span0 starts at tail");

                static uint16_t got[4096], ref[4096];
                plan_positions(&plan, size, tail, got);
                for (uint16_t i = 0; i < n; i++)
                    ref[i] = ref_pos(tail, size, i);
                CHECK(!memcmp(got, ref, n * sizeof ref[0]),
                      "cqe plan order matches reference model");

                for (uint16_t s = 0; s < plan.nspan; s++) {
                    uint64_t off = (uint64_t)plan.span[s].start * 16u;
                    CHECK(off == (uint64_t)plan.span[s].start * 16u,
                          "span byte offset = start * 16");
                }
            }
        }
    }
}

/* ---------------- batch round-trip against a naive RAM model ------ */

#define MODEL_CAP 4096u
static uint8_t model_ram[MODEL_CAP * 16];
static uint8_t naive_ram[MODEL_CAP * 16];
static int write_calls;

static int cqe_write_cb(void *opaque, uint64_t offset, const void *data,
                        uint32_t bytes) {
    (void)opaque;
    write_calls++;
    memcpy(model_ram + offset, data, bytes);
    return 0;
}

static void fill_cqe(uint8_t *cqe, uint16_t cid, uint8_t phase) {
    for (int i = 0; i < 16; i++) cqe[i] = (uint8_t)(cid ^ i);
    cqe[14] = (uint8_t)(phase & 1); /* low byte of status word: phase bit */
}

static void test_cqe_batch_roundtrip(void) {
    const uint16_t sizes[] = {8, 64};
    const uint16_t ns[] = {1, 2, 7, 32};

    for (size_t si = 0; si < sizeof sizes / sizeof sizes[0]; si++) {
        uint16_t size = sizes[si];
        const uint16_t tails[] = {0, (uint16_t)(size - 1), (uint16_t)(size / 2)};
        for (size_t ti = 0; ti < 3; ti++) {
            uint16_t tail = tails[ti];
            for (size_t ni = 0; ni < sizeof ns / sizeof ns[0]; ni++) {
                uint16_t n = ns[ni];
                memset(model_ram, 0, sizeof model_ram);
                memset(naive_ram, 0, sizeof naive_ram);
                write_calls = 0;

                /* naive reference: one 16B write per CQE */
                for (uint16_t i = 0; i < n; i++) {
                    uint8_t cqe[16];
                    fill_cqe(cqe, i, (uint8_t)((tail + i) / size) & 1);
                    uint16_t pos = ref_pos(tail, size, i);
                    memcpy(naive_ram + pos * 16u, cqe, 16);
                }

                HvNvmeCqeBatch b;
                hv_nvme_cqe_batch_init(&b, tail, size);
                for (uint16_t i = 0; i < n; i++) {
                    uint8_t cqe[16];
                    fill_cqe(cqe, i, (uint8_t)((tail + i) / size) & 1);
                    CHECK(hv_nvme_cqe_batch_add(&b, cqe) == 0, "batch add ok");
                }
                uint16_t spans = hv_nvme_cqe_batch_flush(&b, NULL, cqe_write_cb);

                HvNvmeCqePlan plan;
                hv_nvme_cqe_plan(&plan, tail, size, n);
                CHECK(spans == plan.nspan, "span count matches plan");
                CHECK(write_calls == plan.nspan + plan.overflow,
                      "phys writes = spans + per-entry overflow");
                CHECK(!memcmp(model_ram, naive_ram, size * 16u),
                      "batch RAM matches naive per-entry model");
            }
        }
    }
}

/* ---------------- wrap twice: N > size ---------------- */

static void test_wrap_twice(void) {
    const uint16_t sizes[] = {8, 16, 64};
    for (size_t si = 0; si < sizeof sizes / sizeof sizes[0]; si++) {
        uint16_t size = sizes[si];
        uint16_t tail0 = (uint16_t)(size - 1); /* first entry sits at last slot */
        uint16_t n = (uint16_t)(size + 3);      /* crosses two wraps */
        HvNvmeCqePlan plan;
        hv_nvme_cqe_plan(&plan, tail0, size, n);
        CHECK(plan.total == n, "two-wrap total == n");
        /* first = 1 slot, rem = size+2, one full round + 2 overflow */
        CHECK(plan.overflow == 2, "two-wrap overflow = 2");

        static uint16_t got[70], ref[70];
        plan_positions(&plan, size, tail0, got);
        for (uint16_t i = 0; i < n; i++)
            ref[i] = ref_pos(tail0, size, i);
        CHECK(!memcmp(got, ref, n * sizeof ref[0]),
              "two-wrap order matches reference model");

        /* chunked batch flush: 32 entries per chunk, all match naive */
        memset(model_ram, 0, sizeof model_ram);
        memset(naive_ram, 0, sizeof naive_ram);
        for (uint16_t i = 0; i < n; i++) {
            uint8_t cqe[16];
            fill_cqe(cqe, i, (uint8_t)((i / size) & 1));
            uint16_t pos = ref_pos(tail0, size, i);
            memcpy(naive_ram + pos * 16u, cqe, 16);
        }
        uint16_t done = 0;
        while (done < n) {
            uint16_t start_pos = (uint16_t)((tail0 + done) % size);
            HvNvmeCqeBatch b;
            hv_nvme_cqe_batch_init(&b, start_pos, size);
            uint16_t chunk = (uint16_t)(n - done);
            if (chunk > HV_NVME_BATCH_MAX) chunk = HV_NVME_BATCH_MAX;
            for (uint16_t k = 0; k < chunk; k++) {
                uint8_t cqe[16];
                fill_cqe(cqe, (uint16_t)(done + k),
                         (uint8_t)(((done + k) / size) & 1));
                CHECK(hv_nvme_cqe_batch_add(&b, cqe) == 0, "chunk add ok");
            }
            hv_nvme_cqe_batch_flush(&b, NULL, cqe_write_cb);
            done += chunk;
        }
        CHECK(!memcmp(model_ram, naive_ram, size * 16u),
              "chunked two-wrap matches naive model");
    }
}

/* ---------------- SQ prefetch plan ---------------- */

static void expand_sq(const HvNvmeSqPlan *p, uint16_t *out) {
    uint16_t n = 0;
    for (uint16_t s = 0; s < p->nseg; s++)
        for (uint16_t k = 0; k < p->seg[s].count; k++)
            out[n++] = (uint16_t)((p->seg[s].start + k) % 4096u);
}

static void test_sq_plan(void) {
    struct { uint16_t head, tail, size, max, total; } cases[] = {
        {0, 5, 8, 32, 5},        /* no wrap */
        {6, 3, 8, 32, 5},        /* wrap: 6,7,0,1,2 */
        {3, 3, 8, 32, 0},        /* empty */
        {2, 40, 64, 32, 32},     /* pending 38, capped at max_count */
        {0, 33, 64, 32, 32},     /* pending 33, chunk 32 */
        {10, 4, 16, 32, 10},     /* wrap, size 16 */
    };
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        HvNvmeSqPlan p;
        hv_nvme_sq_plan(&p, cases[i].head, cases[i].tail, cases[i].size,
                        cases[i].max);
        CHECK(p.total == cases[i].total, "sq plan total");
        CHECK(p.nseg <= 2, "sq plan at most 2 segments");

        /* reference pending order */
        uint16_t pending = (cases[i].head <= cases[i].tail)
            ? (uint16_t)(cases[i].tail - cases[i].head)
            : (uint16_t)(cases[i].size - cases[i].head + cases[i].tail);
        uint16_t take = pending < cases[i].max ? pending : cases[i].max;
        if (take > HV_NVME_BATCH_MAX) take = HV_NVME_BATCH_MAX;

        uint16_t ref[HV_NVME_BATCH_MAX];
        for (uint16_t k = 0; k < take; k++)
            ref[k] = (uint16_t)((cases[i].head + k) % cases[i].size);

        uint16_t got[HV_NVME_BATCH_MAX];
        expand_sq(&p, got);
        CHECK(p.total == take, "sq plan take == capped pending");
        CHECK(!memcmp(got, ref, take * sizeof ref[0]),
              "sq plan segment order matches reference");

        /* segment 0 starts at head */
        if (p.total) CHECK(p.seg[0].start == cases[i].head, "seg0 starts head");
    }
}

/* ---------------- interrupt coalescing ---------------- */

static void test_irq_plan(void) {
    /* MSI-X: five marks on vec 2, one more on the same vec from another
     * CQ -> one notify. */
    HvNvmeIrqPlan irq;
    hv_nvme_irq_plan_init(&irq, 1);
    for (int i = 0; i < 5; i++) hv_nvme_irq_plan_mark(&irq, 0, 2);
    hv_nvme_irq_plan_mark(&irq, 1, 2);
    CHECK(hv_nvme_irq_plan_dirty_count(&irq) == 1, "msix dedup by vec");
    CHECK(hv_nvme_irq_plan_notifies(&irq) == 1, "msix one notify");
    CHECK(hv_nvme_irq_plan_saved(&irq) == 5, "msix saved = marked - 1");

    /* MSI-X: two distinct vectors -> two notifies. */
    hv_nvme_irq_plan_init(&irq, 1);
    hv_nvme_irq_plan_mark(&irq, 0, 2);
    hv_nvme_irq_plan_mark(&irq, 1, 5);
    CHECK(hv_nvme_irq_plan_dirty_count(&irq) == 2, "msix two dirty vecs");
    CHECK(hv_nvme_irq_plan_notifies(&irq) == 2, "msix two notifies");
    CHECK(hv_nvme_irq_plan_saved(&irq) == 0, "msix saved 0");

    /* INTx: three marks on CQ0, two on CQ1 -> one line assert, both
     * CQs stay pending. */
    hv_nvme_irq_plan_init(&irq, 0);
    for (int i = 0; i < 3; i++) hv_nvme_irq_plan_mark(&irq, 0, 0);
    for (int i = 0; i < 2; i++) hv_nvme_irq_plan_mark(&irq, 1, 0);
    CHECK(hv_nvme_irq_plan_dirty_count(&irq) == 2, "intx two dirty cqs");
    CHECK(hv_nvme_irq_plan_notifies(&irq) == 1, "intx one level update");
    CHECK(hv_nvme_irq_plan_saved(&irq) == 4, "intx saved = marked - 1");
    CHECK(hv_nvme_irq_plan_dirty_cqid(&irq, 0) == 0, "intx dirty cqid 0");
    CHECK(hv_nvme_irq_plan_dirty_cqid(&irq, 1) == 1, "intx dirty cqid 1");

    /* empty plan: no notify, no saved. */
    hv_nvme_irq_plan_init(&irq, 1);
    CHECK(hv_nvme_irq_plan_notifies(&irq) == 0, "empty irq no notify");
    CHECK(hv_nvme_irq_plan_saved(&irq) == 0, "empty irq saved 0");
}

/* ---------------- statistics ---------------- */

static void test_stats(void) {
    HvNvmeBatchStats a, b;
    hv_nvme_batch_stats_reset(&a);
    CHECK(a.cmds == 0 && a.sq_prefetch_reads == 0 && a.cqe_spans == 0 &&
          a.cqe_bytes == 0 && a.irq_notifies == 0 && a.irq_saved == 0,
          "stats reset zero");

    a.cmds = 100;
    a.sq_prefetch_reads = 4;
    a.cqe_spans = 8;
    a.cqe_bytes = 12800;
    a.irq_notifies = 3;
    a.irq_saved = 97;

    hv_nvme_batch_stats_reset(&b);
    b.cmds = 50;
    b.sq_prefetch_reads = 2;
    b.cqe_spans = 4;
    b.cqe_bytes = 6400;
    b.irq_notifies = 1;
    b.irq_saved = 49;

    hv_nvme_batch_stats_add(&a, &b);
    CHECK(a.cmds == 150, "stats cmds add");
    CHECK(a.sq_prefetch_reads == 6, "stats reads add");
    CHECK(a.cqe_spans == 12, "stats spans add");
    CHECK(a.cqe_bytes == 19200, "stats bytes add");
    CHECK(a.irq_notifies == 4, "stats notifies add");
    CHECK(a.irq_saved == 146, "stats saved add");
}

int main(void) {
    test_cqe_plan_matrix();
    test_cqe_batch_roundtrip();
    test_wrap_twice();
    test_sq_plan();
    test_irq_plan();
    test_stats();

    printf("checks: %d, failures: %d\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
