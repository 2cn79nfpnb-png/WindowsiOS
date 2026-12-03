# 性能与 3D：能跑多快，以及 UTM 的 3D 为什么拿不过来

## 1. 先给结论

- **快不快**：能到「低端 ARM 笔记本 + 软件渲染」的水平。桌面、记事本、资源管理器可用；Edge 能用但网页重了会卡；Office/Electron/视频基本别指望。
- **3D**：拿不过来，而且拿过来也没用——UTM 的 3D 加速（virtio-gpu-gl + virglrenderer）**只对 Linux 客户机有效**，Windows 客户机在 UTM 上也享受不到，永远是 WARP 软件渲染。这不是 UTM 藏了功能，是 Windows 侧没有对应的 virtio-gpu 3D 驱动。
- **这台引擎和 UTM 不是一回事**：UTM 是 QEMU 外壳；本项目是自研 ARM64→ARM64 翻译器 + 自建 PC 平台。显示只有 ramfb（UEFI GOP 直接写帧缓冲），连 virtio-gpu 设备都没有，所以「3D」不是打开一个开关，而是要从零写一个 PCI 设备 + 客户机驱动。

## 2. 速度账

### 2.1 开销从哪来

| 来源 | 量级 | 说明 |
|---|---|---|
| 指令翻译 | 1.5–3× 指令数膨胀 | 每条客户机指令要落成若干宿主指令，外加 PC/标志位/基本块簿记；同架构省掉了 x86 解码那一步，比 TCG 跑 x86 好，但远不是 1:1 |
| 软件 MMU | 每次访存一次查表 | 没有硬件 stage-2，TLB 是自己维护的软件结构，命中路径也有分支 |
| 翻译缓存刷新 | 全表 flush 时最贵 | 缓存满了要整表丢弃重译；`jit_full_flushes` 一旦在启动阶段飙升，速度会断崖 |
| 无 GPU | 全部 CPU 软件光栅 | DWM 合成、窗口动画、滚动都是 CPU 像素操作 |
| 内存 | 3.5GB（8GB 机型） | Windows 11 自身吃 2.5–3GB，剩给应用的很少，容易走页文件 |

### 2.2 体感预估（8GB 直板机 / 4 vCPU / 3.5GB 客户机）

| 场景 | 预估 | 备注 |
|---|---|---|
| 首次冷启动到桌面 | 3–8 分钟 | 首次要枚举设备、装驱动、建用户配置；之后走已初始化的镜像会快很多 |
| 二次启动到桌面 | 1–3 分钟 | 取决于上次是否正常关机（快速启动缓存有没有写成） |
| 桌面操作 / 开始菜单 | 可接受，轻微掉帧 | WFI 空闲比例高，CPU 不空转 |
| 记事本 / 计算器 | 2–5 秒打开 | 小 .NET / Win32 程序 |
| 资源管理器翻目录 | 可用，大量小文件会顿 | 文件系统 + 无 GPU 双重拖累 |
| Edge 打开简单网页 | 20–60 秒首屏 | 冷启动 Edge 本身的 JIT + 渲染进程开销 |
| Edge 播放 1080p 视频 | 不可用 | 没有硬件解码，纯 CPU 软解 1080p 在翻译层上跑不动 |
| Office / Teams / VS Code | 不建议 | Electron 与 .NET 重负载，内存也不够 |
| 3D 游戏 | 不可用 | WARP 软件光栅 + 翻译层 |

这些数字只跟「机型 + 客户机配置 + 是否暖启动」有关，**没有一台真机在手就无法给准数**。要准数就看 App 内诊断快照（`writeDiagnosticsSnapshot`）里的四个字段：

- `jit_used_mb` / `jit_cap_mb`：翻译缓存用掉多少、上限多少。长期贴着上限 = 一直在 flush。
- `jit_full_flushes`：整表刷新次数。开机 10 分钟内超过几十次，说明缓存太小。
- `wfi_idle_pct`：客户机空闲比例。桌面上应该很高，低说明有东西在空转（多半是中断风暴或驱动轮询）。
- `frames_presented` 与 `uptime`：实际出帧率，跟桌面动画是否顺直接对应。

### 2.3 已经做的调优

