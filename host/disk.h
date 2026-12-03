#ifndef HENGEVM_DISK_H
#define HENGEVM_DISK_H

#include <stdint.h>

/* A raw disk image file, optionally starting `offset` bytes in (QEMU's vmapple
   notes say the first 16 KB of auxiliary.bin is metadata the guest never sees). */
typedef struct HvDisk {
    int fd;
    uint64_t offset;
    uint64_t size;   /* bytes visible to the guest */
    int readonly;
    /* Opaque host block write-back/read cache (struct Iocache * from
       host/iocache.h). Kept as void* so this header does not pull in the
       cache's definitions or machine.h. NULL when the cache is disabled,
       which is the default. */
    void *cache;
} HvDisk;

int hv_disk_open(HvDisk *d, const char *path, uint64_t offset, int readonly);
void hv_disk_close(HvDisk *d);
/* Return 0, or -1 on an I/O error or an access past the end. */
int hv_disk_read(HvDisk *d, uint64_t off, void *buf, uint64_t len);
int hv_disk_write(HvDisk *d, uint64_t off, const void *buf, uint64_t len);
int hv_disk_flush(HvDisk *d);
int hv_disk_sync(HvDisk *d);

/* Copy the host block-cache counters into the IocacheStats struct at `out`
   (type defined in host/iocache.h). No-op when the cache is disabled or
   `out` is NULL. */
void hv_disk_cache_stats(HvDisk *d, void *out);

#endif
