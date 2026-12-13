#include "virtio_gpu.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum {
    CMD_GET_DISPLAY_INFO = 0x0100,
    CMD_RESOURCE_CREATE_2D = 0x0101,
    CMD_RESOURCE_UNREF = 0x0102,
    CMD_SET_SCANOUT = 0x0103,
    CMD_RESOURCE_FLUSH = 0x0104,
    CMD_TRANSFER_TO_HOST_2D = 0x0105,
    CMD_ATTACH_BACKING = 0x0106,
    CMD_DETACH_BACKING = 0x0107,
    CMD_UPDATE_CURSOR = 0x0300,
    CMD_MOVE_CURSOR = 0x0301,

    RESP_OK_NODATA = 0x1100,
    RESP_OK_DISPLAY_INFO = 0x1101,
    RESP_ERR_UNSPEC = 0x1200,
    RESP_ERR_OOM = 0x1201,
    RESP_ERR_SCANOUT = 0x1202,
    RESP_ERR_RESOURCE = 0x1203,
    RESP_ERR_PARAM = 0x1204,
};

typedef struct {
    uint32_t type;
    uint32_t flags;
    uint64_t fence;
    uint32_t ctx;
    uint8_t ring;
    uint8_t pad[3];
} GpuHdr;

typedef struct {
    uint32_t x, y, w, h;
    uint32_t enabled;
    uint32_t flags;
} GpuMode;

static uint32_t rd32(HvVirtio *v, const HvVirtqElem *e, uint32_t off) {
    uint32_t val = 0;
    hv_virtq_read(v, e, off, &val, 4);
    return val;
}

static uint64_t rd64(HvVirtio *v, const HvVirtqElem *e, uint32_t off) {
    uint64_t val = 0;
    hv_virtq_read(v, e, off, &val, 8);
    return val;
}

static HvGpuRes *find_res(HvVirtioGpu *g, uint32_t id) {
    for (int i = 0; i < HV_GPU_RES_MAX; i++)
        if (g->res[i].alive && g->res[i].id == id) return &g->res[i];
    return NULL;
}

static int sg_read(HvMachine *m, const HvGpuRes *r, uint64_t off, void *dst, uint32_t len) {
    for (int i = 0; i < r->nent && len; i++) {
        if (off >= r->ent[i].len) {
            off -= r->ent[i].len;
            continue;
        }
        uint32_t eo = (uint32_t)off;
        off = 0;
        while (len) {
            uint32_t n = r->ent[i].len - eo;
            if (n > len) n = len;
            void *p = hv_phys_ptr(m, r->ent[i].addr + eo, n);
            if (!p) return -1;
            memcpy(dst, p, n);
            dst = (uint8_t *)dst + n;
            len -= n;
            eo += n;
        }
    }
    return len ? -1 : 0;
}

static void respond(HvVirtioGpu *g, const HvVirtqElem *e, uint32_t resp_type,
                    const GpuHdr *req, const void *payload, uint32_t pay_len) {
    uint8_t buf[512];
    GpuHdr out;
    memset(&out, 0, sizeof out);
    out.type = resp_type;
    out.fence = req->fence;
    out.ctx = req->ctx;
    memcpy(buf, &out, sizeof out);
    if (payload && pay_len) memcpy(buf + sizeof out, payload, pay_len);
    hv_virtq_write(&g->vio, e, 0, buf, sizeof out + pay_len);
}

static void respond_nodata(HvVirtioGpu *g, const HvVirtqElem *e, const GpuHdr *req, uint32_t err) {
    respond(g, e, err ? err : RESP_OK_NODATA, req, NULL, 0);
}

