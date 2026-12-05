# BOTWRecompMobile 跨平台（Android / macOS / iOS）移植方案与实施计划

> **文档状态**：方案规划 v2（已纳入上游 `/Volumes/MacOS_External_SSD/LASRecomp` v0.6.2 可复用成果；尚未开始代码实施）  
> **审计基准**：`BOTWRecompMobile` `37a5d50`（`0.6.4-beta`）+ 上游参考 `LASRecomp` `68fae109`（`v0.6.2`，同源 **MIT 许可**）  
> **兼容目标**：**Android（既有能力零回归） + macOS（Apple Silicon `arm64`） + iPhone / iPad（iOS `arm64`）** 三端长期共存

---

## 1. 已确认的核心技术决策

| 决策维度 | 最终方案 | 说明 |
|---|---|---|
| **多端兼容原则** | **Android / macOS / iOS 三端共存** | 所有跨平台解耦均通过特性宏与抽象接口实现，严禁破坏 Android 现有的 Gradle/NDK 构建、Vulkan/Turnip/Mali 渲染、Native Mode、LSFG、Java 壳层与自动化测试。 |
| **上游资产借用** | **深度借用 `LASRecomp` v0.6.2（MIT）成熟 Apple 移植** | 两个仓库共享同一祖先引擎且均为 MIT 许可；直接移植 `LASRecomp` 已在 Mac / iPhone 15 Pro / iPad Pro M4（iOS 26.5 & 27.x）验证通过的平台层、原生 Metal+MetalFX 渲染基座、异步渲染队列及构建/打包脚本，**总工期由 12–14 周压缩至约 5–6.5 周**。 |
| **实施顺序** | **M0 解耦 → M1 macOS → M2 iPhone** | 先完成三端宏解耦与公共缺陷修复，再基于 `LASRecomp` Metal 基座嫁接 BOTW 专属图形修复并点亮 macOS，最后落地 iPhone 5.25 GB 动态窗口、AOT 打包与触控适配。 |
| **图形后端** | **直接实现原生 Metal + MetalFX（无 MoltenVK 过渡）** | 以 `LASRecomp` 的 `metal.m`（2,586 行）+ `renderer.m`（6,440 行，剔除 ~1,400 行 LAS 专属天气/雪景后约 5,000 行）+ `rqueue.c`（564 行）为基座，嫁接 BOTW 0.6.4-beta 全部渲染特性与 `maxwell/translate.c` MSL 补丁；彻底免除 `shaderc` / `MoltenVK` / `SPIRV-Cross`。 |
| **CPU 执行模式** | **Apple 端锁定 Recompiled Mode（免 JIT）** | Android 保留 Recompiled + Native 双模式；macOS 支持本机或宿主端编译 `botwgame.dylib`；**iPhone 采用 Mac 宿主端 AOT 编译 + `--dyn-base` + `BOTWGame.framework`（或静态 `libbotwgame.a`）个人证书/Xcode 签名装机，零 JIT 依赖**（并预留 `LASRecomp` 的 `.botwkit` 桌面导出 `.ipa` 扩展能力）。 |
| **iPhone 机型与纹理策略** | **推荐 8 GB RAM 机型，兼容低内存模式 6 GB 机型** | **重大发现**：iPhone 15 Pro / 16 / 17 系列（Apple9+ 8 GB 机型）及 Apple Silicon Mac 的 Metal 原生支持硬件 BC1–BC7（`supportsBCTextureCompression == YES`），**零纹理转码开销**；对不支持 BC 的 6 GB 机型（iPhone 13 Pro/14/15），接入 BOTW 既有的 `bc1_astc.c`（BC1/3/5→ASTC 4×4）+ `bcdec.h` + `BcShadow` 自动回退与低内存模式。 |
| **iOS 地址空间与证书门槛** | **采用 `LASRecomp` 实测 5.25 GB 紧凑 Guest 窗口** | 经逐项核验，BOTW 全量区域可放入 **5.25 GB** 窗口，**不再强制依赖需付费开发者账号的 `extended-virtual-addressing`**，仅凭**免费个人 Apple 账号**即可签名的 `increased-memory-limit` 即可在 iOS 26/27 稳定占位！ |
| **Co-op 联机** | **保留完整游戏联机同步，首版跳过语音聊天** | 保留 `coop.c`、`coop_net.c`、`coop_session.c`、`coop_save.c`、`coop_overlay.c` 及局域网/STUN/PC（SavageWind Co-op 0.3.5）互通；跳过依赖 Android Java + BouncyCastle 的语音聊天栈（`CoopVoice*.java`），仅在 Android 保留。 |
| **过场动画解码** | **动态链接 FFmpeg（LGPL-2.1）** | 复用 `runtime/hle/movie.c` + `LASRecomp` 的 `build_deps_macos.sh`（已是动态 LGPL FFmpeg 9.0.2）；将 `build_deps_ios.sh` 中的 FFmpeg 改为 `--enable-shared` 并在 `bundle_ios.sh` 包装为动态 `Frameworks/libav*.framework` 内嵌签名。 |
| **帧生成 / 驱动工具** | **Apple 端禁用 LSFG 与 `libadrenotools`** | LSFG（GPL-3.0）与 `libadrenotools` 仅保留于 Android；`LASRecomp` 的 `runtime/nvn/interp.c` 为 100% 游戏无关、纯 MIT 许可的原生 Metal 帧生成，可作为后期可选增强保留挂钩。 |

---

## 2. 上游 `LASRecomp` v0.6.2 可借用资产全景审计

`BOTWRecompMobile` 于 `c10ad4c` 分叉自 `LASRecomp`，并在 `4bd6f946`（2026-10-22）删除了当时的旧桌面端文件（旧 `metal.m` 1,182 行、`renderer.m` 2,596 行、`macos.c` 169 行）。此后上游 `LASRecomp` v0.6.2 持续迭代并完成了完整的 macOS + iOS（16.4–27.x）实机移植，提供了三大块极高复用价值的 MIT 资产：

### 2.1 可直接借用 / 少量改名即可复用的模块

