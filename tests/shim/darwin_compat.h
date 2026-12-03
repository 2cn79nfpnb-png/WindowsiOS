/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef HV_SHIM_DARWIN_COMPAT_H
#define HV_SHIM_DARWIN_COMPAT_H
/* Forced with -include by tests/hostcheck.sh: the few libpthread names Darwin
   has and glibc spells differently. Syntax gate only. */
#include <pthread.h>
#include <time.h>
#include <fcntl.h>
#include <sys/types.h>

/* Darwin's barrier fsync (equivalent enough for a syntax check). */
#ifndef F_BARRIERFSYNC
#define F_BARRIERFSYNC 85
#endif

#ifndef PTHREAD_MUTEX_RECURSIVE
#define PTHREAD_MUTEX_RECURSIVE PTHREAD_MUTEX_RECURSIVE_NP
#endif

int pthread_cond_timedwait_relative_np(pthread_cond_t *cond, pthread_mutex_t *mu, const struct timespec *rel);
int pthread_jit_write_protect_np(int enabled);
#endif
