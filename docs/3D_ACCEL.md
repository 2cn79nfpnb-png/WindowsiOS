# 3D 加速：能不能做、做了给谁用、要写多少代码

先给结论，再给架构。文档里所有"可行"都指**能在 iOS 上实现**，不代表已经实现。

## 0. 先把"3D 加速"拆成四件事

很多人把下面四件事统称 3D，实际是完全不同的四条技术路线，成本差一个数量级：

| 层 | 具体含义 | 客户机需要什么 | 宿主需要什么 |
|---|---|---|---|
| A. 显示/合成 | 分辨率可变、光标硬件叠加、脏区传输、少一次拷贝 | 显示驱动（Windows DOD / Linux DRM） | virtio-gpu 2D 设备 |
| B. GL/Vulkan 直通 | 客户机里 `glxinfo` / `vulkaninfo` 能报出真 GPU | virtio-gpu DRM + virgl/venus（**只有 Linux 有**） | virglrenderer + GLES/Vulkan 后端 |
| C. D3D 硬件加速 | Windows 里任务管理器能看到 GPU、游戏能跑 | WDDM KMD + D3D UMD（需要签名） | GPU 分区 / dxgkrnl 级半虚拟化 |
| D. 视频硬解 | 1080p/4K 播放不吃 CPU | virtio-video 或 VA-API 驱动（**只有 Linux 有**） | VideoToolbox |

本项目现在的状态是：**A 类已落地 virtio-gpu 2D P1 设备**（`devices/virtio_gpu.c`，PCI `1af4:1050`，control + cursor 两队列），ramfb 保留为 UEFI GOP 与无驱动兜底；B（virgl/venus GL/Vulkan）、C（D3D 硬件加速）、D（视频硬解）全都没有。

## 1. 结论矩阵

| 目标 | iOS 上可行 | 手段 | 粗估工作量 | 对本项目用户的价值 |
|---|---|---|---|---|
| Windows 里 D3D 硬件加速 | **不可行** | 见 §2 | 团队年 | — |
| Windows 里 2D 显示加速（改分辨率、光标、脏区） | 可行 | virtio-gpu 2D + `viogpudo`（virtio-win 自带 DOD 驱动） | 1200–1800 行 C | 中：能改分辨率、少拷一次 |
| Linux 客户机 GL | 可行 | virtio-gpu-gl + virglrenderer + ANGLE→Metal | 2500–3500 行 + 交叉编译 | 高（但用户现在跑的是 Windows） |
| Linux 客户机 Vulkan | 可行但脆 | venus + MoltenVK | 在上一行基础上 +40% | 低 |
| Linux 客户机视频硬解 | 可行 | virtio-video + VideoToolbox | 1500 行 + 驱动适配 | 中 |
| Windows 视频硬解 | **不可行** | 无 virtio-video 的 Windows 驱动 | — | — |

一句话：**3D 加速这件事，对"在这个 App 里跑 Windows"的用户收益是 0，对"跑 Linux 桌面"的用户收益很大。** 现在这个项目的定位是前者，所以优先级应该排在翻译器和 I/O 之后。

## 2. 为什么 Windows 的 3D 在 iOS 上物理不通

Windows 的图形栈只认一种东西：**WDDM 适配器**。要让它出现，必须同时具备：

1. **内核态显示微端口驱动（KMD）**：实现 `DxgkDdiAddDevice` / `DxgkDdiStartDevice` / `DxgkDdiSubmitCommand` 一整套，由 Windows 内核加载，需要 **EV 证书签名 + 微软 attestation/WHQL**；未签名的驱动在零售 Windows 上直接拒绝加载（除非客户机开测试签名模式，而 Win11 ARM64 默认要求 Secure Boot）。
2. **用户态 D3D UMD**：把 D3D11/12 的命令翻译成宿主能懂的东西。WSL 的 `d3d10umd` 就是干这个的，但它依赖 **dxgkrnl 的 GPU 半虚拟化通道（`/dev/dxg`）**，而那条通道的主机侧是 Hyper-V 的 GPU 分区（GPU-P）——需要把物理 GPU 切分成虚拟功能暴露给虚拟机。
3. **宿主能把 GPU 以 WDDM 语义暴露出来**：iOS 沙箱里没有 hypervisor framework 给第三方 App 用，Metal 也不能被映射成 WDDM 适配器。