| 类别 | `LASRecomp` 源文件 | 行数 | 解决的核心问题 | 移植到 BOTW 的调整 |
|---|---|---|---|---|
| **Darwin 共享核心** | `runtime/platform/darwin_common.h` | 177 | `mach_absolute_time`、`mach_wait_until`、`task_info(TASK_VM_INFO).phys_footprint`、`THREAD_TIME_CONSTRAINT_POLICY` + `_check`、QoS 核偏好（prio ≤44 走 `USER_INTERACTIVE`）、`dladdr`/`backtrace`、Darwin `SIGSEGV/SIGBUS/SIGILL/SIGABRT` 处理、`nftw` 删树 | 直接复用；补入 BOTW 的 `null_read` 空页容错（检查 `SIGSEGV \| SIGBUS` + `__es.__esr`）、`plat_write_tracking_enable`/`plat_write_prepare` 空实现与信号栈回收 |
| **macOS 宿主层** | `runtime/platform/macos.c` | 130 | `mach_vm_allocate(FIXED / OVERWRITE)`、`.app` 日志重定向、`CFUserNotificationDisplayAlert`、`posix_spawn` 进程组、`plat_exec`、Rosetta 探测 | 直接复用（改应用名 `"BOTW Recomp"`） |
| **iOS 宿主层** | `runtime/platform/ios.c` | 236 | `plat_place_guest()`（`vm_region_recurse_64` 1 GB 对齐最优空洞 + `vm_report()` 诊断）、**`plat_ios_memory_entitled()`**（运行时 `dlopen(Security.framework)` 探测 `increased-memory-limit` 是否被 SideStore 剥离）、`memory_limit()`（`os_proc_available_memory() + phys_footprint`）、主线程弹窗 | 直接复用（删去 L115–117 的 `LARECOMP_IOS_PYTEST` 3 行） |
| **iOS 文件与书签** | `runtime/platform/ios_bookmark.m`<br>`runtime/platform/ios_picker.m`<br>`runtime/platform/ios_sdl.h`<br>`runtime/platform/ios_prompt.m` | 137<br>124<br>30<br>89 | Security-Scoped Bookmarks 持久化（含 `.Trash` 过滤、iCloud 卸载检测、Files 路径面包屑）；用宏把 `SDL_ShowOpenFolderDialog`/`FileDialog`/`SDL_OpenURL`（`shareddocuments://`）透明映射到 `UIDocumentPickerViewController`；原生 `UIAlertController` 输入框（适合 Co-op 邀请码粘贴） | 几乎 100% 原样复用，令桌面版 `launcher.mm` 对话框在 iOS 上直接工作！ |
| **iOS UIKit 胶水与权限** | `runtime/platform/ios_glue.m`<br>`runtime/platform/ios.entitlements`<br>`runtime/platform/posix_log.h`<br>`runtime/ui/mobile/touch_safe.h` | 140<br>11<br>148<br>36 | `plat_touch_tablet`、`plat_ios_documents`/`bundle_dir`/`os_version`、桌面长按快捷项（**一键开关 Metal HUD** `MTL_HUD_ENABLED=1`）、`increased-memory-limit` 权限模板、5 份轮转日志 + 抬升 macOS 256 FD 上限至 10240、灵动岛非对称安全区计算 | 复用全部基础设施；`ios_glue.m` 移除 LAS 种子快捷项枚举；`ios.entitlements` 增补 Co-op 局域网 `com.apple.developer.networking.multicast` |
| **Metal 异步渲染队列** | `runtime/nvn/rqueue.{c,h}` | 628 | 后端无关异步渲染线程（`IT_EXEC`/`IT_PRESENT`/`IT_DESTROY`/`IT_UPLOAD`/`IT_FLUSH`）、每项自动 `objc_autoreleasePoolPush/Pop`、渲染挂起看门狗 `rq_watch` | 专供 Metal 后端使用，**不动 Android 的 `vulkan/async.c`**；补充 BOTW 命令列表快照与异步槽位栅栏支持 |
| **原生 Metal + MetalFX 基座** | `runtime/nvn/metal.m`<br>`runtime/nvn/renderer.m` | 2,586<br>6,440 | `CAMetalLayer`、`supportsBCTextureCompression` 探测、**`MTLFXSpatialScaler`（macOS + iOS）**、**SMAA 1x MSL**、**`MTLBinaryArchive` 管线磁盘缓存**、**`SMAP_BUFFER_INDEX 22` + `array<sampler, 16>` 突破 16 采样器上限**、`RangeState` 存储缓冲写监控、RT 反馈快照、`presentDrawable:atTime:` 防 30 fps 锁频、`SDL_AddEventWatch` 后台立即暂停、`NSProcessInfoThermalState` 温控、`CADisplayLink` ProMotion 120 Hz、Metal HUD 实时开关 | 剔除 ~1,400 行 LAS 专属天气/雪景/换色/随机化代码，嫁接第 4.2 节 BOTW 专属 12 项图形特性 |
| **构建、依赖与无 Xcode 打包脚本** | `Makefile`<br>`tools/build_deps_macos.sh`<br>`tools/build_deps_ios.sh`<br>`tools/bundle_macos.sh` + `make_dmg.sh`<br>`tools/bundle_ios.sh`<br>`tools/patches/SDL3-3.4.18-ios27-orientation.patch`<br>`tools/test_shaders.m` / `smoke_macos_app.py` / `test_ios_sim.sh` | ~1,420 | 完整 `PLATFORM=macos/ios` 编译规则、macOS 动态 SDL3 + 动态 LGPL FFmpeg 9.0.2、iOS SDL3（含 **iOS 27 横竖屏修复补丁**）+ FFmpeg、`otool -L` 递归框架打包与 `minos` 校验、无 Xcode 依赖的 iOS `.app`/`.ipa` 打包与 `devicectl` 装机、MSL 离线编译自检与 Simulator 冒烟测试 | 删去 `build_deps_ios.sh` 中的嵌入式 Python/随机化依赖（L62–233）；将 iOS FFmpeg 改为 `--enable-shared` 并封装为 `Frameworks/libav*.framework` |
| **可选后期扩展** | `runtime/iosexport.{c,h}` + `zipfile.c` + `ios_kit.sh` + `ios-sdk/libSystem.B.tbd`<br>`runtime/nvn/interp.{c,h}` | 712<br>1,659 | ① `.botwkit` 桌面端（含 Win/Linux/Mac）交叉构建 `BOTWGame.framework` 并导出未签名 `.ipa`；② 100% 游戏无关的纯 MIT 原生 Metal 120 Hz 帧生成 | 不阻塞 M1/M2 首版；保留轻量钩子以便 M3 快速开启 |

### 2.2 严禁从 `LASRecomp` 照搬或覆盖的模块（防 BOTW 退化红线）

- **绝不覆盖 BOTW 既有 NVN 前端与通用组件**：必须保留 `BOTWRecompMobile` 的 `runtime/nvn/nvn.h`（NVN 55 **16 字节** `NvnTextureView`，LAS 的 `0x28` 字节会写坏 BOTW 堆头！）、`objects.c`（引用计数 + Swizzle 共享）、`cmdbuf.c`（shadow page 录制）、`tegra.c`（3D 仅深度平铺，缺之天空变棕）、`formats.c`、`bc1_astc.c`、`bcdec.h`、`output_scale.c`、`hle/framepace.c`、`hle/widescreen.c`、`hle/address_space.c`、`hle/setjmp.c`、`ui/touch_controls.mm`、`runtime/nvn/vulkan/*`。
- **绝不照搬 LAS 游戏专属代码**：`game_addresses/*`、LAS 专属 `hle/*.c`、随机化与换色/天气/雪景（`recolour*.c`、`weather*.c`、`rando.*`、`renderer.m` L3425–4226 & L4942–5555）、`ios_python.m` / `ios_pyproc.py` / BeeWare 嵌入式 Python。
- **绝不照搬 `LASRecomp` 的 `maxwell/translate.c` 全文**：应以 **`BOTWRecompMobile/runtime/nvn/maxwell/translate.c`（3,439 行）为基准**，只从 `LASRecomp` 移植 `SMAP_BUFFER_INDEX 22` 并修复 BOTW 独缺的 MSL 补丁（详阅第 4.1 节）。

---

## 3. 三端共存架构与公共缺陷修复

```mermaid
flowchart TD
    subgraph Core["跨平台核心层（Android / macOS / iOS 共享）"]
        CPU["Recompiled Guest C\n(tools/gen.py --simd asm)"]
        HOS["Horizon 内核 / IPC / 服务 / HLE\n(kernel / ipc / fs / audio / input / motion / movie)"]
        Coop["Co-op 联机同步\n(coop / coop_net / coop_session / coop_save)"]
        UI["SDL3 + Dear ImGui UI\n(launcher / menu / touch_controls / coop_menu)"]
        NVN["BOTW NVN 前端与公共算法\n(nvn.h / objects / cmdbuf / tegra / bc1_astc / maxwell)"]
    end

    subgraph GfxIf["渲染后端中立契约 (runtime/nvn/backend.h)"]
        IF["backend_* / renderer_* / gfx_*"]
    end

    subgraph Backends["平台原生图形后端（彻底隔离）"]
        VK["Android: runtime/nvn/vulkan/\n(Vulkan 1.1-1.3 / Turnip / Mali / async.c / LSFG)"]
        MTL["macOS & iOS: runtime/nvn/metal/\n(源自 LASRecomp metal.m + renderer.m + rqueue.c + BOTW 嫁接)"]
    end

    subgraph Plat["平台适配与 App 壳层"]
        AND["Android\n(platform/android.c + Java/Gradle + Voice + Native Mode)"]
        MAC["macOS\n(darwin_common.h + macos.c + AppKit + botwgame.dylib)"]
        IOS["iOS\n(darwin_common.h + ios.c + ios_picker/bookmark/glue/prompt.m + BOTWGame.framework)"]
    end

    CPU --> HOS
    HOS --> NVN
    HOS --> Coop
    UI --> IF
    NVN --> IF
    IF --> VK
    IF --> MTL
    VK --> AND
    MTL --> MAC
    MTL --> IOS
```