- **翻译缓存按机型放大**：`winios_suggested_jit_bytes()` 按「物理内存 − 客户机 RAM − 1GB」算余量：12GB 以上且余量 ≥5GB 给 768MB，其余有 1GB 余量的一律 512MB（8GB/6GB 机型），最差退回上游的 384MB。`tryAcquireJIT` 带降级链（推荐档 → 384 → 256），大缓存申请失败不会导致起不来。缓存翻倍最直接的效果就是 `jit_full_flushes` 下降。
- **缓存分档改成按总账算**（本次改动，见 `docs/PERF_ENGINE.md`）：一块 512MB 的翻译缓存连带块表/链接表/每 CPU 分支缓存要占 1125MB 常驻内存（2 vCPU），以前只拿区域大小和余量比，等于少算一半以上。现在按总账选档、只降不升，并顺手把两张表压掉 156MB（`HvBlock` 80→64B、链接表项 52→40B）。
- **vCPU 与内存联动**：客户机 ≤3GB 时降到 2 vCPU，少两个翻译线程，减少内存峰值和调度抖动。
- **不动的地方**：ramfb 分辨率由 UEFI GOP 决定，客户机侧改不了；想降分辨率得改固件配置，收益是像素填充量按面积下降（1080p→720p 约省 55%），但要动 `code.fd` 的 GOP 模式表，风险高于收益，暂时不动。

## 3. UTM 的 3D 到底是什么

UTM 的「3D 加速」= QEMU 的 `virtio-gpu-gl` 设备 + `virglrenderer`：

1. 客户机里的 virtio-gpu 驱动把 GL 命令序列化成 virgl 命令流，写进 virtqueue。
2. 宿主侧 virglrenderer 解出命令流，翻译成宿主 OpenGL ES / Vulkan 调用（iOS 上经 ANGLE/Metal 或 GLES）。
3. 客户机需要 **virtio-gpu DRM 驱动 + virgl 支持**——这套东西只存在于 Linux（Mesa 的 `virgl` 驱动）。

所以：

| 客户机 | UTM 上有 3D 吗 | 原因 |
|---|---|---|
| Linux | 有（virgl） | Mesa 有 virgl 驱动 |
| Windows | **没有** | 没有 virtio-gpu 的 WDDM 3D 驱动；virtio-win 只提供 `viogpudo`（DOD，纯 2D 显示） |
| macOS | 没有 | 同上，Apple 不给 |

Windows 自己的 GPU 半虚拟化（WSL2 的 `/dev/dxg`、`d3d10umd`）要求宿主做 GPU 分区（GPU-P）并且跑在 Hyper-V 之上，iOS 上既没有 hypervisor 也没法把 Metal 暴露成 WDDM 设备。**结论：任何 iOS 上的 Windows 虚拟机都不可能有 3D 加速，包括 UTM 自己。**

顺带一句：本项目的显示路径比 UTM 的 Windows 还更「素」——只有 ramfb，连 virtio-gpu 2D 设备都没有。要在 Windows 里看到「显示适配器：Microsoft Basic Display Adapter」以外的名字，得先实现 virtio-gpu 2D + 让 `viogpudo` 认，这一步有现成规范可照（virtio 1.2 第 5 章），但只换来「能改分辨率」，换不来 3D。

## 4. 如果确实需要 Windows 里的 3D

按性价比排序：

1. **串流**（今天就能用）：局域网 PC 跑 Sunshine，iPhone 上用 Moonlight；或直接 RDP 到一台真机。这才是「iPhone 上有 GPU 的 Windows」。
2. **换客户机为 Linux + virgl**：把 UTM/QEMU 的 virtio-gpu-gl 设备移植进 `devices/`，宿主侧接 virglrenderer（iOS 上走 GLES）。工作量约 2000–3000 行设备代码 + 交叉编译 virglrenderer/ANGLE，收益是 Linux 桌面有 GL；对 Windows 依旧无效。
3. **自写 WDDM 驱动 + D3D UMD**：需要 Windows 内核驱动签名、需要宿主能把 GPU 以 WDDM 语义暴露出来。iOS 的沙箱和 Metal 权限模型做不到，不列入可行方案。

## 5. 待实测清单（有真机后按顺序做）

1. 冷启动 / 暖启动计时，同时记录 `jit_full_flushes`。
2. 对比 384MB 与按机型推荐档的 flush 次数和启动时间（同一镜像、同一操作序列）。
3. 4 vCPU vs 2 vCPU 在 3.5GB 客户机下的差异（翻译线程争抢 vs 并行度）。
4. ramfb 分辨率实际值（`fb_size` 字段），确认 UEFI 给的是不是 1024×768 或 1920×1080。
5. 空载 5 分钟的 `wfi_idle_pct`，低于 80% 说明有设备在空转，要查中断。
