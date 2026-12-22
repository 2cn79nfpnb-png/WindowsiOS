#define _XOPEN_SOURCE 700
// SPDX-License-Identifier: GPL-2.0-or-later
// winlog.m — 轻量运行日志 + 崩溃报告（Documents/LOG 可见于「文件」App）
//
// 设计目标：不引入第三方崩溃收集 SDK，在无调试器、无电脑的情况下把两类现场落盘：
//   1) 运行日志 LOG/app.log（含 stdout/stderr 重定向，Swift 的 print / fatalError 文本也在里面）
//   2) 致命信号崩溃报告 LOG/crash-<epoch>-<seq>.txt（信号、si_addr、PC/LR/SP/FP、
//      x0~x7、主程序 slide 与基址、best-effort backtrace）
//   3) ObjC 未捕获异常 LOG/exception-<epoch>-<seq>.txt
// 信号处理器内只做 async-signal-safe 的事（open/write/close/_exit + 少量纯计算），
// 并使用独立信号栈（SA_ONSTACK）应对栈溢出/野指针崩溃。
#import <Foundation/Foundation.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <time.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <execinfo.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#if __has_include(<os/proc.h>)
#include <os/proc.h>
#endif
#include <ucontext.h>
#include "winlog.h"

#define WINLOG_PATH_MAX 1024
#define WINLOG_LINE_MAX 4096

static char g_dir[WINLOG_PATH_MAX];
static char g_log_path[WINLOG_PATH_MAX + 64];
static char g_crash_prefix[WINLOG_PATH_MAX + 64];
static uintptr_t g_slide = 0;
static uintptr_t g_base = 0;
static int32_t g_pid = 0;
static volatile sig_atomic_t g_in_handler = 0;
static atomic_int g_crash_seq = 0;
static stack_t g_alt_stack;

/* ---------- 普通上下文里的日志 ---------- */

void winlog_log(const char *tag, const char *message) {
    if (g_log_path[0] == '\0') return;
    time_t t = time(NULL);
    struct tm tmv;
    localtime_r(&t, &tmv);
    char ts[32];
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tmv);
    char line[WINLOG_LINE_MAX];
    int n = snprintf(line, sizeof(line), "[%s] [%s] %s\n",
                     ts, tag ? tag : "APP", message ? message : "");
    if (n <= 0) return;
    if ((size_t)n >= sizeof(line)) n = (int)sizeof(line) - 1;
    int fd = open(g_log_path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        ssize_t ignored = write(fd, line, (size_t)n);
        (void)ignored;
        close(fd);
    }
}

const char *winlog_dir(void) {
    return g_dir;
}

long winlog_footprint_mb(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t kr = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count);
    if (kr != KERN_SUCCESS) return -1;
    return (long)(info.phys_footprint / (1024 * 1024));
}

long winlog_available_mb(void) {
#if __has_include(<os/proc.h>)
    size_t avail = os_proc_available_memory();
    if (avail == 0) return -1;
    return (long)(avail / (1024 * 1024));
#else
    return -1;
#endif
}

/* ---------- 信号处理器里的极简格式化工具（不分配内存、不调用 stdio） ---------- */

typedef struct {
    char *buf;
    size_t cap;
    size_t len;
} RawBuf;

static void raw_flush(int fd, RawBuf *b) {
    if (b->len > 0) {
        ssize_t ignored = write(fd, b->buf, b->len);
        (void)ignored;
        b->len = 0;
    }
}

static void raw_str(int fd, RawBuf *b, const char *s) {
    if (!s) s = "(null)";
    while (*s) {
        if (b->len == b->cap) raw_flush(fd, b);
        b->buf[b->len++] = *s++;
    }
}

static void raw_u64(int fd, RawBuf *b, uint64_t v, int base) {
    char tmp[32];
    int n = 0;
    if (v == 0) {
        tmp[n++] = '0';
    } else {
        const char *digits = "0123456789abcdef";
        while (v > 0 && n < (int)sizeof(tmp)) {
            tmp[n++] = digits[v % (uint64_t)base];
            v /= (uint64_t)base;
        }
    }
    while (n > 0) {
        if (b->len == b->cap) raw_flush(fd, b);
        b->buf[b->len++] = tmp[--n];
    }
}

static void raw_hex(int fd, RawBuf *b, uintptr_t v) {
    raw_str(fd, b, "0x");
    raw_u64(fd, b, (uint64_t)v, 16);
}

static const char *signal_name(int sig) {
    switch (sig) {
        case SIGABRT: return "SIGABRT";
        case SIGSEGV: return "SIGSEGV";
        case SIGBUS:  return "SIGBUS";
        case SIGILL:  return "SIGILL";
        case SIGTRAP: return "SIGTRAP";
        case SIGFPE:  return "SIGFPE";
        case SIGSYS:  return "SIGSYS";
        case SIGPIPE: return "SIGPIPE";
        default:      return "SIG?";
    }
}