### 3.1 统一特性宏矩阵（替换宽泛的 `#ifdef __ANDROID__`）

在 `runtime/platform.h` 集中派生特性宏，避免移动端通用能力与 Android 强绑定：

| 特性宏 | Android | macOS (Apple Silicon) | iOS (iPhone / iPad) | 作用说明 |
|---|---|---|---|---|
| `BOTW_BACKEND_VULKAN` | `1` | `0` | `0` | 编译 `runtime/nvn/vulkan/`、`volk`、`VMA`、`shaderc`、`imgui_impl_vulkan` |
| `BOTW_BACKEND_METAL` | `0` | `1` | `1` | 编译 `runtime/nvn/metal/`（`metal.m`、`renderer.m`、`rqueue.c`）、`MetalFX`、`imgui_impl_metal` |
| `LARECOMP_DYN_BASE` | `1` | `0`（支持 `DYN_BASE=1` 开关） | `1`（**强制**） | 启用 `g_guest_lo` 动态 Guest 窗口与 `--dyn-base` 表重定位（与 `LASRecomp` 同名宏，便于合入） |
| `PLAT_IOS` / `PLAT_TOUCH` | `0` / `1` | `0` / `0` | `1` / `1` | 统一触控按钮（`touch_controls.mm`）、触控镜头（`touch_cam.c`）、陀螺仪方向适配与移动端 UI 布局 |
| `BOTW_NATIVE_EXEC` | `1` | `0` | `0` | 启用 `runtime/native.c` + `native_gate.S`（仅 Android） |
| `BOTW_ON_DEVICE_BUILD` | `1` | `1`（可选） | `0`（**禁止**） | 启用 `gamebuild.c` 本机编译游戏代码 |
| `BOTW_BC_TRANSCODE` | `1` | `0`（原生 BCn） | 运行时按 `supportsBCTextureCompression` 动态开关 | 8 GB Apple9+ iPhone 原生硬件 BCn；6 GB A15/A16 自动启用 `bc1_astc.c` + `bcdec.h` + `BcShadow` |
| `BOTW_CORE_TURNS` | `1` | `1` | `1` | 启用 `kernel.c` Core 0 协作轮转与 ARM64 并发修复 |
| `BOTW_VOICE_CHAT` | `1` | `0`（首版关闭） | `0`（首版关闭） | 控制 `coop_voice_wire.inc` 及语音 UI 入口 |
| `BOTW_LSFG` | 可选 `1/0` | `0`（**强制关闭**） | `0`（**强制关闭**） | GPL-3.0 帧生成，仅 Android 可选 |

### 3.2 统一渲染后端接口契约（`runtime/nvn/backend.h`）

建立 `runtime/nvn/backend.h` 收口所有跨模块渲染调用（`runtime/nvn/vulkan/` 仅补薄转发函数，零入侵 Android 核心逻辑）：
- **生命周期与执行**：`backend_init`, `backend_reset`, `backend_guest_memory_reset`, `backend_clear_window`, `backend_execute`, `backend_present`, `backend_represent`, `backend_texture_destroyed`, `backend_texture_view_format`, `backend_pool_written`, `backend_vsync_offset`, `ui_run`, `nvn_background`, `nvn_background_paused`。
- **纹理与同步查询**：`renderer_flush`, `renderer_sync`, `renderer_fence_seq`, `renderer_wait_seq`, `renderer_present_count`, `renderer_stats`, `renderer_origin_lower_left`, `renderer_format_is_depth/has_stencil/alpha_one`, `renderer_mark_gpu_owned`, `renderer_is_gpu_owned`, `renderer_texture_scalable`, `renderer_upload_rgba`, `renderer_get_scale/set_scale`, `renderer_get_scene_scale/set_scene_scale` 等。
- **从 `vk_*` 抽离的中立接口（`gfx_*`）**：
  - `gfx_imgui_texture_rgba`（供 `touch_controls.mm`、`ui_theme.mm`、`launcher.mm` 共享）
  - `gfx_scene_frame`, `gfx_low_ram`, `gfx_low_ram_auto`
  - `gfx_pace_frame`, `gfx_between_fps`, `gfx_display_hz`, `gfx_async_on`, `gfx_async_drain`, `gfx_async_call`, `gfx_slot_async_default`
  - `gfx_gpu_name`, `gfx_gpu_desc`, `gfx_frame_gpu_ms`, `gfx_frame_work_ms`, `gfx_pipelines`, `gfx_compiles_total`, `gfx_skipped_total`, `gfx_skipped_building_total`, `gfx_wd_enter`, `gfx_wd_leave`
  - `gfx_last_gmem_store_seq`, `gfx_last_writeback_seq`, `gfx_ubo_inline_mark`
- Android 专属 `vk_adreno_*` / `vk_driver_*` / `vk_turnip_*` / `vk_dyn_render_*` / `vk_fg_*` 留在 `#if BOTW_BACKEND_VULKAN` 内。

### 3.3 两个仓库共同存在、须在 M0 根治的 7 项基础缺陷

1. **Darwin 单调条件变量等待（两仓库均有缺口）**：`kernel.c` 在 Apple 上回退到 `CLOCK_REALTIME`，NTP 校时会引发假超时或永久卡死 → `#ifdef __APPLE__` 改用 `pthread_cond_timedwait_relative_np(cv, &g_klock, &rel_ts)`。
2. **宿主线程栈 256 MB 黑洞（iOS 致命）**：`runtime/kernel.c:626` 每线程 `256 MB`（BOTW ~45 线程 = **11.52 GB 虚拟地址**）→ 平台化配置（Android 不变，macOS 16–32 MB，iOS 4–8 MB）。
3. **macOS 47-bit 堆指针越界与 6 GB 内存放大**：`runtime/hle/heaps.c:78-82` 用 `posix_memalign` 返回宿主堆 47-bit 指针，违反 39-bit 与 `[GUEST_LO, GUEST_HI)` 校验 → 改为在 Guest 窗口内分配；6 GB iOS 默认 `unit_scale = 1`。
4. **Mach-O `ld64` 弱 `extern` 符号报错**：`tools/gamelib_entry.c:9-13`（27 个 `subsdk1..9_*`）及 `kernel.c:294` / `coop_net.c` / `bc_parallel.h` 在 `ld64` 下直接链接失败 → 按实际构建模块生成 `gamelib_entry.c`，其余提供默认弱定义或宏隔离。
5. **Darwin `SIGBUS` 与 BOTW `null_read` 空页容错**：`LASRecomp` 的 `darwin_common.h` 尚无 BOTW 解决希卡之石相机/磁力空指针崩溃的 `null_read()` → 在 Darwin 信号处理中统一捕获 `SIGSEGV | SIGBUS`，读取 `__ss.__x[0..28] / __fp / __lr / __pc` 与 `__es.__esr`（WnR bit 6），并修复每线程 1 MB 信号栈不回收的问题。
6. **Darwin `setjmp` 系统调用开销**：`hle/setjmp.c:55`、`tools/gen.py:46`、`kernel.c:218` 在 `__APPLE__` 下切换 `_setjmp`/`_longjmp`。
7. **杂项 Linux-ism 与编译瑕疵**：`kernel.c:448-541` Watchdog `SIGUSR2` 适配 Darwin `mcontext64` 与 `pthread_threadid_np`；开放 `#ifdef __ANDROID__` 内的 `kernel.c` 并发修复；清理 `bc_parallel.h`（`<sys/prctl.h>`/`sched_setaffinity`）、`objects.c`（`gettid()`）、`menu.mm:817`（`gfx_low_ram()`）、`coop_menu.mm:35`（`defined(__APPLE__)` + `en0`）、`coop_stun.inc`（过滤 `awdl0`/`llw0`）、`fopen(..., "re")`。

