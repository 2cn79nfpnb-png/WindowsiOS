/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef WINLOG_H
#define WINLOG_H

#ifdef __cplusplus
extern "C" {
#endif

/* 初始化日志：logDir 通常是 App Documents/LOG。
 * 创建目录、把 stdout/stderr 接到 LOG/app.log、安装信号处理器
 * （SIGABRT/SIGSEGV/SIGBUS/SIGILL/SIGTRAP/SIGFPE/SIGSYS）与
 * NSUncaughtExceptionHandler。崩溃报告写到 LOG/crash-*.txt / exception-*.txt。 */
void winlog_init(const char *logDir);

/* 追加一行带时间戳的日志到 LOG/app.log（线程安全：O_APPEND 单次 write）。 */
void winlog_log(const char *tag, const char *message);

/* 返回 LOG 目录路径（初始化后有效）。 */
const char *winlog_dir(void);

/* 当前 App 的 phys_footprint（MiB），用于排查 OOM / jetsam。失败返回 -1。 */
long winlog_footprint_mb(void);

/* 当前 App 距离 jetsam 上限还剩多少可用内存（MiB）；iOS 13+ 的 os_proc_available_memory()。
 * 不可用或为 0 时返回 -1。 */
long winlog_available_mb(void);

#ifdef __cplusplus
}
#endif
#endif
