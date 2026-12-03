/* SPDX-License-Identifier: GPL-2.0-or-later */

#include "nvme_batch.h"

#include <string.h>

void hv_nvme_sq_plan(HvNvmeSqPlan *p, uint16_t head, uint16_t tail,
                      uint16_t size, uint16_t max_count) {
    p->nseg = 0;
    p->total = 0;
    if (!size) return;

    if (max_count == 0 || max_count > HV_NVME_BATCH_MAX)
        max_count = HV_NVME_BATCH_MAX;

    uint16_t pending = (head <= tail) ? (uint16_t)(tail - head)
                                      : (uint16_t)(size - head + tail);
    if (pending == 0) return;

    uint16_t take = pending < max_count ? pending : max_count;
    uint16_t first = (uint16_t)(size - head); /* slots from head to ring end */

    if (take <= first) {
        p->seg[0].start = head;
        p->seg[0].count = take;
        p->nseg = 1;
    } else {
        p->seg[0].start = head;
        p->seg[0].count = first;
        p->seg[1].start = 0;
        p->seg[1].count = (uint16_t)(take - first);
        p->nseg = 2;
    }
    p->total = take;
}

void hv_nvme_cqe_plan(HvNvmeCqePlan *p, uint16_t tail, uint16_t size,
                      uint16_t n) {
    memset(p, 0, sizeof *p);
    if (!size || !n) return;

    uint16_t first = (uint16_t)(size - tail); /* slots from tail to ring end */
    if (n <= first) {
        p->span[0].start = tail;
        p->span[0].count = n;
        p->nspan = 1;
    } else {
        uint16_t rem = (uint16_t)(n - first);
        p->span[0].start = tail;
        p->span[0].count = first;
        p->span[1].start = 0;
        if (rem <= size) {
            p->span[1].count = rem;
            p->overflow = 0;
        } else {
            /* Second wrap inside one batch: the tail of the second round
             * lands on non-contiguous physical addresses, so those CQEs
             * fall back to per-entry writeback. */
            p->span[1].count = size;
            p->overflow = (uint16_t)(rem - size);
        }
        p->nspan = 2;
    }
    p->total = n;
}

void hv_nvme_cqe_batch_init(HvNvmeCqeBatch *b, uint16_t tail, uint16_t size) {
    memset(b, 0, sizeof *b);
    b->size = size;
    b->tail = tail;
}

int hv_nvme_cqe_batch_add(HvNvmeCqeBatch *b, const void *cqe16) {
    if (b->count >= HV_NVME_BATCH_MAX) return -1;
    uint16_t pos = (uint16_t)((b->tail + b->count) % b->size);
    memcpy(b->data[b->count], cqe16, 16);
    b->ring_pos[b->count] = pos;
    b->count++;
    return 0;
}

uint16_t hv_nvme_cqe_batch_count(const HvNvmeCqeBatch *b) { return b->count; }

uint16_t hv_nvme_cqe_batch_tail(const HvNvmeCqeBatch *b) { return b->tail; }

uint16_t hv_nvme_cqe_batch_flush(HvNvmeCqeBatch *b, void *opaque,
                                 HvNvmePhysWriteFn fn) {
    if (!b->count) return 0;

    HvNvmeCqePlan plan;
    hv_nvme_cqe_plan(&plan, b->tail, b->size, b->count);

    uint16_t spans = 0;
    uint16_t idx = 0;
    for (uint16_t s = 0; s < plan.nspan; s++) {
        const HvNvmeCqeSpan *sp = &plan.span[s];
        if (sp->count == 0) continue;
        uint64_t off = (uint64_t)sp->start * 16u;
        fn(opaque, off, b->data[idx], (uint32_t)sp->count * 16u);
        spans++;
        idx += sp->count;
    }
    for (uint16_t o = 0; o < plan.overflow; o++) {
        uint16_t pos = (uint16_t)((b->tail + idx) % b->size);
        fn(opaque, (uint64_t)pos * 16u, b->data[idx], 16u);
        idx++;
    }
    return spans;
}

void hv_nvme_irq_plan_init(HvNvmeIrqPlan *p, int msix_enabled) {
    memset(p, 0, sizeof *p);
    p->msix = msix_enabled != 0;
}

void hv_nvme_irq_plan_mark(HvNvmeIrqPlan *p, uint16_t cqid, uint16_t vec) {
    p->marked++;
    if (p->msix) {
        if (vec < HV_NVME_BATCH_VECS && p->seen_vec[vec]) return;
        if (vec < HV_NVME_BATCH_VECS) p->seen_vec[vec] = 1;
    } else {
        for (uint16_t i = 0; i < p->ndirty; i++) {
            if (p->cqid[i] == cqid) return;
        }
    }
    if (p->ndirty < HV_NVME_BATCH_MAX) {
        p->cqid[p->ndirty] = cqid;
        p->vec[p->ndirty] = vec;
        p->ndirty++;
    }
}

uint16_t hv_nvme_irq_plan_dirty_count(const HvNvmeIrqPlan *p) { return p->ndirty; }

uint16_t hv_nvme_irq_plan_dirty_cqid(const HvNvmeIrqPlan *p, uint16_t i) {
    return i < p->ndirty ? p->cqid[i] : 0;
}

uint16_t hv_nvme_irq_plan_dirty_vec(const HvNvmeIrqPlan *p, uint16_t i) {
    return i < p->ndirty ? p->vec[i] : 0;
}

uint16_t hv_nvme_irq_plan_notifies(const HvNvmeIrqPlan *p) {
    if (p->ndirty == 0) return 0;
    return p->msix ? p->ndirty : 1u;
}

uint16_t hv_nvme_irq_plan_saved(const HvNvmeIrqPlan *p) {
    uint16_t n = hv_nvme_irq_plan_notifies(p);
    return p->marked > n ? (uint16_t)(p->marked - n) : 0;
}

void hv_nvme_batch_stats_reset(HvNvmeBatchStats *s) { memset(s, 0, sizeof *s); }

void hv_nvme_batch_stats_add(HvNvmeBatchStats *dst, const HvNvmeBatchStats *src) {
    dst->cmds += src->cmds;
    dst->sq_prefetch_reads += src->sq_prefetch_reads;
    dst->cqe_spans += src->cqe_spans;
    dst->cqe_bytes += src->cqe_bytes;
    dst->irq_notifies += src->irq_notifies;
    dst->irq_saved += src->irq_saved;
}
