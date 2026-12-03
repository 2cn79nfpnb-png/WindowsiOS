# PERF_ENGINE：这轮性能改动做了什么，凭什么说它有用

面向引擎维护者。用户视角的「能跑多快」在 `docs/PERF_AND_3D.md`，这里只讲代码路径、改动点、收益量级、语义风险和验证方法。

**一句话**：这轮不碰指令翻译的正确性，只削「翻译缓存的内存/刷新代价」、RAMFB 的整帧上传、NVMe 的逐条 MMIO 与中断、以及宿主磁盘的逐条 pread/pwrite。所有收益都以算术推算给出并标注「推断/待真机验证」——本机是 x86_64 Linux、无 Xcode、无 ARM64 宿主，**跑不了翻译后的代码，也编不出 iOS 目标**，任何实测数字都不可能在此产生。

---

## 0. 判定表：8 个方向，哪些已经做了，哪些不值得做

| 方向 | 现状（代码位置） | 这轮 | 结论 |
|---|---|---|---|
| 1 翻译缓存：索引结构 / flush 策略 / 碎片整理 | 两级查找：`percpu.jc` 直接映射 + `HvMachine.hash` 2^21 桶链（`hv_block_find`）；页级失效 `hv_invalidate_code`；容量满 → 停世界整表 flush（`hv_flush_blocks`） | **做**：块表/链接表瘦身 + 缓存总账（见 §2） | 整表 flush 的根因是**缓存装不下**，而缓存的内存大头不是代码本身（§2.1） |
| 2 基本块链接（block chaining） | 已完整：`chain()` + `slot_site/slot_stub/slot_cond` 三数组原地改 B 指令，同页直接链、跨页走 `slot_xa` + `slot_xpa` 校验，失效时退回 stub | 只改存储表示 | 没有可加的收益；`stats.chained / chained_early` 已在诊断里 |
| 3 软件 TLB / 大页 / 访存内联 | 已完整：16 K 表项含 exec_tag、PAN/SPSel/ASID 合成键、`gaddend` 页组加数、大页展开成 4 K 表项 + Bloom 过滤、`hv_mmu_fetch` 内联命中路径 | 不动 | 已到局部最优；再动需要真机 profile 才有依据 |
| 4 惰性标志位（lazy flags） | **不适用**：本引擎是 ARM64→ARM64，`HV_INSN_COPY` 让 ALU 指令原样拷贝，NZCV 直接落在宿主 NZCV 上，每条指令的标志位开销本来就是 0 | 不做 | 这是 QEMU/TCG（x86→ARM 跨架构）的技巧，搬过来只会变慢 |
| 5 dispatch 热路径的锁/原子操作 | `hv_cpu_process_requests` 是两个 relaxed 原子读；块入口两处 seq_cst 读（`flush_pending` / `stw_active`）；flush 才拿 `tr_mu`/`big_lock` | 不动 | 数量级已是最小；把 seq_cst 降级会破坏「flush 后不再执行旧代码」的可见性 |
| 6 中断 / WFI 合并 | 已做：`wait_for_interrupt` 自旋 + 让出、`since_tick` 门控、`wfi_idle_pct` 统计 | 不做 | 见上 |
| 7 显示：脏区 / 分块上传 | 只有「整帧稀疏哈希决定要不要整帧 replaceRegion」 | **做**：分块脏区 + 按矩形上传（§3） | 桌面静止时上传字节从 8 MB 降到 0；局部刷新降到几十 KB |
| 8 NVMe / 磁盘 I/O | SQ 门铃一次 drain 全部命令（已批处理）；但每条命令一次 64B 读、一次 16B CQE 写、一次中断通知；磁盘层逐条 pread/pwrite | **做**：CQE/命令/中断批处理（§4）+ 宿主写回合并缓存（§5，默认关） | 一次门铃 N 条的 MMIO 次数从 ~3N 降到 ~4；写缓存把随机小写并成顺序大写 |