---

## 4. 原生 Metal + MetalFX 后端设计（基于 `LASRecomp` 嫁接 BOTW）

### 4.1 Maxwell → MSL 翻译器升级（以 BOTW `translate.c` 为基准）

`BOTWRecompMobile/runtime/nvn/maxwell/translate.c` 已包含 BOTW 专属的 `TLD4`/`TLD4S`、`LDS`/`STS`、`scaled_by_255`、局部内存裁剪、bindless 纹理、`RT_SINT`/`RT_UINT` 与 `maxwell_translate_bounded`。在其上完成以下 6 项精准补齐即可满足原生 Metal 需求：

1. **移植 `LASRecomp` 的 `SMAP_BUFFER_INDEX 22` + `MSL_MAX_SAMPLERS 16`**（`LASRecomp/runtime/nvn/maxwell/translate.c:3389-3393`）：当 `info->ntex > 16` 时发射 `constant uint *smap [[buffer(22)]], array<sampler, 16> ss [[sampler(0)]]`，配合 `renderer.m` 按不同采样器状态去重，突破 Metal 16 采样器限制（如遇极端单 Draw 超 16 种不同采样器状态，再以 Argument Buffers Tier 2 兜底）。
2. **修复 MSL `emit_tmml`（`translate.c:1189-1199`）**：将 `!c->glsl` 桩代码替换为 Metal 原生 `t<slot>.calculate_clamped_lod(s<slot>, uv)` / `calculate_unclamped_lod`，输出无符号 24.8 定点（`uint(max(lod * 256.0f, 0.0f))`），确保 BOTW 光束、粒子与地形 mip LOD 正确。
3. **补齐 VS `1/256` 纹素舍入与 Gather `1/256 + 0.25` 偏移**（`9c3a0f3`、`1ff912a`）：将 GLSL 路径的两个 BOTW 地形/草地修复镜像到 MSL 采样与 Gather 代码生成中。
4. **补齐 VS `rscale` 与缩放 `TXQ`**（`translate.c:604, 1351, 3337`）：允许 MSL 顶点着色器绑定 `buffer(18)` `rscale`，使 BOTW 内部渲染分辨率缩放完全正确。
5. **开启结构化控制流（可选高收益优化）**：解除 `translate.c:3242` 的 `c->glsl` 限制，使 MSL 同步受益于 `maxwell_static_stacks` + `maxwell_structured` + `maxwell_brx_window`，大幅缩短 Apple GPU 管线编译耗时并降低寄存器压力。
6. **完善整型纹理声明**：按 `ShaderTexture` 类型支持 `texture*<uint>` / `texture*<int>`。

### 4.2 基于 `LASRecomp` `metal.m` + `renderer.m` + `rqueue.c` 的 BOTW 12 项精确嫁接清单

将 `LASRecomp` 的 `metal.m`、`renderer.m`、`rqueue.{c,h}` 移入 `runtime/nvn/metal/`，剔除 LAS 专属换色/天气/雪景/随机化后，逐项嫁接 BOTW `0.6.4-beta` 必需能力：

1. **对齐 BOTW `NvnTexture` / 16-byte `NvnTextureView`**：适配 BOTW `nvn.h` 的 16 字节视图布局、引用计数与 Swizzle 共享（`a2ce055`、`fca95c1`），对接 `backend_texture_view_format()` 标记 `MTLTextureUsagePixelFormatView`。
2. **补齐 4 个缺失的 NVN 命令码**：
   - `CMD_BIND_TEXTURES_DEFERRED`（`ffcb3ca`，BOTW 1.8.2/1.9.0 世界光照必选）
   - `CMD_SET_DEPTH_CLAMP`（`66d40a9`，接入 `MTLDepthClipModeClamp/Clip` 替代 LAS 硬编码 `shadow_clamp`，修神庙太阳阴影漏光）
   - `CMD_BARRIER`（冲刷 RT 反馈快照并插入 Metal 屏障）
   - `CMD_SET_LINE_WIDTH` / `CMD_SET_POINT_SIZE`
3. **补齐 Bindless 纹理句柄解析**：移植 BOTW `exec.c:4625–4633` 的 `st_->bindless` 查表逻辑。
4. **线性地形高度图（`flags & 0x40`）与线性 RT GPU→CPU 回写**：
   - `flags & 0x40` 按 128 字节对齐线性上传，且每帧检测 CPU 写入（修快速传送后地形拉丝“窗帘”）。
   - 线性渲染目标在 Draw 后写回 Guest 内存、在 `MTLLoadActionLoad` 前从 Guest 内存上传（修 **林克与 NPC 沉入地面**！）。
5. **3D 纹理渲染目标与体噪声上传**：设置 `rp.colorAttachments[i].depthPlane = layer` 并预上传 3D mip 内容（修快速传送溶解与暂停菜单背景模糊）。
6. **BOTW 内部渲染分辨率（`RS_SCENE`）+ MetalFX 最佳插入点**：
   - 用 BOTW `RS_SCENE`（1600×900 / 1280×720）替代 LAS 的 `tex_ao`/`tex_shadow` 启发式分类。
   - 将 `MTLFXSpatialScaler`（macOS 13+ / iOS 16+）部署在 BOTW `scene_upscale` 节点（UI 合成之前），保证 **3D 世界经 MetalFX 锐利上采样，同时菜单/字幕/小地图以屏幕原生分辨率直出**。
7. **BOTW 宽屏 UI 矩形补丁**：移植 `up_patch` / `up_patch_frag` 对接 BOTW `hle/widescreen.c`。
8. **双轨 BC 纹理策略（超越 `LASRecomp` 的 iPhone 6 GB 兼容）**：
   - 运行时检测 `dev.supportsBCTextureCompression`：
     - **`YES`（所有 Apple Silicon Mac、M 系列 iPad、iPhone 15 Pro / 16 / 17 等 Apple9+ 8 GB 机型）**：**原生硬件 BC1–BC7 零开销直传**！
     - **`NO`（iPhone 13 Pro / 14 / 14 Pro / 15 等 A15/A16 6 GB 机型）**：**不报错退出**，自动走 BOTW 现有的 `bc1_astc.c`（BC1/BC3/BC5_UNORM → `MTLPixelFormatASTC_4x4_LDR`/`sRGB`）+ `bcdec.h`（BC4→R8、BC5_SNORM→RG8_SNORM、BC2/7→RGBA8）并行解码 + `BcShadow` GPU 写 BC4 回读！