三条缺一条都做不成，而第三条在 iOS 上无解。因此：

- **UTM 的 Windows 客户机也没有 3D**，它只是把 QEMU 的 virtio-gpu-gl 编进去了，Windows 侧没有驱动去用。
- Windows 现有的"软件 3D"是 WARP（D3D11/12 的多线程 SIMD 光栅器），这也是本项目现在实际走的路径，跑 DWM 合成和简单 UI 够用，跑游戏不行。
- 想给 iOS 上的 Windows 上 GPU，唯一现实答案是**串流**（局域网 PC + Moonlight/RDP）。

## 3. 如果要做：virtio-gpu 的完整分层

先把设备写出来，任何 3D 都挂在它上面。这也是 UTM/QEMU 的结构，可以直接照规范实现（virtio 1.2 第 5 章）。

### 3.1 设备层（`devices/virtio_gpu.c`，已落地 P1）

- PCI：`1af4:1050`（modern virtio-gpu，device type 16），两个 virtqueue：control queue（index 0）+ cursor queue（index 1）。
- feature bits：仅 `VIRTIO_F_VERSION_1`；**未提供** VIRGL / EDID / RESOURCE_UUID / RESOURCE_BLOB / CONTEXT_INIT。
- 命令集实现状态：

| 命令 | 用途 | 状态 |
|---|---|---|
| `GET_DISPLAY_INFO` | 返回 scanout 尺寸（默认 1280×720，跟随 fb 几何） | ✅ P1 |
| `RESOURCE_CREATE_2D` / `RESOURCE_UNREF` | 分配宿主线性缓冲（w×h×4，stride=w×4） | ✅ P1 |
| `RESOURCE_ATTACH_BACKING` / `DETACH` | 客户机 SG 列表 pin 进资源（最多 32 段） | ✅ P1 |
| `SET_SCANOUT` | 绑定 scanout → 资源，切换 fb 宿主缓冲 | ✅ P1 |
| `TRANSFER_TO_HOST_2D` | 脏区按行从 backing SG 拷入宿主缓冲 | ✅ P1 |
| `RESOURCE_FLUSH` | 标记呈现（presenter 轮询帧缓冲，无需额外动作） | ✅ P1 |
| `UPDATE_CURSOR` / `MOVE_CURSOR` | 光标队列，回 NODATA（无硬件叠加层） | ✅ 占位 |
| `CTX_CREATE` / `CTX_DESTROY` | virgl 上下文 | ❌ 返回 `ERR_UNSPEC` |
| `RESOURCE_CREATE_3D` | 3D 资源（纹理/RT） | ❌ 返回 `ERR_UNSPEC` |
| `SUBMIT_3D` | virgl 命令流 | ❌ 返回 `ERR_UNSPEC` |
| `TRANSFER_TO_HOST_3D` | 3D 资源回读 | ❌ 返回 `ERR_UNSPEC` |
| `RESOURCE_MAP_BLOB` / `UNMAP_BLOB` | host-visible 大资源（零拷贝） | ❌ 未做 |

宿主侧 2D 资源即线性缓冲，脏区扫描直接复用 `fb_tiles` 瓦片哈希；`SET_SCANOUT` 之后 Metal presenter 读的是 GPU 资源缓冲，不再走 ramfb 客户机内存。

### 3.2 宿主渲染层

- **2D**：直接用 Metal 纹理，`TRANSFER_TO_HOST_2D` 走 `replaceRegion`（现成的脏区瓦片逻辑可以直接复用）。
- **3D**：`virglrenderer` 的 `vrend` 需要一个 GLES 3.1 上下文；iOS 上没有 EGL，要用 **ANGLE（GLES→Metal）** 或者直接改 vrend 后端接 Metal。ANGLE 的 iOS 支持是现成的（Chromium 在用），这是阻力最小的路。
- **Vulkan**：`venus`（virglrenderer 的 Vulkan 编码器）+ `MoltenVK`，链路更长，先不做。
- **同步**：virgl 的 fence 映射到 virtio-gpu 的 fence（`VIRTIO_GPU_CMD_SUBMIT_3D` 带 fence id，宿主完成后写回 + 中断）。iOS 侧用 `MTLCommandBuffer addCompletedHandler` 触发。
- **内存**：优先用 `RESOURCE_BLOB` + `MAP_BLOB` 让宿主直接映射客户机物理页（iOS 统一内存，省的拷贝很可观）；不支持时退回 attach backing + 显式 transfer。