---

## 1. 硬约束与本轮交付形态

- 执行环境是 x86_64 Linux、2 核、3 GB、无 Xcode / swiftc / Darwin 头 / ARM64 宿主。`core/*.c` 里含 `msr`/`br` 内联汇编与 Mach 头，**编不出可执行文件**。
- 因此每个改动都拆成两半：**纯逻辑模块**（不 include `machine.h`，宿主可编可测）+ **接线**（在引擎里调用它）。纯逻辑有 `tests/test_*.c`，`make test-perf` 实跑。
- 接线部分靠 `make test-host`：`tests/shim` 提供 `TargetConditionals.h` / `mach/*` / `OSCacheControl.h` / Darwin 的 `pthread_*_np` 声明，用 `gcc -Wall -Wextra -fsyntax-only` 把 35 个引擎 C 文件全过一遍（Objective-C、ARM64 汇编与只依赖 Apple SDK 的 4 个文件除外），零告警。**它只保证能过编译器和类型检查，不保证 ARM64 代码生成正确，更不保证客户机语义。**
- 语义零回归的兜底：磁盘缓存默认关（`HV_DISK_CACHE` 未设置＝今天的行为）；显示脏区在几何异常时退化为整帧；核心改动只改存储表示与内存会计，不改任何分支条件。

---

## 2. 翻译缓存：内存总账 + 两张表瘦身

### 2.1 先算账：512 MB 的缓存实际占多少

`init_rest()` 按区域大小摊出所有索引表：`max_blocks = 区域字节/160`、`max_slots = 2*max_blocks`，再加固定 16 MB 的块哈希和每 CPU 64 MB 的间接分支缓存。

改动前（`HvBlock` 80 B、链接表每项 52 B）：

| 项 | 512 MB 区域、2 vCPU | 说明 |
|---|---|---|
| 代码区 | 512 MB | `jit.capacity` |
| 块表 | 268 MB | 3.35 M 项（区域/160 B）× 80 B |
| 链接表 | 349 MB | 6.7 M 项（2×块数）× 52 B |
| 块哈希 | 16 MB | 2^21 × 8 B |
| 每 CPU 分支缓存 | 136 MB | 2 × (64 MB ijc + 2 MB ucode + 2 MB cid) |
| **合计** | **≈ 1.28 GB** | 是区域本身的 **2.5 倍** |

瘦身后（`HvBlock` 64 B、链接表每项 40 B）：**1125 MB（2.2 倍）**，同样的机器多出 **约 156 MB**。

这张表就是「512 MB 缓存」的真实价格：**机型分档按区域大小算，从来都是少算一半以上**。`test_cache_accounting` 会把它按档位打出来：

| 区域 | 1 vCPU | 2 vCPU | 4 vCPU |
|---|---|---|---|
| 384 MB | 814 MB | 882 MB | 1018 MB |
| 512 MB | 1057 MB | 1125 MB | 1261 MB |
| 768 MB | 1543 MB | 1611 MB | 1747 MB |

### 2.2 改动 A：链接表的补丁点存成 32 位字索引

`core/slotref.h`（新）。三个数组 `slot_site / slot_stub / slot_cond` 每个可链式退出各一项（约每块两条），原来存 64 位宿主指针，512 MB 区域下光这三个数组就是 161 MB。

- 编码 `(地址 - jit.base)/4 + 1`，0 表示「无」，区域上限 192 M 字（768 MB）远小于 2^32，`hv_sref_fits()` 在 `init_rest` 里断言。
- `dispatch.c` 的 `chain()` 与 `machine.c` 的跨页解链改用 `hv_sref_at()` / `hv_sref_delta()`；`translate.c` 落块时用 `hv_sref_of()` 编码。
- 收益：**349 MB → 268 MB（省 81 MB）**（每项 52 B → 40 B，6.7 M 项）。语义完全不变：同一批指令、同一批偏移，只是指针换成索引。