9. **macOS 16-bit 打包格式展开**：macOS Metal 不支持 `ABGR4Unorm`/`B5G6R5Unorm`/`A1BGR5Unorm`，在 `metal.m` 上传路径补 CPU 展开至 `RGBA8Unorm`（iOS 走原生硬件）。
10. **6 GB iPhone `maxBufferLength` 分块兜底与内存警告回收**：
    - 当 `dev.maxBufferLength >= HEAP_MAX`（macOS 与 8 GB iPhone 15 Pro+ 已验证通过）时，单 `g_guest_buffer` 零拷贝覆盖 3.25 GB 堆；若 6 GB 机型 `maxBufferLength < HEAP_MAX`，切换 512 MB/1 GB 等宽分块 `newBufferWithBytesNoCopy:`。
    - 监听 `UIApplicationDidReceiveMemoryWarningNotification` / `SDL_EVENT_LOW_MEMORY` 与 `os_proc_available_memory()`，主动释放非活跃纹理并对 Guest 纹理源页执行 16 KB 对齐的 `MADV_FREE_REUSABLE`。
11. **命令列表快照与异步槽位同步**：在 `rqueue.c` 入队时复用 BOTW 的提交快照策略，防止 BOTW 复写控制内存导致渲染线程竞争。
12. **保留 `LASRecomp` 的 4 项实机防坑机制**：
    - `SDL_AddEventWatch` 立即响应 `SDL_EVENT_WILL_ENTER_BACKGROUND`（停音频、停 Metal 提交、保存设置，防 iOS 后台绘制崩溃）。
    - `presentDrawable:atTime:` 单帧截止时间（防 Apple GPU 掉频锁死 30 fps）。
    - `MTLBinaryArchive` 管线磁盘缓存 + `NSProcessInfoThermalStateDidChangeNotification` 温控通知对接 `framepace_thermal_sample`。
    - 保留 `interp.c` 的轻量钩子位，便于 M3 无缝扩展原生 Metal 120 Hz 帧生成。

---

## 5. 5.25 GB iOS 虚拟地址布局、免 JIT 打包与动态 FFmpeg

### 5.1 5.25 GB 紧凑 Guest 窗口（经逐项核验适配 BOTW 全版本）

借鉴 `LASRecomp/runtime/rt.h`（L50–90）与 `ios.c`（L168–206），iOS（`LARECOMP_DYN_BASE=1`）采用 **5.25 GB 紧凑布局**（Android 保持原有 12.5 GB 布局不变，macOS 默认固定 `0x70_0000_0000` 并支持 `DYN_BASE=1` 测试）：

| 区域 | 相对 `GUEST_LO` 偏移 | 大小 | BOTW 兼容性核验 |
|---|---|---|---|
| `MAIN_BASE` | `+0x0000_0000` | 64 MB | BOTW `main`（v1.0.0~v1.9.0 均 ~35–50 MB）+ 代码 Mod `subsdkN` 充足 |
| `SDK_BASE` | `+0x0400_0000` | 64 MB | 与 BOTW 现有 `SDK_BASE` 偏移一致（`sdk` < 16 MB） |
| `HLE_BASE` / `TLS_BASE` | `+0x0800_0000` / `+0x0900_0000` | 各 1 MB | 完全满足 `MAX_HLE=4096` 与 `GetInfo(20)` |
| `HLE_HEAP` | `+0x0A00_0000` | 224 MB（`0x0E00_0000`） | 与 BOTW 原尺寸完全一致（同时承接 `heaps.c` 窗口内 UnitHeap） |
| `HEAP_BASE` | `+0x1800_0000` | **3.25 GB**（`0xD000_0000`） | 与 BOTW `HEAP_MAX` 及 `GetInfo(6)=0xCD50_0000` 完全一致 |
| `GUEST_STACK_BASE` | `+0xE800_0000` | **1 GB**（`0x4000_0000`） | 与 BOTW `kernel.h:12` 完全一致 |
| `ALIAS_BASE` | `+0x1_3000_0000` | **512 MB**（可扩至 640 MB） | BOTW `AddressSpaceAllocator` 与 `svcMapMemory` 实测需求仅数十 MB |
| **窗口总计** | **`0x0000_0000 .. 0x1_5000_0000`** | **5.25 GB** | **仅凭免费个人账号的 `increased-memory-limit` 即可拿到 52 GB 可用空洞（iOS 26.5/27.x 实测通过）！** |

### 5.2 内存预算与 Jetsam 治理（8 GB 主力 / 6 GB 低内存）

- **8 GB RAM iPhone（iPhone 15 Pro / 16 / 16 Pro / 17 系列）**：启用 `increased-memory-limit` + `GCSupportsGameMode`（iOS 18+ 游戏模式会动态抬高 Jetsam 上限）；原生硬件 BC1–BC7 + 单 `MTLBuffer` 零拷贝；预计 Dirty Footprint 峰值 **~2.5–3.5 GB**（Jetsam 上限 ~5–6 GB），余量充裕。
- **6 GB RAM iPhone（iPhone 13 Pro / 14 / 14 Pro / 15）**：自动识别 `hw.memsize <= 6 GB` → 开启低内存模式（720p 内部分辨率 + MetalFX 上采样、`unit_scale = 1`、BC1/3/5→ASTC 4×4、4 MB 宿主线程栈、16 KB `MADV_FREE_REUSABLE` 积极回收 guest 纹理备份）；预计峰值控制在 **~2.2–2.9 GB**（Jetsam 上限 ~3.0–3.8 GB）。
- **权限丢失自检**：复用 `LASRecomp` 的 `plat_ios_memory_entitled()`，当用户使用的侧载工具剥离了 `increased-memory-limit` 时在启动页明确告警并提示修复方案。

### 5.3 免 JIT 构建形态与动态链接 FFmpeg

1. **iOS AOT 构建与签名（复用并增强 `LASRecomp` `Makefile` + `tools/bundle_ios.sh`）**：
   - 在用户的 Mac 上执行一键构建脚本：`apple/ios/build_ios.sh <exefs_dir>`（内部调用 `tools/gen.py --simd asm --dyn-base` → `xcrun -sdk iphoneos clang -arch arm64` 按 `heavy.txt` 规则编译 → 产出 `BOTWGame.framework/BOTWGame` 动态框架，或可选静态链接 `libbotwgame.a`）。
   - 调用 `apple/ios/bundle_ios.sh` 组装 `BOTW Recomp.app`（支持直接 `TEAM_ID`/`PROFILE` 命令行签名 + `xcrun devicectl` 真机装机，也提供薄 Xcode Wrapper 工程方便个人免费证书一键 Run），输出个人专属 `.ipa`。
   - **后期平滑升级**：由于沿用 `BOTWGame.framework` 结构，M2 完成后可极低成本合入 `LASRecomp` 的 `iosexport.c` + `ios_kit.sh`，让桌面版 App 直接支持 `.botwkit` 一键导出 `.ipa`（连无 Mac 的用户也可生成并侧载）。
2. **动态链接 FFmpeg（macOS & iOS 一致满足 LGPL-2.1）**：
   - **macOS**：直接沿用 `LASRecomp/tools/build_deps_macos.sh` 的精简 LGPL FFmpeg 9.0.2 动态库（`--enable-shared --disable-static --install-name-dir='@rpath'`），经 `bundle_macos.sh` 自动收入 `Contents/Frameworks/`。
   - **iOS**：基于 `LASRecomp/tools/build_deps_ios.sh` 仅需修改约 20 行（去掉嵌入式 Python 段，把 FFmpeg 从 `--enable-static` 改为 `--enable-shared --disable-static --install-name-dir='@rpath'`），在 `bundle_ios.sh` 中将 `libavformat`/`libavcodec`/`libavutil`/`libswscale` 打包为标准 `Frameworks/libav*.framework` 并随主程序由内而外签名（主程序链接 `-Wl,-rpath,@executable_path/Frameworks`）。
