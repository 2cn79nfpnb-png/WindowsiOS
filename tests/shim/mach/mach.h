/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef HV_SHIM_MACH_H
#define HV_SHIM_MACH_H
#include <stdint.h>
#include <mach/mach_time.h>

typedef unsigned int mach_port_t;
typedef int kern_return_t;
typedef int *thread_info_t;
typedef unsigned int mach_msg_type_number_t;
#define KERN_SUCCESS 0
typedef struct { int seconds; int microseconds; } time_value_t;
typedef struct { time_value_t user_time, system_time; } thread_basic_info_data_t;
#define THREAD_BASIC_INFO 4
#define THREAD_BASIC_INFO_COUNT 10

kern_return_t thread_info(mach_port_t thread, int flavor, thread_info_t info, mach_msg_type_number_t *count);
mach_port_t mach_thread_self(void);
mach_port_t mach_task_self(void);
kern_return_t mach_port_deallocate(mach_port_t task, mach_port_t name);

typedef uint64_t vm_address_t;
typedef int vm_prot_t;
typedef int vm_inherit_t;
#define VM_FLAGS_ANYWHERE 1
#define VM_INHERIT_NONE 0
#ifndef TRUE
#define TRUE 1
#define FALSE 0
#endif
kern_return_t vm_remap(mach_port_t target, vm_address_t *addr, uint64_t size, uint64_t mask, int flags,
                       mach_port_t src, vm_address_t src_addr, int copy, vm_prot_t *cur, vm_prot_t *max,
                       vm_inherit_t inherit);
#endif