### 2.3 改动 B：`HvBlock` 从 80 B 压到 64 B

`core/machine.h`。字段重排 + 收窄：`ninsns` 最大 128 → `uint16_t`，`maker` 是 CPU 序号 → `uint16_t`，`pg` 是客户机页号（< 4 G 页 = 64 TB）→ `uint32_t`。`va/pa/code/ram/next` 保持 64 位。

- 收益：3.35 M × 16 B = **省 54 MB**；顺带改善缓存局部性（64 B 恰好一行 cache line，查找/链接时不再跨行）。
- 风险：`pg` 收窄到 32 位意味着**客户机 RAM 不能超过 64 TB**（当前上限 4.5 GB）；`ninsns` 依赖 `HV_MAX_BLOCK_INSNS == 128`，改成更大值会截断——两处都有注释。

### 2.4 改动 C：把「总账」变成可执行的东西

- `core/cache_accounting.h`（新，纯头文件、无依赖）：`hv_cache_bytes_for_region(region_bytes, ncpus)` 给出「区域 + 全部索引表 + 每 CPU 分支缓存」。
- `core/machine.c`：`hv_machine_cache_bytes(m)` 用真实 `sizeof`/实际分配算同一笔账；旁边一组 `_Static_assert` 钉住头文件里的常数与真实结构体一致（`sizeof(HvBlock) == 64`、每退出项 40 B、ijc 64 MB/CPU…），改结构体忘了改常数会**编译期报错**。
- `ios/Sources/Native/winios_jit.c`：`winios_suggested_jit_bytes()` 改为按总账选档，且**只降不升**：768 MB 只在 ≥12 GB 物理内存且总账装得下时给，否则 512 → 384 → 256 依次退。以前只看区域大小和余量比，等于少算**一半以上**的常驻内存：4 GB 机型（2 GB 客户机）spare ≈ 1024 MB，旧规则给 512 MB 档，而它真实要 1125 MB；现在退到 384 MB 档（882 MB）才装得下。
- 收益：不是「更快」，而是**不再因为少算内存被 jetsam 收掉**，并且给「把缓存开大」提供了可算依据（§2.1 的表格就是 `test_cache_accounting` 打印的）。
- 验证：`build/test_cache_accounting`、`build/test_slotref`；真机上看诊断里的 `cache_over_jit`（= `cache_mem_mb / jit_cap_mb`），2 vCPU 应约 2.2、1 vCPU 约 2.06、4 vCPU 约 2.46；偏离太多说明结构体大小或分档常数被人改过。

### 2.5 没做的事，以及为什么

- **JIT 代码回收（按页把失效块的代码空间还回分配器）**：这是唯一能真正消灭「整表 flush 断崖」的结构性改动，但它要求证明「没有任何 CPU 正在执行/即将跳进这块空间」——现在的保证来自停世界 + 整表重置，没有 per-page 的停世界，`ret_tab` 与同页链也只在整表 flush 时清。没有真机做 8 小时启动/负载回归，写出来就是定时炸弹，本轮不交付。
- **按代保留热块**：代码不可重定位（块内 B / ADRP+字面量池都是 PC 相对），要保留就必须在压缩时重定位，得先让翻译器记录每个 PC 相对站点，工作量大于收益。
- **flush 时 16 MB 哈希 memset 的消除**：整表 flush 一次约 0.5~1 ms，而整表 flush 在启动期是几十次量级，省下来不到 50 ms，不值得为它引入世代戳的别名风险。

---

## 3. 显示：分块脏区 + 按矩形上传

改动前：60 Hz 定时器里对整帧做稀疏采样哈希（128 行 × 每行 64 个 qword = 8192 次读），哈希不变就整帧不呈现；一变就整帧 `replaceRegion`（1080p = 7.91 MiB）。

### 3.1 改动点