static void append_u64_path(char *buf, size_t cap, size_t *len, uint64_t v) {
    char tmp[32];
    int n = 0;
    if (v == 0) {
        tmp[n++] = '0';
    } else {
        while (v > 0 && n < (int)sizeof(tmp)) {
            tmp[n++] = (char)('0' + (v % 10));
            v /= 10;
        }
    }
    while (n > 0 && *len + 1 < cap) {
        buf[(*len)++] = tmp[--n];
    }
}

static void append_str_path(char *buf, size_t cap, size_t *len, const char *s) {
    if (!s) return;
    while (*s && *len + 1 < cap) {
        buf[(*len)++] = *s++;
    }
    buf[*len] = '\0';
}

/* ---------- 崩溃报告写入 ---------- */

static void write_crash_report(int sig, siginfo_t *info, void *uctx) {
    time_t now = time(NULL);
    int seq = atomic_fetch_add(&g_crash_seq, 1);

    char path[WINLOG_PATH_MAX + 128];
    size_t plen = 0;
    append_str_path(path, sizeof(path), &plen, g_crash_prefix);
    append_u64_path(path, sizeof(path), &plen, (uint64_t)now);
    append_str_path(path, sizeof(path), &plen, "-");
    append_u64_path(path, sizeof(path), &plen, (uint64_t)seq);
    append_str_path(path, sizeof(path), &plen, ".txt");

    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        fd = open(g_log_path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    }
    if (fd < 0) return;

    char chunk[512];
    RawBuf b = { chunk, sizeof(chunk), 0 };

    raw_str(fd, &b, "\n=== WindowsiOS crash report ===\n");
    raw_str(fd, &b, "time: "); raw_u64(fd, &b, (uint64_t)now, 10); raw_str(fd, &b, "\n");
    raw_str(fd, &b, "signal: "); raw_str(fd, &b, signal_name(sig));
    raw_str(fd, &b, " ("); raw_u64(fd, &b, (uint64_t)sig, 10); raw_str(fd, &b, ")\n");
    raw_str(fd, &b, "si_code: "); raw_u64(fd, &b, info ? (uint64_t)(int64_t)info->si_code : 0, 10);
    raw_str(fd, &b, "\nsi_addr: ");
    raw_hex(fd, &b, info ? (uintptr_t)info->si_addr : 0);
    raw_str(fd, &b, "\npid: "); raw_u64(fd, &b, (uint64_t)g_pid, 10);
    raw_str(fd, &b, "\nslide: "); raw_hex(fd, &b, g_slide);
    raw_str(fd, &b, "\nmain_base: "); raw_hex(fd, &b, g_base);
    raw_str(fd, &b, "\n");

#if defined(__arm64__)
    if (uctx) {
        ucontext_t *uc = (ucontext_t *)uctx;
        if (uc->uc_mcontext) {
            uint64_t pc = (uint64_t)uc->uc_mcontext->__ss.__pc;
            uint64_t lr = (uint64_t)uc->uc_mcontext->__ss.__lr;
            uint64_t sp = (uint64_t)uc->uc_mcontext->__ss.__sp;
            uint64_t fp = (uint64_t)uc->uc_mcontext->__ss.__fp;
            raw_str(fd, &b, "pc: "); raw_hex(fd, &b, (uintptr_t)pc);
            raw_str(fd, &b, "\nlr: "); raw_hex(fd, &b, (uintptr_t)lr);
            raw_str(fd, &b, "\nsp: "); raw_hex(fd, &b, (uintptr_t)sp);
            raw_str(fd, &b, "\nfp: "); raw_hex(fd, &b, (uintptr_t)fp);
            raw_str(fd, &b, "\n");
            for (int i = 0; i < 8; i++) {
                raw_str(fd, &b, "x"); raw_u64(fd, &b, (uint64_t)i, 10);
                raw_str(fd, &b, ": ");
                raw_hex(fd, &b, (uintptr_t)uc->uc_mcontext->__ss.__x[i]);
                raw_str(fd, &b, (i == 7) ? "\n" : "  ");
            }
        }
    }
#elif defined(__x86_64__)
    if (uctx) {
        ucontext_t *uc = (ucontext_t *)uctx;
        if (uc->uc_mcontext) {
            raw_str(fd, &b, "rip: "); raw_hex(fd, &b, (uintptr_t)uc->uc_mcontext->__ss.__rip);
            raw_str(fd, &b, "\nrsp: "); raw_hex(fd, &b, (uintptr_t)uc->uc_mcontext->__ss.__rsp);
            raw_str(fd, &b, "\nrbp: "); raw_hex(fd, &b, (uintptr_t)uc->uc_mcontext->__ss.__rbp);
            raw_str(fd, &b, "\n");
        }
    }
#endif

    raw_str(fd, &b, "backtrace (best effort, 相对主程序请减 slide 或看 module+offset):\n");
    raw_flush(fd, &b);
    void *frames[48];
    int nframes = backtrace(frames, 48);
    for (int i = 0; i < nframes; i++) {
        uintptr_t addr = (uintptr_t)frames[i];
        raw_str(fd, &b, "  #"); raw_u64(fd, &b, (uint64_t)i, 10);
        raw_str(fd, &b, " "); raw_hex(fd, &b, addr); raw_str(fd, &b, " ");
        Dl_info di;
        memset(&di, 0, sizeof(di));
        if (dladdr(frames[i], &di)) {
            if (di.dli_fname) {
                raw_str(fd, &b, di.dli_fname);
                raw_str(fd, &b, " ");
            }
            if (di.dli_sname) {
                raw_str(fd, &b, di.dli_sname);
                raw_str(fd, &b, " + ");
                raw_u64(fd, &b, (uint64_t)(addr - (uintptr_t)di.dli_saddr), 10);
            } else {
                raw_str(fd, &b, "(no symbol) + ");
                raw_u64(fd, &b, (uint64_t)(addr - (uintptr_t)di.dli_fbase), 10);
            }
        }
        raw_str(fd, &b, "\n");
    }
    raw_str(fd, &b, "=== end ===\n");
    raw_flush(fd, &b);
    fsync(fd);
    close(fd);
}