### 3.3 客户机侧（决定了"给谁用"）

| 客户机 | 需要的驱动 | 现状 |
|---|---|---|
| Linux | 内核 `virtio_gpu` + Mesa `virgl` | 现成，装个 Mesa 就能跑 |
| Windows | `viogpudo`（virtio-win 的 DOD） | 只有 2D：能改分辨率、有光标，无 3D |
| Windows | WDDM 3D 驱动 | 不存在，见 §2 |

## 4. 真正值得先做的两件事（如果一定要动图形）

1. **virtio-gpu 2D + EDID，替掉 ramfb**
   收益是可量化且立刻能感知的：分辨率不再被 UEFI GOP 钉死（现在多半是 1024×768 或 1920×1080 之一），可以按屏幕比例给 1280×720 / 1600×900，像素填充量直接降；`TRANSFER_TO_HOST_2D` 天然带脏区语义，比现在的整帧 `replaceRegion` 更省；还能少一次"ramfb 内存 → 纹理"的全量拷贝。代价是要让 Windows 认 `viogpudo`，驱动的 INF 要签（virtio-win 的驱动是 Red Hat 签过的，可以直接用，这点比自己写 KMD 便宜得多）。
2. **视频硬解（仅 Linux 客户机）**
   `virtio-video` → VideoToolbox，把 H.264/HEVC 解码从 CPU 挪走。对本项目意义有限（客户机是 Windows），但如果以后支持 Linux 桌面，这是唯一能让"看视频"从不可用变可用的改动。

## 5. 性能预期（假设真做出来）

| 项 | 预期 |
|---|---|
| GLES 3.0 级填充率 | A18/A19 GPU 理论 1.5–2 TFLOPS，经 ANGLE→Metal 与 vrend 两层翻译，实际可用约 55–75% |
| 1080p 简单 3D 场景 | 30–60 fps 可期 |
| 复杂场景 / MSAA | 不建议，带宽与翻译开销都吃紧 |
| 与 CPU 争抢 | 翻译器是纯 CPU 密集，GPU 起来后内存带宽会成为新瓶颈（统一内存） |

## 6. 分阶段与验证手段

| 阶段 | 内容 | 能否在本机（x86_64 Linux 无 iOS）验证 |
|---|---|---|
| P0 | virtqueue 解析、命令结构体、错误路径 | 能：纯 C 单测，喂构造好的 descriptor chain |
| P1 | 2D 资源 + scanout + transfer | 部分：可用 virglrenderer 的 `vtest` 服务回放命令；Metal 部分只能静态检查 |
| P2 | virgl 上下文 + SUBMIT_3D | 部分：virglrenderer 本身可编，用 vtest 跑命令流 |
| P3 | blob resource / 零拷贝 | 不能，必须在真机上 |
| P4 | venus / Vulkan | 不能，链路太长 |

## 7. 风险清单

| 风险 | 影响 | 缓解 |
|---|---|---|
| ANGLE 在 iOS 上的 GLES 版本/扩展不全 | vrend 初始化失败 | 先探测扩展，降级到 GLES 3.0；失败就整体关闭 3D，退回 2D |
| iOS 上无法创建共享纹理给外部进程 | blob 零拷贝做不了 | 退回 attach backing + transfer |
| virgl 命令流与 vrend 版本不匹配 | 黑屏/崩溃 | 固定 virglrenderer 版本，guest Mesa 版本配对 |
| Windows DOD 驱动签名/安装策略 | 分辨率改不了 | 用 virtio-win 官方签名驱动，别自签 |
| 工作量吞掉主线 | 翻译器优化停滞 | 3D 全程走编译开关，默认关闭，不阻塞主分支 |

## 8. 一句话总结

**能给 Windows 的只有 2D；能给 Linux 的才是 3D。** 任何声称"iOS 上 Windows 有 3D 加速"的说法，要么是在说串流，要么是在说 WARP 软件渲染。真要动手，先写 virtio-gpu 2D，把分辨率与拷贝路径理顺；virgl 是给 Linux 客户机准备的后手，不是 Windows 的救命稻草。