static void handle_control(HvVirtioGpu *g, const HvVirtqElem *e) {
    HvVirtio *v = &g->vio;
    GpuHdr req;
    memset(&req, 0, sizeof req);
    if (hv_virtq_read(v, e, 0, &req, sizeof req) != sizeof req) {
        respond_nodata(g, e, &req, RESP_ERR_UNSPEC);
        return;
    }

    switch (req.type) {
    case CMD_GET_DISPLAY_INFO: {
        GpuMode modes[16];
        memset(modes, 0, sizeof modes);
        uint32_t gw, gh;
        hv_fb_display_geometry(g->fb, &gw, &gh);
        modes[0].w = gw;
        modes[0].h = gh;
        modes[0].enabled = 1;
        respond(g, e, RESP_OK_DISPLAY_INFO, &req, modes, sizeof modes);
        return;
    }

    case CMD_RESOURCE_CREATE_2D: {
        uint32_t id = rd32(v, e, 24);
        uint32_t fmt = rd32(v, e, 28);
        uint32_t w = rd32(v, e, 32);
        uint32_t h = rd32(v, e, 36);
        if (!id || !w || w > 8192 || !h || h > 8192) {
            respond_nodata(g, e, &req, RESP_ERR_PARAM);
            return;
        }
        uint32_t stride = w * 4;
        uint8_t *host = calloc(1, (size_t)stride * h);
        if (!host) {
            respond_nodata(g, e, &req, RESP_ERR_OOM);
            return;
        }
        pthread_mutex_lock(&g->mu);
        HvGpuRes *old = find_res(g, id);
        if (old) {
            free(old->host);
            memset(old, 0, sizeof *old);
        }
        HvGpuRes *slot = NULL;
        for (int i = 0; i < HV_GPU_RES_MAX; i++) {
            if (!g->res[i].alive) { slot = &g->res[i]; break; }
        }
        if (!slot) {
            pthread_mutex_unlock(&g->mu);
            free(host);
            respond_nodata(g, e, &req, RESP_ERR_OOM);
            return;
        }
        slot->id = id;
        slot->format = fmt;
        slot->w = w;
        slot->h = h;
        slot->stride = stride;
        slot->host = host;
        slot->alive = 1;
        pthread_mutex_unlock(&g->mu);
        respond_nodata(g, e, &req, 0);
        return;
    }

    case CMD_RESOURCE_UNREF: {
        uint32_t id = rd32(v, e, 24);
        pthread_mutex_lock(&g->mu);
        HvGpuRes *r = find_res(g, id);
        if (r) {
            free(r->host);
            memset(r, 0, sizeof *r);
        }
        pthread_mutex_unlock(&g->mu);
        respond_nodata(g, e, &req, r ? 0 : RESP_ERR_RESOURCE);
        return;
    }

    case CMD_SET_SCANOUT: {
        uint32_t scanout = rd32(v, e, 40);
        uint32_t id = rd32(v, e, 44);
        if (scanout != 0) {
            respond_nodata(g, e, &req, RESP_ERR_SCANOUT);
            return;
        }
        pthread_mutex_lock(&g->mu);
        HvGpuRes *r = find_res(g, id);
        if (r) {
            hv_fb_display_bind_host(g->fb, r->host, r->w, r->h, r->stride, r->format);
            g->scanout_res = id;
        }
        pthread_mutex_unlock(&g->mu);
        respond_nodata(g, e, &req, r ? 0 : RESP_ERR_RESOURCE);
        return;
    }

    case CMD_RESOURCE_FLUSH: {
        uint32_t id = rd32(v, e, 40);
        pthread_mutex_lock(&g->mu);
        HvGpuRes *r = find_res(g, id);
        pthread_mutex_unlock(&g->mu);
        respond_nodata(g, e, &req, r ? 0 : RESP_ERR_RESOURCE);
        return;
    }

    case CMD_TRANSFER_TO_HOST_2D: {
        uint32_t rx = rd32(v, e, 24);
        uint32_t ry = rd32(v, e, 28);
        uint32_t rw = rd32(v, e, 32);
        uint32_t rh = rd32(v, e, 36);
        uint64_t offset = rd64(v, e, 40);
        uint32_t id = rd32(v, e, 48);
        pthread_mutex_lock(&g->mu);
        HvGpuRes *r = find_res(g, id);
        int ok = 1;
        if (r && rw && rh && rx + rw <= r->w && ry + rh <= r->h) {
            for (uint32_t row = 0; row < rh; row++) {
                uint64_t src = offset + (uint64_t)(ry + row) * r->stride + (uint64_t)rx * 4;
                uint8_t *dst = r->host + (uint64_t)(ry + row) * r->stride + (uint64_t)rx * 4;
                if (sg_read(v->m, r, src, dst, rw * 4) != 0) { ok = 0; break; }
            }
        } else {
            ok = 0;
        }
        pthread_mutex_unlock(&g->mu);
        respond_nodata(g, e, &req, ok ? 0 : RESP_ERR_PARAM);
        return;
    }

    case CMD_ATTACH_BACKING: {
        uint32_t id = rd32(v, e, 24);
        uint32_t nr = rd32(v, e, 28);
        pthread_mutex_lock(&g->mu);
        HvGpuRes *r = find_res(g, id);
        if (r) {
            r->nent = 0;
            r->total = 0;
            if (nr > HV_GPU_ENT_MAX) nr = HV_GPU_ENT_MAX;
            for (uint32_t i = 0; i < nr; i++) {
                uint32_t off = 32 + 16 * i;
                uint64_t addr = rd64(v, e, off);
                uint32_t len = rd32(v, e, off + 8);
                r->ent[r->nent].addr = addr;
                r->ent[r->nent].len = len;
                r->nent++;
                r->total += len;
            }
        }
        pthread_mutex_unlock(&g->mu);
        respond_nodata(g, e, &req, r ? 0 : RESP_ERR_RESOURCE);
        return;
    }

    case CMD_DETACH_BACKING: {
        uint32_t id = rd32(v, e, 24);
        pthread_mutex_lock(&g->mu);
        HvGpuRes *r = find_res(g, id);
        if (r) {
            r->nent = 0;
            r->total = 0;
        }
        pthread_mutex_unlock(&g->mu);
        respond_nodata(g, e, &req, r ? 0 : RESP_ERR_RESOURCE);
        return;
    }

    default:
        respond_nodata(g, e, &req, RESP_ERR_UNSPEC);
        return;
    }
}