| 文件 | 改动 |
|---|---|
| `devices/fb_tiles.{h,c}`（新） | 帧按 64×64 瓦片切分，每瓦片一个 64 位哈希（8 个 qword：按 8 行一条带、每条带带心一行、x 在 20%/80% 交替）；脏瓦片先横向并成 run，再把 x 范围完全相同的相邻行 run 纵向并成矩形；首帧/几何变化/每 60 帧强制整帧（关键帧） |
| `devices/fb_display.{h,c}` | `HvFbDisplay` 挂 `HvFbTiles`，新增 `hv_fb_display_dirty(fb, rects, max, &full)`（在 `mu` 内扫描）、`hv_fb_display_get_tile_stats()`；几何变化重建跟踪器；`HV_FB_TILES=0` 退化为「每 tick 整帧」（正确但费电） |
| `devices/fb_metal.m` | 删掉 `quick_frame_hash`；0 个矩形 → 不呈现（保持省电）；`full` 或纹理新建 → 整帧上传一次；否则对每个矩形 `replaceRegion(MTLRegionMake2D(x,y,w,h), withBytes: px + y*stride + x*4, bytesPerRow: stride)` |

采样量：510 瓦片 × 8 = **4080 qword/帧**，比旧的 8192 少一半，而且采样点在空间上随瓦片分布（旧方案只按行抽样，列方向 64 个点）。

### 3.2 每帧上传字节（1080p、32bpp，推断/待真机验证）

| 场景 | 矩形构成（示意） | 上传字节 | 占整帧 |
|---|---|---|---|
| 整帧 | — | 7.91 MiB | 100% |
| 桌面静止 | 无 | 0（关键帧那一帧除外：1/60 的帧整帧，均摊 0.13 MiB/帧） | ~1.7% |
| 拖窗口/开菜单 | 任务栏 1920×40 + 窗口区 400×300×2 + 菜单 240×320 + 通知 320×120 + 拖拽块 128×128 | 1.71 MiB | 21.6% |

合成（全屏 quad）仍是每帧一次 draw call，脏区只减少**上传量**，不减少呈现次数。

### 3.3 语义风险

- **漏检**：8 条带对 64 px 高的瓦片，随机位置的 8×16 字符单元格落在两条带之间就检不到（单帧漏检概率约 10%，`(1−16/64)^8`），最坏延迟一个关键帧周期（1 s）。这是「稀疏采样换带宽」的固有代价；旧实现同样会漏（只是漏法不同），且没有关键帧兜底。
- **退化路径**：`stride < width*4` 或 `tile_px == 0` → 每次 scan 输出整帧矩形并置 `full`；矩形数组溢出（> 64）同样退整帧而不是丢瓦片；padding 列永不进矩形。
- **不写帧缓冲**：跟踪器只读；`hv_fb_display_get_frame()` 未改，`save_png` 仍走原路径。
- 风险隔离：`HV_FB_TILES=0` 走「每 tick 整帧上传」，最保守，不会漏，只是耗电上升。

---

## 4. NVMe：CQE / 命令 / 中断批处理

改动前：一次门铃进来 N 条命令 = N 次 64 B `hv_phys_read` + N 次 16 B `hv_phys_write`（CQE）+ N 次中断通知（MSI-X `hv_pci_msix_notify` 或 INTx 重算）。`drain_sq` 本身已经一次跑完整个 SQ，所以批的是**每条命令的 MMIO 与中断**，不是「一条门铃只处理一条命令」。

### 4.1 改动点

| 文件 | 改动 |
|---|---|
| `devices/nvme_batch.{h,c}`（新） | 三个 planner：`hv_nvme_sq_plan()`（SQ 环形预取，最多 2 段连续区段，32 条/chunk = 2 KB）、`hv_nvme_cqe_plan()` + `HvNvmeCqeBatch`（CQE 攒成最多 2 个物理 span，二次 wrap 溢出退逐条）、`HvNvmeIrqPlan`（按 MSI-X vector 去重；INTx 整 drain 重算一次电平） |
| `devices/nvme.c` | `drain_sq` 按 chunk 预取命令到栈上 2 KB 缓冲；`post_cqe` 改为入批；新增 `nvme_drain_flush()`（先把 CQE 写进 guest RAM、再触发中断）；统计挂到 `HvNvme` |
| `devices/nvme.h` | `HvNvme` 增加 `stats` / `drain_cqb` / `drain_irq`，声明 `hv_nvme_batch_stats()` |