3. **SDL3 关键补丁**：直接借用 `LASRecomp/tools/patches/SDL3-3.4.18-ios27-orientation.patch`，避免 iOS 27 横屏窗口出现竖屏画面的已知 Bug（SDL #16436）。

---

## 6. Co-op 联机同步（跳过语音）与原生壳策略

- **Co-op 游戏同步完整保留**：`coop.c`、`coop_net.c`、`coop_session.c`、`coop_save.c`、`coop_overlay.c`、`coop_menu.mm`、`coop_draw.mm` 三端共用，支持 Apple ↔ Android ↔ PC（SavageWind Co-op 0.3.5）互通。
  - 修复 `coop_menu.mm` 的 `defined(__APPLE__)` + `en0` 识别、`coop_stun.inc` 过滤 `awdl0`/`llw0`。
  - iOS 配置 `NSLocalNetworkUsageDescription` 与 `com.apple.developer.networking.multicast`。
  - 通过 `BOTW_VOICE_CHAT=0` 干净跳过 Android Java 语音聊天与 `libopus` 依赖。
- **iOS 文件与交互壳（几乎全量复用 `LASRecomp`）**：
  - 16 GB `romfs` 免复制就地读取：`ios_picker.m`（`UIDocumentPickerViewController`）+ `ios_bookmark.m`（Security-Scoped Bookmarks）+ `UIFileSharingEnabled` / `LSSupportsOpeningDocumentsInPlace`（支持“我的 iPhone”与外接 USB-C SSD，禁止/警告未下载的 iCloud Drive 文件夹）。
  - 触控与震动：保留 BOTW 自有的 `runtime/ui/touch_controls.mm`（解锁 `PLAT_TOUCH`），接入 `LASRecomp` 的 `touch_safe.h` 灵动岛安全区适配、SDL3 `GameController` + `CoreMotion` 陀螺仪（`motion.c` 已有 SDL 方向回退）与 `CoreHaptics` 机身震动。
  - 存档 ZIP 导入导出：复用 `LASRecomp` 的 `runtime/zipfile.c`（`miniz`）替代 Android Java `ZipInputStream`，保持 3 份自动备份能力。

---

## 7. 修订后的分阶段实施计划（M0 → M1 → M2，总计约 5–6.5 周）

> 相比从零编写原生 Metal 与 iOS 壳层（原预估 12–14 周），借用 `LASRecomp` v0.6.2 后预计**节省 7–8 周工程量**，研发重心聚焦在三端解耦与 BOTW 专属图形/内存嫁接。

```mermaid
flowchart LR
    M0["M0: 三端解耦与公共修复\n(1 周)"] --> M1A["M1a: 移植 LAS Apple 平台层\n+ MSL 补丁 + 依赖脚本\n(1 周)"]
    M1A --> M1B["M1b: 移植 LAS Metal/MetalFX 基座\n+ 嫁接 BOTW 12 项图形特性\n(2-2.5 周)"]
    M1B --> M1C["M1c: macOS 联调验收\n(0.5-1 周)"]
    M1C --> M2A["M2a: iOS 5.25GB 动态窗口\n+ AOT 打包与动态 FFmpeg\n(1 周)"]
    M2A --> M2B["M2b: iOS BC->ASTC / 触控\n+ 8GB & 6GB 真机压测\n(1-1.5 周)"]
```

### 阶段 M0：三端解耦与公共基础修复（预计 1 周）
1. 在 `runtime/platform.h` 建立第 3.1 节宏矩阵（`BOTW_BACKEND_VULKAN/METAL`、`LARECOMP_DYN_BASE`、`PLAT_IOS`、`PLAT_TOUCH`、`BOTW_CORE_TURNS`、`BOTW_VOICE_CHAT`），解开被 `#ifdef __ANDROID__` 误锁的跨平台逻辑。
2. 新增 `runtime/nvn/backend.h`，在 `runtime/nvn/vulkan/` 中补薄 `gfx_*` 转发函数，清理 `objects.c`、`coop_world.inc`、`runtime/ui/*.mm` 对 `vk_*` 的直接依赖。
3. 修复第 3.3 节 7 项公共缺陷：`kernel.c` Darwin `pthread_cond_timedwait_relative_np` + 可配宿主线程栈 + Watchdog Darwin 适配、`heaps.c` 窗口内分配、`_setjmp`/`_longjmp`、`tools/gamelib_entry.c` 动态生成、`analyze.py` 延迟导入 `capstone`、`bc_parallel.h`/`objects.c`/`coop_menu.mm`/`coop_stun.inc`/`menu.mm` 清理。
4. **验收**：Android `./gradlew assembleDebug` 与全部现有回归测试 100% 通过；公共核心代码通过 Apple Clang `arm64-apple-macos` 编译检查。

### 阶段 M1：macOS (Apple Silicon) 原生 Metal + MetalFX 完整可玩版（预计 3.5–4.5 周）
- **M1a（1 周）— 平台层、依赖与 MSL 升级**：
  1. 从 `LASRecomp` 迁入 `darwin_common.h`、`macos.c`、`posix_log.h`，补入 BOTW `null_read`（`SIGSEGV | SIGBUS` + `__es.__esr`）与 `plat_write_*` 空桩。
  2. 迁入并适配 `build_deps_macos.sh`（动态 SDL3 + 动态 LGPL FFmpeg 9.0.2）、`bundle_macos.sh`、`make_dmg.sh`、`Makefile`（macOS 分支）及 `apple/macos/build_gamelib.sh`。
  3. 按第 4.1 节升级 BOTW `runtime/nvn/maxwell/translate.c` MSL 路径，借助 `LASRecomp` 的 `tools/test_shaders.m` 用 `xcrun metal` 批跑校验 BOTW 关键着色器。
- **M1b（2–2.5 周）— Metal + MetalFX 基座移植与 BOTW 12 项嫁接**：
  1. 迁入 `LASRecomp` 的 `metal.m`、`renderer.m`、`rqueue.{c,h}` 至 `runtime/nvn/metal/`，剥离 LAS 专属天气/雪景/换色/随机化代码并接入 `backend.h`。
  2. 逐项嫁接第 4.2 节 BOTW 专属特性（16-byte `NvnTextureView`、4 个 `CMD_*`、bindless 句柄、线性地形 `flags & 0x40` 与线性 RT 回写、3D RT、`RS_SCENE` + MetalFX 场景上采样、宽屏 UI 补丁、macOS 16-bit 展开、命令列表快照）。
  3. 恢复 `launcher.mm` 桌面启动器与热重启，复用 `runtime/zipfile.c` 实现存档管理。
- **M1c（0.5–1 周）— 联调验收**：
  1. 在 Apple Silicon Mac 上验证 1.0.0/1.6.0/1.8.2/1.9.0 进主世界 60 fps + MetalFX + SMAA + 动态 FFmpeg 过场 + 手柄/陀螺仪 + 存档/Mod。
  2. 重点回归检查：林克/NPC 不沉地、天空不棕、地形无接缝、草地无暗点、神庙阴影不漏光、希卡之石相机/磁力不崩、macOS ↔ Android/PC Co-op 联机同步正常。
  3. 通过 `smoke_macos_app.py` 校验 `.app` 动态库 `@rpath` 与无路径泄漏，且 Android 零回归。