static void winlog_signal_handler(int sig, siginfo_t *info, void *uctx) {
    if (g_in_handler) {
        _exit(128 + sig);
    }
    g_in_handler = 1;
    write_crash_report(sig, info, uctx);
    /* 恢复默认处理并重新触发，保证系统/崩溃日志能记录原始终止原因 */
    signal(sig, SIG_DFL);
    raise(sig);
    _exit(128 + sig);
}

/* ---------- ObjC 未捕获异常 ---------- */

static void winlog_exception_handler(NSException *e) {
    @autoreleasepool {
        time_t now = time(NULL);
        int seq = atomic_fetch_add(&g_crash_seq, 1);
        NSString *path = [NSString stringWithFormat:@"%s/exception-%ld-%d.txt", g_dir, (long)now, seq];
        NSMutableString *s = [NSMutableString string];
        [s appendString:@"=== WindowsiOS uncaught NSException ===\n"];
        [s appendFormat:@"time: %ld\n", (long)now];
        [s appendFormat:@"name: %@\n", e.name ?: @"(nil)"];
        [s appendFormat:@"reason: %@\n", e.reason ?: @"(nil)"];
        [s appendString:@"callStackSymbols:\n"];
        for (NSString *line in e.callStackSymbols) {
            [s appendFormat:@"  %@\n", line];
        }
        [s appendFormat:@"callStackReturnAddresses: %@\n", e.callStackReturnAddresses];
        [s appendFormat:@"userInfo: %@\n", e.userInfo];
        [s appendString:@"=== end ===\n"];
        [s writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        NSString *brief = [NSString stringWithFormat:@"NSException %@: %@", e.name ?: @"?", e.reason ?: @"?"];
        winlog_log("EXC", brief.UTF8String);
    }
}

/* ---------- 初始化 ---------- */

void winlog_init(const char *logDir) {
    if (!logDir || !*logDir) return;
    snprintf(g_dir, sizeof(g_dir), "%s", logDir);
    mkdir(g_dir, 0755);
    snprintf(g_log_path, sizeof(g_log_path), "%s/app.log", g_dir);
    snprintf(g_crash_prefix, sizeof(g_crash_prefix), "%s/crash-", g_dir);

    g_pid = getpid();
    g_slide = (uintptr_t)_dyld_get_image_vmaddr_slide(0);
    g_base = (uintptr_t)_dyld_get_image_header(0);

    /* 把 stdout/stderr 接到 app.log：Swift print、fatalError 文本、C 库告警都会落盘 */
    int fd = open(g_log_path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        dup2(fd, STDERR_FILENO);
        dup2(fd, STDOUT_FILENO);
        if (fd > STDERR_FILENO) close(fd);
        setvbuf(stderr, NULL, _IONBF, 0);
        setvbuf(stdout, NULL, _IONBF, 0);
    }

    /* 独立信号栈：栈溢出 / 野指针崩溃时处理器自身还能跑 */
    if (g_alt_stack.ss_sp == NULL) {
        size_t sz = 128 * 1024;
        void *mem = malloc(sz);
        if (mem) {
            g_alt_stack.ss_sp = mem;
            g_alt_stack.ss_size = sz;
            g_alt_stack.ss_flags = 0;
            sigaltstack(&g_alt_stack, NULL);
        }
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.__sigaction_u.__sa_sigaction = winlog_signal_handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    const int sigs[] = { SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE, SIGSYS };
    for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
        sigaction(sigs[i], &sa, NULL);
    }
    signal(SIGPIPE, SIG_IGN);

    NSSetUncaughtExceptionHandler(&winlog_exception_handler);

    winlog_log("LOG", "winlog installed");
}