### 4.2 成本对比（只数 `hv_phys_*` 与中断通知，推断/待真机验证）

| 一次门铃的命令数 | 路径 | SQ 读 | CQE 写 | 中断通知 |
|---|---|---|---|---|
| 1 | 旧 / 新 | 1 / 1 | 1 / 1 | 1 / 1 |
| 32 | 旧 | 32 | 32 | 32 |
| 32 | 新 | 1~2 | 1~2 | 1（同 vector） |
| 4096 | 旧 | 4096 | 4096 | 4096 |
| 4096 | 新 | 128~256 | 128~256 | ≈128（每 chunk 一次） |

### 4.3 语义风险

- 只改**时机与次数**，不改 CQE 内容、顺序、phase 翻转时刻；数据搬运（PRP ↔ 磁盘）仍先于 CQE 落盘，中断仍在 CQE 之后。
- 不提供任何跨命令的原子性承诺：另一个 vCPU 在 drain 中途轮询 CQ 可能看到「一部分已提交」——这与逐条提交时完全一致，没有变强也没有变弱。
- 既有语义一律不动：CQ 满不判满、`INTMS`/`IEN` 屏蔽、admin 队列、AER、Abort、Dataset Management（本就没有 TRIM 实现）。
- 风险隔离：`HV_NVME_BATCH=0` → 每次最多预取 1 条、每条命令后立刻 flush，等价于改动前的逐条路径。

---

## 5. 宿主磁盘：写回合并 + 读缓存（默认关）

改动前：`hv_disk_read/write` 直接对镜像 `pread/pwrite`，一次 4 KiB 的客户机写就是一次 syscall。Windows 引导期这类写是几十万次。

### 5.1 改动点

| 文件 | 改动 |
|---|---|
| `host/iocache.{h,c}`（新） | 固定块（默认 64 KiB）写回缓存，默认 24 槽（≈1.5 MiB），LRU + 脏位图；整块写直接标脏，部分块写先整块填充（RMW）；淘汰脏块整块回写一次；`flush_all` 按块偏移升序顺序回写；`invalidate` 先回写再丢 |
| `host/disk.{c,h}` | `HV_DISK_CACHE` 开关（未设/`0`＝今天的 passthrough；`1`＝默认 24 槽；`<MB>`＝按 MB 算槽数）；open/close/read/write/flush/sync 全部接线，`close` 先 flush，`flush` = `flush_all` + 既有 `HV_K_FLUSH` 逻辑，`sync` = `flush_all` + `fsync` |

插层位置已确认：`devices/nvme.c`、`devices/virtio_blk.c` 运行时只经 `hv_disk_*`；`host/hvsparse.c` 只被离线工具用（`tools/hvsparse_main.c`），不在运行时 IO 路径上，所以缓存插在 `disk.c` 内部不会绕层。

### 5.2 收益与代价（10 万次 4 KiB 随机写，推断/待真机验证）

| 路径 | 后端写 syscall | 后端读（RMW/填充） | 写放大 |
|---|---|---|---|
| 关（现状） | 100 000 | 0 | 1.0× |
| 开，热点集中（≤24 个块反复写） | ≈ 24 量级（每脏块一次整块回写） | ≈ 24 量级 | 唯一脏数据 ≈1.0× |
| 开，写被打散（每块只写一次就淘汰） | ≈ 淘汰次数 | 每碰新块 64 KiB | 最坏 16×（64 KiB 块只装 4 KiB 就回写） |