### 阶段 M2：iPhone (iOS) 零 JIT 原生 Metal + MetalFX 首发可玩版（预计 2–2.5 周）
- **M2a（1 周）— 5.25 GB 动态窗口、iOS 平台层与动态 FFmpeg 打包**：
  1. 迁入 `LASRecomp` 的 `ios.c`、`ios_glue.m`、`ios_bookmark.m`、`ios_picker.m`、`ios_sdl.h`、`ios_prompt.m`、`ios.entitlements`（增加 `multicast`）、`touch_safe.h`。
  2. 在 `rt.h` 落地 5.25 GB iOS 紧凑布局，`paths.c` 合并 iOS Documents + Security-Scoped Bookmarks + BOTW 多版本目录路由；`main.c` 启用 `<SDL3/SDL_main.h>`。
  3. 适配 `build_deps_ios.sh`（含 `SDL3-3.4.18-ios27-orientation.patch` 与 **动态 LGPL FFmpeg**）及 `bundle_ios.sh`（封装动态 `libav*.framework` + `BOTWGame.framework`，支持 Mac 个人证书/Xcode 签名与 `devicectl` 直装）。
- **M2b（1–1.5 周）— 双轨 BC、触控壳与 8 GB/6 GB 真机压测**：
  1. 在 `metal.m` 接入 `supportsBCTextureCompression` 双轨：Apple9+ 8 GB iPhone 走原生 BC1–BC7，6 GB A15/A16 自动切 BOTW `bc1_astc.c` + `bcdec.h` + `BcShadow` 并启用 `maxBufferLength` 分块兜底。
  2. 解锁 `PLAT_TOUCH` 启用 BOTW `touch_controls.mm` + `touch_safe.h` + `CoreHaptics` + `AVAudioSession` + `UIApplicationDidReceiveMemoryWarningNotification` 16 KB `MADV_FREE_REUSABLE` 内存回收。
  3. 真机验证：8 GB iPhone（15 Pro/16+）免 JIT 装机、外置/本机 16 GB `romfs` 免复制就地游玩 30+ 分钟、MetalFX + ProMotion 120 Hz/60 fps、前后台切换、iPhone ↔ macOS ↔ Android ↔ PC Co-op 同步；同步在 6 GB iPhone 验证自动低内存模式与 Jetsam 峰值。

### 阶段 M3（可选后续增强）
- **M3a — `.botwkit` 跨桌面端导出 `.ipa`**：移植 `LASRecomp` 的 `iosexport.c` + `ios_kit.sh` + `ios_export_ui.mm`，支持在 macOS/Windows/Linux 上免 Xcode 生成个人 `.ipa`。
- **M3b — Apple 原生 Metal 帧生成**：启用 `LASRecomp` 的纯 MIT `interp.c` 命令带回放帧生成，在 120 Hz ProMotion Mac / iPhone / iPad 上提供免 `Lossless.dll` 的原生插帧。

---

## 8. 规划目录结构与合规备忘

```text
BOTWRecompMobile/
├── android/                        # 原有 Android 工程与脚本（零破坏）
├── apple/                          # [新增] 基于 LASRecomp 适配的 Apple 构建与打包系统
│   ├── deps/
│   │   ├── build_deps_macos.sh     # 动态 SDL3 + 动态 LGPL FFmpeg 9.0.2
│   │   ├── build_deps_ios.sh       # SDL3 (含 iOS 27 补丁) + 动态 LGPL FFmpeg 9.0.2
│   │   └── patches/
│   │       └── SDL3-3.4.18-ios27-orientation.patch
│   ├── macos/
│   │   ├── build_gamelib.sh        # Mac 本机 Apple Clang 编译 botwgame.dylib
│   │   ├── bundle_macos.sh         # .app 打包 + @rpath 动态 FFmpeg + 签名
│   │   └── make_dmg.sh
│   └── ios/
│       ├── build_ios.sh            # Mac 宿主 AOT 编译 BOTWGame.framework / libbotwgame.a
│       ├── bundle_ios.sh           # .app/.ipa 打包 + 动态 libav*.framework + 签名/devicectl
│       └── BOTWRecomp.xcodeproj/   # 可选薄 Xcode 工程（方便个人免费账号一键装机）
├── Makefile                        # [新增] 顶层 macOS / iOS 统一构建入口（不影响 android/ Gradle）
├── docs/
│   └── APPLE-PORT-PLAN.md          # 本文档
└── runtime/
    ├── nvn/
    │   ├── backend.h               # [新增] 三端渲染中立接口契约
    │   ├── vulkan/                 # 原有 Android Vulkan 后端（仅补薄 gfx_* 转发）
    │   └── metal/                  # [新增] 源自 LASRecomp v0.6.2 + BOTW 嫁接
    │       ├── metal.m
    │       ├── renderer.m
    │       ├── renderer.h
    │       ├── rqueue.c
    │       └── rqueue.h
    └── platform/
        ├── android.c               # 原有 Android 平台层（保持不变）
        ├── darwin_common.h         # [复用自 LASRecomp + BOTW null_read]
        ├── posix_log.h             # [复用自 LASRecomp]
        ├── macos.c                 # [复用自 LASRecomp]
        ├── ios.c                   # [复用自 LASRecomp]
        ├── ios_glue.m              # [复用自 LASRecomp]
        ├── ios_bookmark.m          # [复用自 LASRecomp]
        ├── ios_picker.m            # [复用自 LASRecomp]
        ├── ios_prompt.m            # [复用自 LASRecomp]
        ├── ios_internal.h          # [复用自 LASRecomp]
        ├── ios_sdl.h               # [复用自 LASRecomp]
        └── ios.entitlements        # [复用自 LASRecomp + multicast]
```

### 合规与归属备忘
- **MIT 归属**：凡从 `LASRecomp`（v0.6.2）借用的平台层、Metal 渲染器与打包脚本均须在 `NOTICE.md` 与对应文件头保留原作者 `peiikai` 的 MIT 版权声明。
- **许可证清洁**：Apple 构建强制关闭 GPL-3.0 的 LSFG，且运行时不链接 GPL-2.0 的 Unicorn（仅限 Mac 离线代码生成）；FFmpeg 严格使用 LGPL-2.1 配置并以动态 `.dylib` / 动态 `.framework` 形式内嵌分发。
- **版权红线**：绝不提交或公开分发含 Nintendo 重编译产物的 `botwgame.dylib` / `BOTWGame.framework` / `.ipa`，仅分发开源运行时与构建工具链，由用户使用自己合法提取的游戏文件本地构建签名。
- **LLDB 调试提示**：在 Xcode 调试含 `null_read` 的运行会话时，需配置 `process handle -p true -s false SIGSEGV SIGBUS`。

---

## 9. AI Agent 执行规范与接力协议

> **本节是所有后续开发/推理会话的常驻执行协议**。新会话只需接收极简接力话术，通过阅读本文档即可无缝续接，避免重复灌入长提示词与上下文过载。

### 9.1 执行守则
1. **以本文档为唯一事实源**：开始任何改动前，先阅读第 1–8 节红线与第 10 节最新接力日志，确认当前所处子阶段与精确切入点。
2. **严格遵守仓库与红线边界**：
   - 主工作区：`/Volumes/MacOS_External_SSD/BOTWRecompMobile`（读写）；上游参考：`/Volumes/MacOS_External_SSD/LASRecomp`（**严格只读，严禁修改**）。
   - 严守三端共存（Android 零回归）、原生 Metal + MetalFX（无 MoltenVK 过渡）、Apple Recompiled Mode 免 JIT、iOS 5.25 GB 紧凑窗口（免费 `increased-memory-limit`）、保留 Co-op 同步/跳过语音（`BOTW_VOICE_CHAT=0`）、动态 LGPL FFmpeg、禁用 Apple LSFG/Unicorn，以及第 2.2 节严禁覆盖的 BOTW 独有文件清单。
   - 借用 `LASRecomp` 代码须保留 `peiikai` MIT 版权声明并登记至 `NOTICE.md`。