static void notify(HvVirtio *v, int q) {
    HvVirtioGpu *g = v->dev;
    for (;;) {
        HvVirtqElem e;
        int got = hv_virtq_pop(v, q, &e);
        if (got == 0) break;
        if (got < 0) {
            hv_virtq_push(v, q, &e, 0);
            hv_virtio_interrupt(v);
            continue;
        }
        if (q == 1) {
            GpuHdr req;
            memset(&req, 0, sizeof req);
            hv_virtq_read(v, &e, 0, &req, sizeof req);
            if (req.type == CMD_UPDATE_CURSOR || req.type == CMD_MOVE_CURSOR) {
                respond_nodata(g, &e, &req, 0);
            } else {
                respond_nodata(g, &e, &req, RESP_ERR_UNSPEC);
            }
        } else {
            handle_control(g, &e);
        }
        hv_virtq_push(v, q, &e, 0);
        hv_virtio_interrupt(v);
    }
}

static void config_write(HvVirtio *v, uint32_t off, uint64_t val, unsigned size) {
    (void)v;
    (void)off;
    (void)val;
    (void)size;
}

HvVirtioGpu *hv_virtio_gpu_create(HvMachine *m, HvPcie *bus, HvFbDisplay *fb) {
    HvVirtioGpu *g = calloc(1, sizeof *g);
    hv_virtio_init(&g->vio, m, 16, 0x030000, 2, 0);
    g->vio.dev = g;
    g->vio.notify = notify;
    g->vio.config_write = config_write;
    g->fb = fb;
    pthread_mutex_init(&g->mu, NULL);
    uint32_t one = 1;
    memcpy(g->vio.config + 8, &one, 4);
    g->vio.config_len = 16;
    hv_pcie_attach(bus, &g->vio.pci);
    return g;
}
