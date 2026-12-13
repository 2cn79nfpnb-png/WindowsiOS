#ifndef HENGEVM_VIRTIO_GPU_H
#define HENGEVM_VIRTIO_GPU_H

#include <pthread.h>

#include "fb_display.h"
#include "virtio.h"

/* virtio-gpu, 2D scanout only (P1 command set). 3D contexts, virgl/venus
   and blob resources are reported unsupported: the Windows guest keeps the
   ramfb/basic-display path, and Metal on iOS cannot be exposed as a WDDM KMD. */
#define HV_GPU_RES_MAX 64
#define HV_GPU_ENT_MAX 32

typedef struct HvGpuEnt {
    uint64_t addr;
    uint32_t len;
} HvGpuEnt;

typedef struct HvGpuRes {
    uint32_t id;
    uint32_t format;
    uint32_t w, h, stride;
    uint8_t *host;
    HvGpuEnt ent[HV_GPU_ENT_MAX];
    int nent;
    uint64_t total;
    int alive;
} HvGpuRes;

typedef struct HvVirtioGpu {
    HvVirtio vio;
    HvFbDisplay *fb;
    pthread_mutex_t mu;
    HvGpuRes res[HV_GPU_RES_MAX];
    uint32_t scanout_res;
} HvVirtioGpu;

HvVirtioGpu *hv_virtio_gpu_create(HvMachine *m, HvPcie *bus, HvFbDisplay *fb);

#endif