3. **先实查后修改，禁止盲抄与脑补**：改动或移植每个模块前，先核对 `BOTWRecompMobile` 与 `LASRecomp` 的真实代码差异（结构体布局、宏、BOTW 修复提交）；若发现文档与现实代码有出入，先记录推理结论再修改，并同步修订本文档对应章节。
4. **控制单轮颗粒度（防上下文过载）**：每次对话只推进 **1 个子阶段或 2–4 个紧密关联的小任务**；每完成一个逻辑闭环就跑真实编译/测试验证（Apple `clang -arch arm64`、`xcrun metal`、`tools/test_*`、Android 构建/单测；若本机缺少 NDK/Dump/真机证书，如实标明未验证项，严禁编造结果）。

### 9.2 强制接力留痕机制（每轮结束前必做）
每轮会话结束前（或当任务量大、需要切分到下一轮时），**必须更新本文档第 10 节**：
1. 更新「当前接力指针」的阶段、状态与下一轮精确入口（精确到文件路径与函数/任务编号）。
2. 在「阶段任务清单」中勾选已完成项（`[x]`）或标记进行中（`[~]`）。
3. 在「接力日志」末尾追加一条简洁记录（日期、完成内容、涉及文件、验证命令与结果、新发现的风险/决策、下一轮第一步）。

### 9.3 极简接力话术模板（供用户粘贴开启新会话）
> 完整规范均已沉淀在本文档中，用户新开对话时直接粘贴以下短句即可：
>
> ```text
> 按 docs/APPLE-PORT-PLAN.md 推进移植：先读第 9-10 节确认当前进度，按既定红线和上游 /Volumes/MacOS_External_SSD/LASRecomp（只读）完成当前阶段任务并做编译/测试验证，结束前把进度、验证结果和下一步精确入口更新回第 10 节以便接力。
> ```

---

## 10. 实时进度追踪与接力日志（Relay Ledger）

### 当前接力指针
- **当前阶段**：`M0（未开始）`
- **整体状态**：方案规划完成，等待启动实施
- **下一轮精确入口**：执行 `M0-1`（在 `runtime/platform.h` 定义 `BOTW_*` / `LARECOMP_DYN_BASE` / `PLAT_IOS` / `PLAT_TOUCH` 特性宏矩阵，并梳理受影响文件清单）
- **最后更新时间**：`2026-12-05`

### 阶段任务清单
- **M0：三端解耦与公共基础修复**
  - [ ] `M0-1` 在 `runtime/platform.h` 建立三端特性宏矩阵，替换非 Android 专属 `#ifdef __ANDROID__`
  - [ ] `M0-2` 新增 `runtime/nvn/backend.h`，在 `runtime/nvn/vulkan/` 补薄 `gfx_*` 转发并清理跨模块直调 `vk_*`
  - [ ] `M0-3` 修复 `kernel.c`（Darwin `pthread_cond_timedwait_relative_np`、可配宿主线程栈、开放 `BOTW_CORE_TURNS` 与并发修复、Watchdog Darwin `ucontext_t`）
  - [ ] `M0-4` 修复 `heaps.c`（Guest 窗口内分配 + 6 GB `unit_scale=1`）、`_setjmp`/`_longjmp`、`tools/gamelib_entry.c` 动态生成、`analyze.py` 延迟导入 `capstone`
  - [ ] `M0-5` 清理零散 Linux-ism（`bc_parallel.h`、`objects.c` `gettid`、`menu.mm:817`、`coop_menu.mm` `en0`、`coop_stun.inc` `awdl0/llw0`、`fopen "re"`）
  - [ ] `M0-6` M0 验收：Android 构建/测试零回归 + 公共核心 Apple Clang `arm64-apple-macos` 编译通过
- **M1：macOS (Apple Silicon) 原生 Metal + MetalFX 完整可玩版**
  - [ ] `M1a-1` 迁入 `LASRecomp` `darwin_common.h` / `macos.c` / `posix_log.h`，补入 BOTW `null_read`（`SIGSEGV|SIGBUS` + `__es.__esr`）与 MIT 归属
  - [ ] `M1a-2` 搭建 `apple/deps/build_deps_macos.sh`（动态 SDL3 + 动态 LGPL FFmpeg）、`Makefile`、`apple/macos/` 打包与 `build_gamelib.sh`
  - [ ] `M1a-3` 升级 `runtime/nvn/maxwell/translate.c` MSL 路径（`SMAP_BUFFER_INDEX 22`、`emit_tmml` 24.8 LOD、VS 1/256、Gather 偏移、VS `rscale`、结构化控制流、整型纹理）并用 `xcrun metal` 校验
  - [ ] `M1b-1` 迁入 `LASRecomp` `metal.m` / `renderer.m` / `rqueue.{c,h}` 至 `runtime/nvn/metal/`，剔除 LAS 专属逻辑并接入 `backend.h`
  - [ ] `M1b-2` 嫁接 BOTW 12 项图形特性（16-byte `NvnTextureView`、4 个 `CMD_*`、bindless、线性地形/RT 回写、3D RT、`RS_SCENE` + MetalFX、宽屏补丁、macOS 16-bit 展开、命令快照）
  - [ ] `M1c-1` macOS 启动器联调、全版本主世界/过场/音频/手柄/存档/Co-op 联机同步与 `smoke_macos_app.py` 验收
- **M2：iPhone (iOS) 零 JIT 原生 Metal + MetalFX 首发可玩版**
  - [ ] `M2a-1` 迁入 `LASRecomp` `ios.c` / `ios_glue.m` / `ios_bookmark.m` / `ios_picker.m` / `ios_prompt.m` / `ios_sdl.h` / `ios.entitlements`（+ `multicast`）/`touch_safe.h`
  - [ ] `M2a-2` 落地 iOS 5.25 GB 紧凑 Guest 窗口、`paths.c` 书签合并、`SDL_main.h` 入口与 `BOTWGame.framework` / 静态 `libbotwgame.a` AOT 构建
  - [ ] `M2a-3` 搭建 `apple/deps/build_deps_ios.sh`（SDL3 + iOS 27 补丁 + 动态 LGPL FFmpeg）与 `apple/ios/bundle_ios.sh`（动态 `libav*.framework` 内嵌签名）
  - [ ] `M2b-1` 接入 `supportsBCTextureCompression` 双轨（Apple9+ 原生 BCn / 6 GB 自动回退 `bc1_astc.c` + `bcdec.h` + `BcShadow`）与 6 GB `maxBufferLength` 分块 + 内存警告回收
  - [ ] `M2b-2` 解锁 `PLAT_TOUCH` 启用 BOTW `touch_controls.mm`、`CoreHaptics`、`AVAudioSession`、`CADisplayLink` 与灵动岛安全区
  - [ ] `M2c-1` 8 GB / 6 GB iPhone 真机 30+ 分钟压测、免复制 16 GB `romfs` 与三端 Co-op 联机同步验收

### 接力日志
- **`2026-12-05` | 规划定稿（无源码改动）**
  - **完成内容**：完成 `BOTWRecompMobile`（`37a5d50`）与 `LASRecomp`（`68fae109`）交叉审计，定稿原生 Metal + MetalFX、三端共存、5.25 GB iOS 窗口、动态 FFmpeg、Co-op 保留同步/跳过语音的分阶段计划与接力机制。
  - **改动文件**：`docs/APPLE-PORT-PLAN.md`
  - **验证结果**：仅更新文档，`git status -s` 确认源码零改动。
  - **下一步入口**：开始 `M0-1`，先核查 `runtime/platform.h` 与全仓 `#ifdef __ANDROID__` 分布，拆分平台特性宏。