`coalesced` 就是「本该单独落盘的重复写被已脏常驻块吸收」的次数，是这块改动是否生效的第一指标；`rmw_fills` 飙高说明块太大或镜像太稀疏，该关。

### 5.3 语义风险

- **写回 = 最近未 flush 的写会丢**（掉电/进程被杀）。客户机 FLUSH 必须真的落盘：`hv_disk_flush` 先 `flush_all` 再走 `HV_K_FLUSH`，`hv_disk_sync` 先 `flush_all` 再 `fsync`。这是 NVMe volatile write cache 的语义要求，接线里保持了这个顺序。
- **所有读写都必须走同一个 cache**：设备层唯一入口是 `hv_disk_*`，已满足；只读盘（installer 第二镜像）不建缓存。
- 默认**关闭**，所以本轮的默认行为与改动前逐字节一致。

---

## 6. 验收：在本机能验到什么，在真机要验什么

| 验收项 | 本机（x86_64 Linux） | 真机（iPhone） |
|---|---|---|
| 纯逻辑正确性 | `make test-perf`：slotref / cache_accounting / fb_tiles / nvme_batch / iocache 全绿 | — |
| 引擎可编译性 | `make test-host`：35 个 C 文件 `-Wall -Wextra` 零告警 | `xcodebuild` + 链接 |
| ARM64 代码生成 | **验不了** | 启动即验：翻译缓存命中、块链跳转、页级失效 |
| 客户机语义 | **验不了** | 冷启动到桌面、装驱动、跑资源管理器/记事本；`jit_full_flushes` 不涨、无 `hengevm:` 断言输出 |
| 显示正确性 | fb_tiles 的矩形覆盖性测试（随机改像素 → 矩形必须覆盖） | 桌面动画无残影；`fb_bytes_uploaded/fb_bytes_frame` 明显下降 |
| I/O 正确性 | iocache 与 passthrough 逐字节对拍 | `HV_DISK_CACHE` 开/关各启动一次，文件系统 `chkdsk` 干净 |
| 收益 | 只有算术推算 | 诊断快照前后对比 |

诊断快照新增字段（`writeDiagnosticsSnapshot`，来源 `hv_winvm_perf_stats()`）：`cache_mem_mb`（缓存总占用）、`cache_over_jit`（总账/区域）、`fb_frames`、`fb_full_frames`、`fb_rects`、`fb_upload_pct`（平均每帧上传占整帧的百分比）、`nvme_cmds`、`nvme_sq_reads`、`nvme_cqe_spans`、`nvme_irq_saved`、`disk_cache_on`、`disk_read_fills`、`disk_coalesced`。

判读：
- `cache_over_jit` 应在 1.5~2.4（vCPU 越多越高）；`cache_mem_mb` 与机型余量的关系就是 `winios_suggested_jit_bytes` 的输入。
- 桌面静止时 `fb_upload_pct` 应接近「1/60 帧整帧」的量级（<3%）；拖窗口时不应超过 30%。
- `nvme_irq_saved / nvme_cmds` 接近 1 说明中断合并吃满；`nvme_sq_reads / nvme_cmds` 应 < 1/16。
- `disk_cache_on=0` 时后三个 disk 字段恒 0；开启后 `disk_coalesced` 应持续增长，`disk_read_fills` 与 `disk_coalesced` 同量级或更低才健康。

## 7. 回滚

| 改动 | 回滚方式 |
|---|---|
| §2 缓存瘦身 | 单 commit revert；`_Static_assert` 会拦住半途状态 |
| §3 显示脏区 | `HV_FB_TILES=0`（环境变量）→ 每帧整帧上传，等价旧行为 |
| §4 NVMe 批处理 | `HV_NVME_BATCH=0` → 逐条 CQE/中断 |
| §5 磁盘缓存 | `HV_DISK_CACHE` 不设或 `=0` → 与改动前完全一致 |
