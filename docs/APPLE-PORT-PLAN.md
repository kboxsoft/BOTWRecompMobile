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
4. **Mach-O `ld64` 弱 `extern` 符号报错**：`tools/gamelib_entry.c:9-13`（27 个 `subsdk1..9_*`）在 `ld64` 下直接链接失败（实测：`Undefined symbols ... _subsdk1_fn_addrs`；`ld64` 不把未定义的弱**数据**引用解析为 0）→ **已改用弱定义方案**：在 `gamelib_entry.c` 为每个可选模块提供 `__attribute__((weak))` 的零值定义，生成的模块以强符号覆盖；ELF 与 Mach-O 均验证通过。其余 `kernel.c` / `coop_net.c` / `bc_parallel.h` 的 Linux-ism 在 M0-5 处理。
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
- **当前阶段**：M1c-1 性能优化第一轮落地 — **6 项 Metal GPU/CPU 优化 + 1 帧 `sync_lag` 已合入；主世界初始台地阴影目视验收通过；`MTL_DEBUG_LAYER=1` 0 报错**（未 commit/push）
- **Co-op 联机（Apple）已补齐菜单链路**（`2026-12-09`）：`lan_address()` 覆盖 `__APPLE__`（`en*` 优先、过滤 `awdl*`/`llw*`、`utun*`/`pdp*` 降权、169.254 降权），房主房间地址与「Copy invite link」在 macOS/iOS 不再恒失效；iOS 编译检查纳入全部 coop 源（17 源通过）。双实例冒烟复验通过（替身/装备/地图星标/共享过场/敌人同步，`sent 8016/received 8015`）。**未完成**：iOS app 可执行文件构建目标（M2b，`make PLATFORM=ios` 尚不存在）与 iPhone 真机 Co-op 验收（M2c-1）；语音继续仅 Android（`BOTW_VOICE_CHAT=0`）。
- **背靠背实测进展（主世界初始台地，frame 950–1050 稳态）**：
  - **720p（`--hidden` 0.8×）**：优化前 `perf_head_base.log` **40.1 fps**（`waits fence 157ms/80`）→ 优化后 `perf_opt2_noaa.log` **46.5 fps**（峰值 **59.0 fps**，`waits fence 0ms/0`，**+16.0%**）。
  - **2560×1440（`LARECOMP_WINDOW=2560x1440`）**：全关优化 `ab_1440_old.log` **31.2 fps**（`waits fence 198ms/63`）→ 全开优化 `ab_1440_new.log` **31.8–36.1 fps**（`waits fence 0ms/0`，GPU 100% 满载）→ 配合 `LARECOMP_SCALE=1 LARECOMP_AA=off LARECOMP_OPT_RGBA8=1`（`ab_1440_1x_mfx.log`）达 **40.2 fps**（峰值 **49.9 fps**，显存 `1199→697 MB`，总内存 `4014→3190 MB`）。
- **已验证视觉**：主世界初始台地截图 `v190/build/perf_opt2_smaa.png`、`perf_opt2_1x.png`、`ab_1440_1x_mfx.png` 阴影清晰（原生 `Depth16Unorm` 树叶斑驳阴影无瑕疵）、林克不沉地、无 32×32 块、无 Feedback 雾翳；`OPT_RGBA8=1` 无回归。
- **下一轮精确入口（从 40–47 fps 推向 60 fps 的两大剩余 GPU 瓶颈）**：
  1. **CB3 的 26 次/帧（CB3 占 12 次）全屏 `fbcopy`**：实测贴花 scissor 多为全屏，局部 scissor 拷贝收益有限；需对只读本像素的贴花 FS（`72db1e5a00`/`72db1d9700`/`72d9e8f600`/`72db2ce900`）在 `translate.c` 识别 `gl_FragCoord` 采样改 **Metal Programmable Blending (`[[color(n)]]`)**，消除 G-buffer 断 pass 与全屏 blit。
  2. **0x32 soft Equal 关掉 early-Z**：评估 matid 写入时 `[[stencil]]` 导出 + 硬件 Stencil Equal 路由，恢复延迟光照 9 个全屏 draw 的 Early-Stencil 剔除。
  3. **macOS 默认配置与可选帧生成**：评估将 macOS 默认 `LARECOMP_OPT_RGBA8` 改回开启、`res_mode` 预设 `1x`/`dynamic` + MetalFX，以及后续 M3b 接入 `LASRecomp/runtime/nvn/interp.c` 原生 Metal 插帧。


### 阶段任务清单
- **M0：三端解耦与公共基础修复**
  - [x] `M0-1` 已建立特性宏矩阵（`runtime/platform.h`：`BOTW_BACKEND_VULKAN/METAL`、`LARECOMP_DYN_BASE`、`PLAT_IOS`、`PLAT_TOUCH`、`BOTW_NATIVE_EXEC`、`BOTW_ON_DEVICE_BUILD`、`BOTW_BC_TRANSCODE`、`BOTW_CORE_TURNS`、`BOTW_VOICE_CHAT`、`BOTW_LSFG`）；`rt.h` / `kernel.h` / `dispatch.c` 已按 `LARECOMP_DYN_BASE` 解耦；`settings.h` 的帧率/手柄字段已移出 Android 专用区；`settings.c` 已恢复这些字段的全平台读写
  - [x] `M0-2` 已新增 `runtime/nvn/backend.h`（中立契约）与 `runtime/nvn/vulkan/backend_gfx.c`（`gfx_*` 薄转发）；`framepace.c`、`widescreen.c`、`output_scale.c`、`cmdbuf.c`、`coop.c`、`menu.mm`、`touch_controls.mm`、`ui_theme.mm` 已改为调用 `gfx_*`；macOS 预处理的公共 C/UI 源中 `vk_*` 引用为 0
  - [x] `M0-3` `kernel.c`：Darwin `pthread_cond_timedwait_relative_np` 单调相对超时、`BOTW_HOST_THREAD_STACK`（macOS 24 MB / iOS 6 MB / Android 256 MB）、`BOTW_CORE_TURNS` 在 Apple 启用、Watchdog Darwin `__ss.__pc/__lr/__sp/__fp` 与 `pthread_threadid_np`、`wait_process_wide_key` 与 arbiter CAS 并发修复全平台启用
  - [x] `M0-4` 新增 `runtime/hle/guest_arena.{h,c}`：UnitHeap 等宿主持有的 Guest 内存改在 `GUEST_ARENA_BASE`（`HEAP_BASE + HEAP_MAX`，256 MB）内分配，重启自动归零；`_setjmp/_longjmp` 已用于 `kernel.c`、`hle/setjmp.c`、`tools/gen.py` 生成代码；`tools/gamelib_entry.c` 改为弱零定义（Mach-O 实测通过）；`tools/analyze.py` 延迟导入 `capstone`
  - [x] `M0-5` `objects.c` 改用 `host_tid()`（Darwin `pthread_threadid_np`）；`coop_menu.mm` 的 `ifaddrs` 覆盖 `__APPLE__`；`coop_stun.inc` 过滤 `awdl*`/`llw*`；`menu.mm` 的 `vk_low_ram` 已改 `gfx_low_ram`；`fopen("re")` 在 macOS 实测可用，Android 专用 Vulkan 路径保留
  - [~] `M0-6` Apple Clang `arm64-apple-macos26.0` 编译检查 **68/68 通过**（`tools/test_apple_compile.sh`）；新增 `tools/test_guest_arena.sh` 单测通过。**未验证**：Android `./gradlew assembleDebug` 与现有回归（本机无 Android SDK/NDK/Gradle/Java），需在构建机补跑
- **M1：macOS (Apple Silicon) 原生 Metal + MetalFX 完整可玩版**
  - [x] `M1a-1` 已迁入并适配 `runtime/platform/darwin_common.h` / `macos.c` / `posix_log.h`：Mach guest 窗口、单调时钟、QoS/实时线程策略、`task_info` footprint、Darwin 崩溃处理、BOTW `null_read`/null-call（`SIGSEGV|SIGBUS` + `__es.__esr` WnR）、每线程信号栈回收、`plat_write_tracking_*` 空桩、数据目录/五份轮转日志；`NOTICE.md` 已登记 `peiikai` MIT 归属。致命弹窗暂以日志尾部代替 LAS 的 `crash_explain.c`（后者依赖 LAS 专属地址表，M1c 再评估）
  - [x] `M1a-2` 已新增顶层 `Makefile`（`PLATFORM=macos`、`runtime-objs`、`gen`/`gamelib`、`deps-macos`、`app`/`dmg` 目标，Metal 未就绪时给明确提示）、`apple/deps/build_deps_macos.sh`（SDL3 3.4.18 + 动态 LGPL FFmpeg 9.0.2，`CHECK=1` 仅校验下载）、`apple/macos/build_gamelib.sh`、`apple/macos/bundle_macos.sh`、`apple/macos/make_dmg.sh`、`apple/README.md`；`NOTICE.md` 保留上游 MIT 归属
  - [x] `M1a-3` 已升级 `runtime/nvn/maxwell/translate.c` MSL 路径：`SMAP_BUFFER_INDEX 22` + `MSL_MAX_SAMPLERS 16`（>16 纹理的 sampler 数组/槽表）、`emit_tmml` 的 `calculate_clamped_lod`/`calculate_unclamped_lod` 24.8、VS 1/256 纹素舍入、VS `rscale` buffer 18、缩放 `TXQ`、Gather 1/256+0.25、`maxwell_static_stacks`/`maxwell_structured` 对 MSL 开放（含 MSL 结构化输出）。整型纹理声明暂缓（缺分量类型输入，M1b 由 renderer 提供）。`tools/test_msl_paths.sh` 用 8 个合成程序做断言并全部通过 `xcrun metal`
  - [~] `M1b-1` 已恢复 BOTW 原生 `runtime/nvn/metal/{metal.m,renderer.m}`（来自本仓 `4bd6f946^`，与当前 NVN 前端兼容）并新增 `backend_gfx.m`：`make app` 链接成功、`.app` 打包/签名成功、launcher 真实渲染并保存 2560x1440 PNG；renderer 已支持 M1a-3 的 `smap`/sampler 去重与 VS `rscale`。**未完成**：LAS `rqueue.{c,h}` 异步渲染线程（转入 M1b-2 首项）；LAS 版 `metal.m`/`renderer.m` 因依赖 LAS 专属模块未直接迁入
  - [x] `M1b-2` 已完成：`rqueue.{c,h}` 异步队列 + **命令列表快照**（submit 时按 CMD_JUMP/CMD_CALL 展开复制，渲染线程跑副本后归还缓冲池）、`CMD_BIND_TEXTURES_DEFERRED`、`CMD_SET_DEPTH_CLAMP`、`CMD_BARRIER`、`CMD_SET_LINE_WIDTH/POINT_SIZE`、线性 RT GPU→CPU 回写 + load 前上传（flags 0x40/0x10）、3D RT、RS_OUT/RS_SCENE 双 scale + MetalFX 场景上采样、bindless 句柄解析、macOS 16-bit 打包格式展开；renderer 已支持 `smap`/VS `rscale`。16-byte `NvnTextureView` 已由当前头文件布局保证。**剩余风险**：无 exefs，未进主世界
  - [~] `M1c-1` macOS 启动器联调、全版本主世界/过场/音频/手柄/存档/Co-op 联机同步与 `smoke_macos_app.py` 验收。**已完成**：v1.9.0 读档/神庙/出神庙/主世界存读档/音频/Co-op 基础同步；默认配置（Feedback+阴影+Retina 1.6x）神庙无裁切、无块状、无 Feedback 雾翳，MTL_DEBUG_LAYER 0 报错。**未完成**：30–60 fps（现 ~24 fps 神庙）、主世界开阔地阴影目视验收、其它游戏版本、`smoke_macos_app.py`
- **M2：iPhone (iOS) 零 JIT 原生 Metal + MetalFX 首发可玩版**
  - [x] `M2a-1` 已迁入并适配 `runtime/platform/ios.c` / `ios_glue.m` / `ios_bookmark.m` / `ios_picker.m` / `ios_prompt.m` / `ios_sdl.h` / `ios_internal.h` / `ios.entitlements`（+ multicast）/ `runtime/ui/mobile/touch_safe.h`；去掉 LAS 的 embedded Python/rando/pyproc，fatal box 用日志尾部；`tools/test_ios_compile.sh` 通过 iPhoneOS 26.5 SDK (arm64-ios16.4) 编译
  - [x] `M2a-2` 已落地 iOS 5.25 GB 紧凑 Guest 窗口（`rt.h` offsets + 重叠 static asserts；`plat_place_guest`/`g_guest_lo` 接入 `main.c` 构造器）、`paths.c` iOS Documents + `data_root.bookmark` Security-Scoped Bookmark + 多版本路由、`main.c` `<SDL3/SDL_main.h>`；`BOTWGame.framework`/`libbotwgame.a` AOT 构建归入 M2a-3
  - [x] `M2a-3` 已新增 `apple/deps/build_deps_ios.sh`（SDL3 3.4.18 静态 + iOS 27 方向补丁 + 动态 LGPL FFmpeg，`minos 16.4`）、`apple/ios/build_ios.sh`（`gen.py --simd asm --dyn-base` → `BOTWGame.framework`，含 `SKIP_GEN=1` 测试路径）、`apple/ios/bundle_ios.sh`（`.app`/`.ipa`、`Frameworks/BOTWGame.framework`、动态 `libav*.framework`、`@rpath` 重映射、TEAM_ID/PROFILE/ad-hoc/SKELETON 签名、devicectl）；`tools/test_ios_packaging.sh` 通过
  - [~] `M2b-1` **双轨与内存警告已完成**：`runtime/nvn/metal/bc_fallback.h`（BC1/BC3/BC5U→ASTC 4×4，BC5U 的 LA 采样 swizzle，BC2/4/5/6/7 的 bcdec 解码）、`metal.m` 的 `supportsBCTextureCompression`/`LARECOMP_NO_BC` 选择与 ASTC 上传、`renderer.m` 的 block-grid `BcShadow`（BC 渲染目标回读解码）、`SDL_EVENT_LOW_MEMORY` 的 snapshot 回收；`tools/test_bc_fallback.sh`、`tools/test_metal_bc_upload.sh` 通过。**未完成**：6 GB `maxBufferLength` 分块（guest 地址即 shader buffer offset，单 no-copy 堆缓冲是当前契约；已加启动警告，需真机测量后决定缩小报告堆或分块）
  - [ ] `M2b-2` 解锁 `PLAT_TOUCH` 启用 BOTW `touch_controls.mm`、`CoreHaptics`、`AVAudioSession`、`CADisplayLink` 与灵动岛安全区
  - [ ] `M2c-1` 8 GB / 6 GB iPhone 真机 30+ 分钟压测、免复制 16 GB `romfs` 与三端 Co-op 联机同步验收（Co-op 源已在 iOS 编译检查内、entitlements 多播与 `NSLocalNetworkUsageDescription` 已就绪；待 M2b 的 iOS app 构建目标落地后真机验证）

### 接力日志
- **`2026-12-07 19:05` | M1c-1：Metal 后端第一轮 FPS 优化（GPU 清屏/D16 阴影 + CPU UBO 零拷贝/状态去重 + `sync_lag`）**
  - **完成内容**：
    1. **原生 `MTLLoadActionClear` 折叠**（`renderer.m`）：pass 开头全屏清屏（`CMD_CLEAR_COLOR`/`CMD_CLEAR_DEPTH_STENCIL`）折叠进 `begin_pass()` 的 `MTLLoadActionClear`（`LARECOMP_NO_LOAD_CLEAR=1` 可关），避免整屏 `MTLLoadActionLoad` + 全屏三角形；fallback `clear()` 的 `MTLDepthStencilState` 改为缓存；全屏 `draw_copy()` 改 `MTLLoadActionDontCare`。
    2. **阴影图原生 `Depth16Unorm` + 去小深度冗余 blit**（`metal.m`/`renderer.m`）：新增 `renderer_depth16_is_native()`，方形 `0x32` 阴影图（896×896×3）改回原生 `Depth16Unorm` 并跳过 `depth16_quant`（16:9 matid 保持 D32 量化；`LARECOMP_D16_SHADOW_D32=1` 可回退）；深度未压缩时默认跳过 `end_pass()` 小 `0x34` 双 blit；补接 `g_settings.shadows` / `LARECOMP_SHADOWS` 跳过非场景纯深度阴影 pass。
    3. **UBO 零拷贝直绑**（`cmdbuf.c`/`backend_gfx.m`/`renderer.m`）：全平台开放 `gfx_ubo_inline_mark`，Metal 实现 256B 块级 `ubo_inline` 脏表；未被 `CMD_UPDATE_UNIFORM_BUFFER` 改写且无需 patch 的 UBO 及编译常量 `k==1` 直接零拷贝绑定 `g_guest_buffer`（`LARECOMP_NO_UBO_DIRECT=1` 可关），空 UBO 复用静态 `zero_buf`。
    4. **Encoder 状态去重**（`renderer.m`）：新增 `ec` 镜像缓存（pipeline、dss、depthClip、cull、winding、fill、stencilRef、blendColor、viewport、scissor、tex/smp/buf+offset；`LARECOMP_NO_ENC_CACHE=1` 可关）。
    5. **Metal 1 帧 `sync_lag` 与帧耗时/deadline 接入**（`objects.c`/`metal.m`/`backend_gfx.m`）：`nvnSyncWait` 在 Metal 端等待翻译完成后对最新 fence 滞后 1 帧等待 GPU（30 帧 world settle 后生效，`LARECOMP_SYNC_LAG=0` 可关），`waits fence` 降至 0；接通 `gfx_frame_gpu_ms()`/`gfx_frame_work_ms()` 与 `presentDrawable:atTime:`（`LARECOMP_NO_PRESENT_DEADLINE=1` 可关）；新增 `LARECOMP_AA=off|smaa` 便于 A/B；`resolve_feedback()` 支持 2D 单 mip 局部 scissor 拷贝（`LARECOMP_NO_FB_SCISSOR=1` 可关）。
  - **改动文件**：`runtime/nvn/cmdbuf.c`、`runtime/nvn/objects.c`、`runtime/nvn/metal/{metal.m,renderer.m,backend_gfx.m}`、`docs/APPLE-PORT-PLAN.md`。
  - **验证结果**：
    - `make -j10 app`、`tools/test_apple_compile.sh`（71 sources）、`tools/test_msl_paths.sh`（8 metal files）、`tools/test_rqueue.sh`、`tools/test_bc_fallback.sh` 全部通过；`MTL_DEBUG_LAYER=1` 跑至 1050 帧 **0 条验证错误**。
    - 主世界初始台地实测：720p **40.1 → 46.5 fps**（峰值 59.0 fps，`waits fence 157ms → 0ms`）；2560×1440 同温度背靠背全关 **31.2 fps** → 全开 **31.8–36.1 fps** → `1x + MetalFX + 关 SMAA + OPT_RGBA8=1` **40.2 fps**（峰值 49.9 fps，显存 -42%）。
    - 目视验收：`v190/build/perf_opt2_smaa.png`、`perf_opt2_1x.png`、`ab_1440_1x_mfx.png` 初始台地开阔地阴影清晰、林克站地稳固、无块状/雾翳。
  - **下一步入口**：见「当前接力指针」第 1–2 项（CB3 贴花 Metal Programmable Blending `[[color(n)]]` + `0x32` 硬件 Stencil Equal 路由）。

- **`2026-12-06 20:05` | M1c-1：Feedback 雾翳根因（快照只拷 mip0/绕过 view）+ color-decomp 默认关 + 清理 trace 探针**
  - **否定旧假设**：雾翳不是 `snapshots_mark_fb_dirty` 的 fbd=1 过期复用——`LARECOMP_NO_SNAPSHOT_REUSE=1`（每次新拷贝，~3 fps）截图 `v190/build/ref_noreuse.png` 同样有竖条纹雾。
  - **二分定位**（临时开关，已删除）：只把 color slot0 改为原地读（`live_1.png`）雾翳消失；slot1/3/7（`live_8a.png`）、depth（`live_100.png`）无效；只放过 0x25 的 slot0（`live1_25.png`）或把它换成黑图（`zero1_25.png`）仍有雾 → 元凶是 slot0 的 **0x3f 后处理链**（256×144/640×360，光柱/模糊）。
  - **根因**：这些 pass 渲染纹理的一个 mip/层，同时经 texture view 采样同一纹理的**其它** mip；旧快照 `copyFromTexture` 只拷 level0/slice0（`mipmapped:NO`），并直接替换成裸拷贝（丢掉 view 的 mip/层/格式/swizzle），着色器读到错误 mip。
  - **修复**（`runtime/nvn/metal/renderer.m`）：
    - `sample_overlaps_attachment()` / `view_range_has()`：采样 view 的 mip/层范围不含附件当前 level/layer → 原地读，无拷贝、无断 pass（3D、cube 层保守按重叠处理）。
    - 需要快照时整纹理形状拷贝（全部 mip/slice、同 type/sampleCount，`copyFromTexture:toTexture:`）；绑定时走与实时纹理同一路径 `sampled_view()`（`view_of()` + `apply_swizzle()` + 类型转换），`view_texture()`/`sampled_texture()` 改为它们的薄包装。
    - `snapshot_views_forget()`：快照被替换/纹理销毁/`renderer_purge_caches` 时释放两级缓存视图。
  - **性能**：`end_pass` 的 color-decomp 往返 blit 改为 **opt-in `LARECOMP_COLOR_DECOMPRESS=1`**（旧 `LARECOMP_NO_COLOR_DECOMPRESS` 已无效）——块状根因已由 begin_pass 附件去重解决，`nocd.png` 全帧近黑 32-tile = 0、大门裁剪清晰；另修 `g_light_wrt` 只在 `LARECOMP_DUMP_LIGHT` 下清空、导致粘滞名单在**每个** pass 都做往返的问题。同温度背靠背：默认 **24.1 fps / gpu 1891 ms·2s⁻¹** vs `COLOR_DECOMPRESS=1` **20.2 fps / 2056 ms**；第 1000 帧光照 CB 11.1→2.9 ms。
  - **清理**：删除 `[trace-pass]`/`[trace-cb]`/`[trace-fb]`、`LARECOMP_TRACE_FRAME`/`TRACE_SPLIT`、`g_tr_pass_*`、`g_cur_vs_code`/`g_cur_fs_code`，以及二分用 `LARECOMP_FB_LIVE_BITS/FMT`、`FB_ZERO_BITS`。注意：逐 pass 拆 CB 计时（每 pass 一个 CB）会让每个 CB 多 ~3.5 ms 空闲降频，绝对值不可信。
  - **验证**：`make -j10 app` OK；`tools/test_apple_compile.sh` → `APPLE COMPILE CHECK OK: 71 sources`；`tools/test_msl_paths.sh` → OK / 8 files；`tools/test_rqueue.sh` → OK；`tools/test_bc_fallback.sh` → OK；`tools/run_macos_game.sh --check` → `Game files ready.`；`git diff --check` 干净；`MTL_DEBUG_LAYER=1` 跑到第 1050 帧 **0 条验证错误**（`final_mtldbg.png`）。
  - **主世界**：读档脚本 `280:A:2,340:A:2,400:A:2,460:A:2,1000:PLUS:2,1060:R:2,1110:DOWN:2,1150:A:2,1200:DOWN:2,1240:A:2,1320:UP:2,1360:A:2`（列表第 2 项 = `save_0/1` 03:47 手动档；日志 `the game reads save/save_0/1/game_data.sav`）→ `ow_2300.png` 出口隧道、小地图/HUD、铺满无块；加 `2100:STICK_UP:700` → `ow_walk.png` 撞到出口岩壁（Climb 提示），23–29 fps。**开阔地阴影未目视验收**（需 X 攀爬出隧道）。
  - **截图**（`v190/build/`）：`final_shrine.png`（最终默认）、`fbfix.png`、`verify_shrine.png`/`verify_nofb.png`（修前对照）、`ref_noreuse.png`、`live_*.png`、`nocd.png`、`ow_2300.png`、`ow_walk.png`；日志同名 `.log`，`trace5.log` 为修复后第 1000 帧逐 CB 计时（探针已删，需重加才能复现）。
  - **风险**：同一会话 GPU 热降频 25–30%；运行 3 个实例会把 16 GB 内存压进 swap（进场景时 0.1 fps），并行 A/B 最多 2 个。
  - **下一轮第一步**：见「当前接力指针」第 1 项（CB3 gbuf 12 次全屏 fbcopy）。

- **2026-12-06（`[eq-hist]` / `[metalfx]` 默认静默）**：
  - `[eq-hist]`（每 2048 次 Equal 刷屏）改 opt-in：`LARECOMP_LOG_EQ_HIST=1`。`[metalfx] scene … -> 2560x1440 (ok)` 与 `scene composite`（DRS 换尺寸仍默认刷）改 opt-in：`LARECOMP_LOG_METALFX` 或 `LARECOMP_LOG_SCENE_OUT`。scaler 不支持 / FAILED 仍打。只关日志，未改 MetalFX/Equal 功能。未 commit/push。
  - **勿写**：fin68 硬边未消，不要写成已铺满。

- **2026-12-06（gbuf hole-fill / LE 未根除）**：
  - 默认 scale 下 slot3 纯黑洞经 Store 后邻域填洞清零（194/199→0）。bias/Less→LE 无效改 opt-in。LE 根因未解。截图 `fin34`/`fin38`/`fin39`/`fin40`。未撤 NO_SHADOW/NO_FEEDBACK；未 commit/push。
- **2026-12-06（续：LE 误拒 + Retina/scene>1 裁切）**：
  - **LE**：scale≠1 时 gbuf Equal→LE 默认开（`NO_GBUF_EQUAL_AS_LE` 可关）；填洞前 half-res slot3 `black32` 约 194/199→60/64，仍需 CPU 邻域填洞兜底（默认开，cap≤64，`NO_GBUF_HOLE_FILL` 可关）。负 bias / Less→LE / 宽域 ALWAYS 仍勿作默认。**未根治** Z/Store 精度根因。
  - **fin39 裁切**：viewport 日志显示 guest→metal 缩放正确；关 `up_fix` / 关 scene MetalFX / `SCALE=1.333`（强制 MetalFX）均未能消裁切。`NO_SCALE` 对照（fin41）画面铺满——症状与 scene>1 分配强相关，疑 composite/fragcoord/分辨率常量，**未修好**。`up_fix` 在 viewport 已缩放时跳过顶点分辨率修补（`UPSAMPLE_VPATCH=1` 可开回）；`NO_UPSAMPLE_FIX` 现为真正全关。
  - **验收**：`make -j10 app`；`test-apple`/`test-msl` OK。截图 `fin43`/`fin45`–`fin50`（Match 1.6 仍裁）、`fin41`（NO_SCALE 对照）、`fin38`/`fin42`（0.8）。未撤 NO_SHADOW/NO_FEEDBACK；未 commit/push。
  - **下一轮**：继续追 scene>1 下 RT 内容是否只落在 guest 像素矩形（metal readback bbox）；查 composite UV / fragcoord 与 1600-vs-1920 guest 差；LE Store 精度。勿全场景 decomp / 宽域 Always；勿升 soft D34 默认。

- **2026-12-06（Retina/scene>1 裁切：out-sc + scene-out-stretch）**：
  - **根因**：composite 仍按 scene guest 尺寸（1600/dynres）往 RS_OUT（1920）画四边形；viewport 虽按 out_sx 放大，金属覆盖只到 `scene_w×pass_sx`（fin50 边缘≈1600；fin57≈2133）。MetalFX 路径曾把 `scene_up_sx` 标成 `ow/1600`（scene 相对），same-size 路径才用 out 相对。
  - **修复**：① MetalFX `scene_up_sx/sy = ow/rt->width`（与 same-size upblit 一致，out 相对）；② `scene-out-stretch`：采样 `scene_up` 时即使 guest vp 已是 1920，仍按 `out/scene_tex` 拉伸 vp（`LARECOMP_NO_SCENE_OUT_STRETCH=1` 可关）。
  - **验收**：`fin60` Match≈1.6，`BR_void=0`，无硬裁切边（对照 `fin50` bottom5%≈4）；`fin61` SCALE=0.8 仍铺满。填洞仍兜底（slot3 black32≈60→0）。`test-apple`/`test-msl` OK。未撤 NO_SHADOW/NO_FEEDBACK；未 commit/push。
  - **下一轮**：LE/Store 精度；填洞性能；确认 stretch 在 dynres 下无过度放大；目视雾面后再考虑撤实验旗。

- **2026-12-06（裁切构图回归：geom-only + ratio 门控）**：
  - **确认**：fin60/61 相对 fin51 过近——`scene-out-stretch` 把 ×(out/scene) 叠进 vp **且写进 rscale[0]**，fragcoord/UV 二次放大；DRS 用 1280 作除数时甚至 ×1.5。纯 out-sc、关 stretch → Match 回退 fin50 裁切（fin65）。
  - **修复**：保留 MetalFX/same-size **out-sc**（`ow/rt->width`）；stretch 改为 **只拉 Metal viewport**（rscale 仍用 pass_sx）；仅当 `same_size` 或 `up_ratio<1.45`（Match/轻 MetalFX）时启用；SCALE=0.8 真上采样不 stretch。
  - **验收**：`fin69`（0.8）对 `fin51` MAE≈1.1，bright_cent 对齐；`fin68`（Match）BR_void=0、无@1600 硬边（对照 fin50）；`test-apple`/`test-msl` OK。未 commit/push。
  - **下一轮**：Match `fin68` 底部仍偏暗（bot5≈24 vs fin51≈52）可再盯；LE 填洞前 black32；勿动 LE 默认。


- **2026-12-06（gbuf slot3 空洞 / scale+decomp / soft 1f）**：
  - 成因：slot3 在 LE/Equal 深度测试下被拒写留下 Clear 黑 tile；scene scale 0.8 与 scene depth-decomp roundtrip 显著放大。f0xa 非主因。
  - 改动：`translate.c` `%.8ff`；场景 depth-decomp 默认 skip；Equal Always 仅 opt-in。截图 `fin24`/`fin30`/`fin31`。**未根治**；未撤 NO_SHADOW/NO_FEEDBACK；未 commit/push。

- **2026-12-06（RS_OUT 合成定位 / 未根治）**：
  - 确认块进入 present 的 pass=`058188a1db3e22e9`（1280 f0x3d→1920 f0x3d）。上游 f0x25@1280 已有 32 对齐黑洞；6→1→f0xa。enc-augment / 场景全 decomp 有害已撤。保留诊断 dump + RGBA8 NO_OPT。
  - 截图：`fin16*`、`rs_samp_src_*058188*`、`comp_wrt_1280*f0x25*`、`rsout_fs_058188*`。未撤 NO_SHADOW/NO_FEEDBACK；未 commit/push。

- **2026-12-06（合成/MetalFX/NO_OPT_HDR）**：
  - present_src 在 MetalFX 前已有块；bilinear / NO_OPT_HDR A/B 均负。gbuf-6 color-decomp 未消块。**未根治**。
  - 截图：`build/shots/present_src_*`、`fin8_bilinear*`、`fin9_nohdr*`。未撤 NO_SHADOW/NO_FEEDBACK；未 commit/push。

- **2026-12-06（写后 float dump / 合成侧判断）**：
  - 修 dump：只导出本 encoder 写过的附件；clear 剔除；空 skip；得到 **1600×900 f0x3f** raw（max≈44.5）。写侧 tile |G|≈1 → **无 32×32 块**。800×450 仍空。
  - 神庙 `build/shots/fin7.png` 目视雾面块仍在；`NO_SOFT_DEPTH` A/B 负。全关颜色压缩 fps 崩。**未根治**；未撤 NO_SHADOW/NO_FEEDBACK；未 commit/push。
  - 验证：`make -j10 app`（bundle 路径检查 Error 1 可忽略）、apple/msl/rqueue/bc OK。

- **`2026-12-06` | M1c：matid 写侧根因 + soft 缓存 key 修复（块状仍在）**
  - **写侧根因（`72cb6d6200` / hash `2be2b4c654bc45c0`）**：
    1. FS/VS/cbuf/viewport/scissor/量化均正常：mask=`cb3[1][1]*255≈14`，depth=`(rint(R*255)&mask)/255`；post-encode 平坦 `4/255` 是**忠实拷贝源**。
    2. 源是 gbuf RT0（f0x25）：deferred FS（如 `72da1fe200`）**故意** `o.c0=(4/255,0,0,0)`，真数据在 c1/c3。不同 FS 用不同常数类（4/7/8/…/22）。
    3. 高 dynres（≈1600/1520/1440）源常整屏 R=4；1280/640 后期可多 ID。`LARECOMP_NO_DEPTH_TEST` 下 gbuf 可出多类，但关写深会黑屏；`LARECOMP_GBUF_DEPTH_ALWAYS` 同样黑屏（场景深度被毁掉）。
    4. 非附件写错、非后续 clear 成 4、非 unorm16 把多档塌成一级。
  - **更大发现**：`eq-hist` 上 Equal 主要打在 **d0x34 场景深度**（例如 1600×900 n≈68k），0x32 material-ID 仅约 1/20。只修 matid 无法根治块状。
  - **落地修复**：
    - `get_program` 缓存 key 补上 `soft_depth_cmp` / `soft_depth_raw` / `depth16_quant`（此前只 hash `rt_kind` → Equal 复用无 soft 的 FS，深度却被强制 Always，**discard 从未执行**）。
    - soft 0x32 保持默认开；0x34 soft 默认关（`LARECOMP_SOFT_DEPTH_D34=1` 可开）。bit-exact 会黑屏；粗 unorm16 会过亮+块状加重。
    - `LARECOMP_GBUF_DEPTH_ALWAYS` 保留作诊断（会黑屏，勿默认开）。
  - **验证**：`make -j10 app`；`make test-apple test-msl` OK。神庙截图：`build/matid_write_softfix.png` / `build/matid_write_nosoft.png`（目视仍有块；soft↔nosoft MAE≈2.7）。未去 `LARECOMP_NO_SHADOW`/`NO_FEEDBACK` 验收。未 commit/push。
  - **下一步**：0x34 Equal 的容差 soft（或其它 TBDR Equal 方案）；matid 多类覆盖若仍需要可考虑 stencil/颜色侧车；fbcopy 延迟 flush + 动态分辨率。

- **`2026-12-05` | 规划定稿（无源码改动）**
  - **完成内容**：完成 `BOTWRecompMobile`（`37a5d50`）与 `LASRecomp`（`68fae109`）交叉审计，定稿原生 Metal + MetalFX、三端共存、5.25 GB iOS 窗口、动态 FFmpeg、Co-op 保留同步/跳过语音的分阶段计划与接力机制。
  - **改动文件**：`docs/APPLE-PORT-PLAN.md`
  - **验证结果**：仅更新文档，`git status -s` 确认源码零改动。
  - **下一步入口**：开始 `M0-1`，先核查 `runtime/platform.h` 与全仓 `#ifdef __ANDROID__` 分布，拆分平台特性宏。
- **`2026-12-05` | M0 公共核心修复（完成，待 Android 构建机回归）**
  - **完成内容**：
    - 特性宏矩阵落地（`runtime/platform.h`），`rt.h`/`kernel.h`/`dispatch.c` 按 `LARECOMP_DYN_BASE` 解耦；`settings.h` 将 `fps_mode`/`event_fps_unlock`/`thermal_cap`/`stick_deadzone`/`vibration` 移为全平台字段，`settings.c` 的默认值、载入、保存、RESTORE DEFAULTS 同步覆盖。
    - `runtime/nvn/backend.h` 中立契约 + `runtime/nvn/vulkan/backend_gfx.c` 的 `gfx_*` 转发；`framepace.c`、`widescreen.c`、`output_scale.c`、`cmdbuf.c`、`coop.c`/`coop_world.inc`、`menu.mm`、`touch_controls.mm`、`ui_theme.mm` 改用 `gfx_*`。macOS 预处理后的公共 C/UI 源中 `vk_*` 引用为 0（`clang -E | grep -c`）。
    - `kernel.c`：Darwin 条件变量改 `pthread_cond_timedwait_relative_np`（单调相对超时，不受 NTP/时区影响）；宿主线程栈改为 `BOTW_HOST_THREAD_STACK`（Android 256 MB / macOS 24 MB / iOS 6 MB）；`BOTW_CORE_TURNS` 在 Apple 启用，Watchdog 信号处理适配 Darwin `ucontext`；`wait_process_wide_key` 与 arbiter CAS 并发修复全平台启用；`_setjmp/_longjmp` 用于 unwind 路径。
    - `runtime/hle/guest_arena.{h,c}`：UnitHeap 缓冲区改在 Guest 窗口 `HEAP_BASE + HEAP_MAX` 之上的 256 MB arena 分配，重启 `RT_ON_RESET` 归零，避免 macOS 47-bit 宿主指针被游戏 39-bit 校验拒绝；`heaps.c` 改用该 arena，并区分 arena/宿主缓冲区的释放。
    - `tools/gamelib_entry.c`：Mach-O 不支持未定义弱数据引用（已用最小用例复现 `Undefined symbols _subsdk1_fn_addrs`），改为每个可选模块提供弱零定义、生成模块强符号覆盖；arm64-macOS 有/无强符号两种链接均通过。
    - `tools/gen.py` 生成的 setjmp 调用改 `BOTW_SETJMP`（Apple=`_setjmp`）；`tools/analyze.py` 延迟导入 `capstone`。
    - Linux-ism 清理：`objects.c` 的 `gettid` 改 `host_tid()`；`coop_menu.mm` 的 `ifaddrs` 覆盖 `__APPLE__`；`coop_stun.inc` 过滤 `awdl*`/`llw*`；`menu.mm` 的 `vk_low_ram` 改 `gfx_low_ram` 并把 LSFG 状态声明收进 Android 分支；`fopen("re")` 经实测 macOS 支持，保留。
  - **改动文件**：`runtime/platform.h`、`runtime/rt.h`、`runtime/kernel.{c,h}`、`runtime/dispatch.c`、`runtime/settings.{c,h}`、`runtime/hle/{heaps.c,setjmp.c,guest_arena.c,guest_arena.h,framepace.c,widescreen.c}`、`runtime/nvn/{backend.h,objects.c,cmdbuf.c,output_scale.c}`、`runtime/nvn/vulkan/backend_gfx.c`、`runtime/coop.c`、`runtime/coop_world.inc`、`runtime/coop_stun.inc`、`runtime/ui/{launcher.mm,menu.mm,coop_menu.mm,touch_controls.mm,ui_theme.mm}`、`tools/{gamelib_entry.c,gen.py,analyze.py,test_apple_compile.sh,test_guest_arena.c,test_guest_arena.sh}`、`docs/APPLE-PORT-PLAN.md`。
  - **验证命令与结果**：
    - `tools/test_apple_compile.sh` → `APPLE COMPILE CHECK OK: 68 sources (arm64-apple-macos26.0)`（`runtime/*.c`、`hle/*.c`、`services/*.c`、`nvn/*.c`、`nvn/maxwell/*.c` 与 `ui/*.mm`；排除 Android 专用 `benchmark*.c` 与需生成头的 `smaa_data.c`）。
    - `tools/test_guest_arena.sh` → `guest_arena: OK (base 0x7310000000, size 256 MB)`。
    - 最小 Mach-O 弱符号用例：未加弱定义时链接失败，加弱定义后无模块/有强模块两种链接均成功。
    - `git status -s`：仅上述源码/工具/文档改动，无构建产物入库。
  - **未验证 / 风险**：
    - 本机无 Android SDK/NDK/Gradle/JDK，`./gradlew assembleDebug` 与 Android 回归测试未运行；M0-6 仍需在构建机执行。改动对 Android 的影响按 `BOTW_*`/`LARECOMP_DYN_BASE` 均等于原 `__ANDROID__` 分支保持，但需真实构建确认。
    - `backend_gfx.c` 只能在 Android NDK 环境编译（依赖 volk/Vulkan 头），本机未编译；它只是对既有 `vk_*` 的薄转发。
    - arena 固定 256 MB（`HEAP_BASE + HEAP_MAX` 到 `GUEST_HI`）；UnitHeap 4x 放大若耗尽会静默回退到游戏原始尺寸（与改动前一致），M1c 真机压测时观察 `[heaps]` 日志。
    - Core turns 在 macOS 启用后行为与 Android 对齐，但尚无 macOS 真机运行验证（M1c）。
  - **下一步入口**：`M1a-1`，迁入 `LASRecomp/runtime/platform/{darwin_common.h,macos.c,posix_log.h}`（只读复制 + BOTW `null_read`/`plat_write_*`/MIT 归属），为 `runtime/platform/macos.c` 编译链接打通第一块；紧接着 `M1a-2` 建 `apple/deps/build_deps_macos.sh` 与顶层 `Makefile` macOS 分支。
- **`2026-12-05` | M1a-1 Darwin 平台层落地**
  - **完成内容**：
    - 从只读上游 `LASRecomp` v0.6.2 移植并适配 `runtime/platform/darwin_common.h`、`runtime/platform/macos.c`、`runtime/platform/posix_log.h`；文件头与 `NOTICE.md` 保留 `Copyright (c) 2026 Peiikai` MIT 归属。
    - `darwin_common.h`：`mach_absolute_time`/`mach_wait_until`、`task_info(TASK_VM_INFO).phys_footprint`、`THREAD_TIME_CONSTRAINT_POLICY` + `_check`、QoS（prio ≤44 → `USER_INTERACTIVE`）、`dladdr`/backtrace、`nftw` 删树、`plat_write_tracking_*` 空实现。
    - BOTW 专属故障容错：把 `runtime/platform/android.c` 的 `null_read`/`null_call_native` 移植到 Darwin `mcontext64`（`__ss.__x/__pc/__lr`、`__es.__esr` 的 WnR bit 6），覆盖 `SIGSEGV | SIGBUS`；每线程 1 MB 信号栈用 pthread key 析构函数在退出时释放，避免 in-place reboot 泄漏。
    - `macos.c`：`mach_vm_allocate(FIXED/OVERWRITE)`、`.app` 日志重定向（`botwrecomp.log` + 5 份轮转）、`CFUserNotificationDisplayAlert` 致命弹窗（附日志尾部）、`posix_spawn` 进程组/`plat_exec`/Rosetta 检测、`plat_system_info`、数据目录早期解析与 `paths.c` 规则一致。
    - `kernel.c` 在 Apple 上按 Switch 优先级设置宿主 QoS（`plat_thread_guest`）；`platform.h` 增补 Darwin 平台声明（`PlatSysInfo`、`plat_place_guest`、`plat_module_name` 等）与 `PLAT_PROC_SIGNALED`。
  - **改动文件**：`runtime/platform/{darwin_common.h,macos.c,posix_log.h}`（新增）、`runtime/platform.h`、`runtime/kernel.c`、`NOTICE.md`、`docs/APPLE-PORT-PLAN.md`、`tools/test_darwin_platform.{c,sh}`、`tools/test_null_read_lib.c`、`tools/test_apple_compile.sh`。
  - **验证命令与结果**：
    - `tools/test_apple_compile.sh` → `APPLE COMPILE CHECK OK: 69 sources (arm64-apple-macos26.0)`（新增 `runtime/platform/macos.c`）。
    - `tools/test_darwin_platform.sh` → 实际编译链接并运行：
      `system: macOS 26.7.2 (arm64), Apple M4, 10 cores, 16384 MB, folder`
      `[darwin] the game's code read address 0: zero, and on (botwgame+2e0, lr 104df4a6c)`
      `darwin platform: OK`
      覆盖：guest 窗口 claim/写/读/重置、单调时钟与 2 ms 精确等待、`plat_system_info`、子进程退出码、进程组 kill、`plat_remove_tree`、崩溃处理器到达 `rt_fault_report`、以及 BOTW 空页 read 返回 0 后继续执行。
  - **未验证 / 风险**：
    - 尚未链接完整 macOS 运行时（Metal 后端 `renderer.m`/`metal.m` 在 M1b 才迁入），因此平台层只做了独立冒烟测试，不是整包启动。
    - `plat_fatal_notice` 暂以日志尾部文本代替 `crash_explain.c` 的成因解释；不影响构建，M1c 再决定是否移植并改写其 LAS 地址表依赖。
    - iOS 的 `plat_place_guest` 仅声明，macos 分支不实现（M2a）。
  - **下一步入口**：`M1a-2`，以 `LASRecomp/Makefile` 与 `tools/build_deps_macos.sh`、`tools/bundle_macos.sh`、`tools/make_dmg.sh` 为模板建立 BOTW 顶层 `Makefile` 的 `PLATFORM=macos` 分支和 `apple/` 目录；先跑通 `make deps-macos` 与不依赖 Metal 的编译目标，再进入 M1b 的 `runtime/nvn/metal/` 迁入。
- **`2026-12-05` | M1a-2 macOS 构建系统、依赖与打包脚本**
  - **完成内容**：
    - 顶层 `Makefile`：`PLATFORM=macos`、Homebrew 开发依赖与 `DEPS=<prefix>` 固定依赖两种模式；`runtime-objs`（无 Metal 后端的全量编译目标）、`gen`、`gamelib`、`deps-macos`、`app`、`dmg`、`test-apple`；生成 SMAA C 字符串、`GAMELIB_ID`/`GAMELIB_FULL_ID`、heavy.txt `-O0`、`gamebuild.c` 的 macOS `GAMELIB_CFLAGS`/`GAMELIB_SHARED` 注入。Metal 后端缺失时 `make app` 明确报错而不是伪链接。
    - `apple/deps/build_deps_macos.sh`：从固定 URL/SHA256 构建 SDL3 3.4.18 与 FFmpeg 9.0.2（`--enable-shared --disable-static`、`@rpath`、LGPL 子集：VP8/VP9/Vorbis/Opus/H.264/AAC + matroska/mov + swscale），安装到 `build/deps-macos`，`minos 15.0`；`CHECK=1` 只下载校验。
    - `apple/macos/build_gamelib.sh`：`gen.py --simd asm`（macOS 固定窗口，无 `--dyn-base`）→ heavy.txt → `make gamelib`，产出 `build/macos/botwgame.dylib` + `.id`，并在无游戏文件时给出明确错误。
    - `apple/macos/bundle_macos.sh`：`.app` 组装、递归复制非系统 dylib 并改 `@rpath`、生成 `Info.plist`（bundle id 来自 `paths.h`、`NSLocalNetworkUsageDescription`）、图标 icns/字体/许可证、ad-hoc 签名与 `codesign --verify`、minos 校验、禁止 game code 与机器路径泄漏。
    - `apple/macos/make_dmg.sh` 与 `apple/README.md`。
  - **改动文件**：`Makefile`（新）、`apple/deps/build_deps_macos.sh`、`apple/macos/{build_gamelib.sh,bundle_macos.sh,make_dmg.sh}`、`apple/README.md`、`docs/APPLE-PORT-PLAN.md`。
  - **验证命令与结果**：
    - `make -j10 runtime-objs`（Homebrew SDL3/FFmpeg）→ 退出 0，`build/macos/rt` 下 **70 个 .o**；`make -q runtime-objs` → 0。
    - `make -j10 B=build/macos-deps DEPS=$PWD/build/deps-macos runtime-objs` → 退出 0，**70 个 .o** 全部用固定依赖头文件编译；`make -q ...` → 0。
    - `make deps-macos` → `deps_exit=0`；`build/deps-macos/lib` 产出 `libSDL3.0.dylib`、`libavcodec/libavformat/libavutil/libswscale`，`otool -l` 显示全部 `minos 15.0`。
    - `CHECK=1 make deps-macos` → `deps sources verified ... (SDL3 3.4.18, FFmpeg 9.0.2)`。
    - `apple/macos/bundle_macos.sh` 以探针可执行文件（真实加载 SDL3+FFmpeg）运行 → `build/BOTW Recomp.app: 9.5M, 5 dylibs, macOS 15.0+`，`codesign --verify --strict` 通过，`Frameworks/` 为 5 个 @rpath 动态库，`Info.plist` 的 bundle id/版本/`LSMinimumSystemVersion` 正确。
    - `make app`（Metal 未就绪）→ `the Metal backend is not ported yet (M1b: runtime/nvn/metal/)`，退出非 0；`make gen` 无 `extracted/exefs`、`make gamelib` 无生成代码时均给出明确错误。
    - `tools/test_apple_compile.sh` → 69 源通过；`tools/test_guest_arena.sh`、`tools/test_darwin_platform.sh` 继续通过。
  - **未验证 / 风险**：
    - 没有可用的游戏 `exefs`（`/Volumes/MacOS_External_SSD/Downloads/BOTW/publish` 只有模拟器文件，无 `main.npdm`），因此 `build_gamelib.sh` 只验证了脚本语法、错误分支与 Makefile 规则，未实际生成/链接 `botwgame.dylib`。
    - `make app` 的完整链接要等 M1b 的 Metal 后端；当前 `bundle_macos.sh` 只以探针验证了打包链路，不是游戏 .app。
    - Android 构建机回归（M0-6）仍缺 SDK/NDK/Gradle 环境。
  - **下一步入口**：`M1a-3`，`runtime/nvn/maxwell/translate.c` 的 MSL 路径升级：先补 `SMAP_BUFFER_INDEX 22`/`MSL_MAX_SAMPLERS 16` 与 `emit_tmml` 24.8 LOD，再镜像 VS `1/256` 舍入、Gather 偏移、VS `rscale`/缩放 `TXQ`、结构化控制流与整型纹理；逐项用 `tools/test_apple_compile.sh` 和 `xcrun metal` 离线编译校验。
- **`2026-12-05` | M1a-3 Maxwell→MSL 路径升级**
  - **完成内容**：
    - `runtime/nvn/maxwell/shader.h`：新增 `MSL_MAX_SAMPLERS 16` 与 `SMAP_BUFFER_INDEX 22`，记录 MSL sampler 槽表契约（>16 纹理时 `array<sampler,16> ss [[sampler(0)]]` + `constant uint *smap [[buffer(22)]]`；GLSL 的 `GMISS_BUFFER_INDEX` 也是 22，但两种方言不会同时发射）。
    - `translate.c` MSL 入口：>16 纹理时只声明 texture，sampler 走数组并在函数体开头 `sampler sN = ss[smap[N]]`；顶点着色器 >16 纹理明确报错（Metal 顶点 stage 限制，与 LASRecomp 一致）。
    - `emit_tmml`：MSL fragment 用 `t.calculate_clamped_lod(s, coord)` 与 `calculate_unclamped_lod` 生成 `.x/.y` 的 24.8 定点（负 LOD 截 0，与 GLSL `textureQueryLod` 语义一致）；数组/3D/Cube 重载按 Metal 实际签名（数组不传 layer）验证通过。
    - VS 1/256 纹素舍入：新增 MSL 模板 `snap_vs2`，`emit_tex`/`emit_texs` 的顶点 2D 采样按 guest texel（`get_width(lv)/rscale`）舍入；顶点隐式 LOD 统一改为 `level(0)`，bias 模式在顶点转为显式 level（与 GLSL 路径一致）。
    - VS `rscale`：`RSC2` 不再对 MSL 顶点短路，入口按需绑定 `constant float4 *rscale [[buffer(18)]]`；缩放 `TXQ` 在 MSL 顶点也除以 `rscale` 报告 guest 尺寸。
    - Gather：新增 `snap_gather2` 模板，TLD4/TLD4S 的 MSL 2D gather 坐标按 `floor(uv * guest_size * 256 + 0.5) + 0.25` 调整，镜像 GLSL 的草地暗点修复。
    - 结构化控制流：`maxwell_static_stacks` 解析不再限定 `c->glsl`，MSL 最终发射新增 `c->structured` 分支（`do { ... } while(false)`，不再生成 `switch(pc)` 状态机）。
  - **改动文件**：`runtime/nvn/maxwell/shader.h`、`runtime/nvn/maxwell/translate.c`、`tools/test_msl_paths.c`、`tools/test_msl_paths.sh`、`Makefile`（`test-msl` 目标）、`docs/APPLE-PORT-PLAN.md`。
  - **验证命令与结果**：
    - `xcodebuild -downloadComponent MetalToolchain` → `Done downloading: Metal Toolchain 17F109`（687.9 MB；本机 Xcode 26.6 原先缺 Metal 工具链）。
    - `tools/test_msl_paths.sh` → 合成 8 个程序（frag_smap、frag_tmml、frag_tmml_array、frag_tmml_3d、frag_tmml_cube、vert_snap、frag_gather、frag_struct），断言全部通过；`MSL paths: 8 metal files compiled with xcrun metal`（`-mmacosx-version-min=15.0`，0 error）。
    - `tools/test_apple_compile.sh` → `APPLE COMPILE CHECK OK: 69 sources (arm64-apple-macos26.0)`。
    - `make -j10 runtime-objs` / `make -q runtime-objs` → 0，70 个对象仍全部可编译。
    - `tools/test_guest_arena.sh`、`tools/test_darwin_platform.sh` 继续通过；`git diff --check` 干净。
  - **未验证 / 风险**：
    - 第 4.1 节第 6 项“整型纹理声明”暂缓：`ShaderTexture` 只有维度 `type`，翻译器没有每个纹理槽的分量类型（uint/int/float）输入；需要 M1b 的 renderer 把 NVN 纹理格式种类传入翻译 key/缓存。若强行声明会猜错类型并破坏现有浮点纹理采样。
    - MSL 结构化控制流的真实 BOTW 大型着色器尚未跑（无游戏 exefs）；合成分支程序只验证了代码生成与 Metal 语法。
    - >16 纹理的 `smap` 槽表需要 M1b `renderer.m` 按 sampler 状态去重并绑定 buffer 22；当前只验证了 shader 侧契约。
  - **下一步入口**：`M1b-1`，迁入 `LASRecomp/runtime/nvn/{metal.m,renderer.m,rqueue.c,rqueue.h}` 到 `runtime/nvn/metal/`，先让 Metal 后端实现 `backend.h`/`gfx_*` 并链接 `make app`，再完成 `smap`/VS rscale 绑定与第 4.2 节 12 项 BOTW 嫁接。
- **`2026-12-05` | M1b-1 Metal 后端点亮（链接/打包/启动器渲染）**
  - **完成内容**：
    - 从本仓 git `4bd6f946^` 恢复 BOTW 原生 Metal 后端到 `runtime/nvn/metal/{metal.m,renderer.m}`（1182 + 2596 行）。选择它的原因：`runtime/nvn/renderer.h` 与当前 HEAD 完全一致，`nvn.h` 仅新增字段（旧后端按新头文件编译，字段按名访问），且它已是 BOTW 专用（16-byte 纹理视图、宽屏、MetalFX、SMAA、BC 格式、启动器/菜单），不依赖 LAS 的 `game_addresses/rando/recolour/weather/screen_filter/interp/shader_prep` 等模块（第 2.2 节红线）。
    - 新增 `runtime/nvn/metal/backend_gfx.m`：Metal 侧 `gfx_*` 全部实现（同步队列语义、GPU 名称/显示 Hz/MetalFX 存在但帧时间返回 -1）、`backend_vsync_offset()`（暂 false）、`renderer_get_scene_scale()` 别名、`gfx_imgui_texture_rgba()`。
    - `renderer.m` 接入 M1a-3 契约：>16 纹理时按 `id<MTLSamplerState>` 去重，绑定 `array<sampler,16>` 槽位到 fragment/compute，并把每纹理槽号写入 `buffer(22)`（`SMAP_BUFFER_INDEX`）；顶点阶段按 `vi->uses_rscale` 绑定 `buffer(18)`（此前仅 fragment）。
    - 修复 macOS 启动崩溃：launcher `version_rows()`、menu tab、option_rows 的 `ImGui::SetFocusID(GetItemID())` 在窗口首帧被 skip 时 id 为 0，触发 ImGui 断言；现在 id 为 0 时跳过。
    - 新增 `runtime/hle/benchmark_stub.c`（Android 专用 benchmark 的 macOS 空实现）、`settings_core_turns()` 非 Android 返回 false、`touch_hud_top()` 非触屏返回 false。
  - **改动文件**：`runtime/nvn/metal/{metal.m,renderer.m,backend_gfx.m}`（新）、`runtime/nvn/metal/` 目录、`runtime/hle/benchmark_stub.c`、`runtime/hle/widescreen.c`、`runtime/settings.c`、`runtime/ui/{launcher.mm,menu.mm,option_rows.mm}`、`docs/APPLE-PORT-PLAN.md`。
  - **验证命令与结果**：
    - `make -j10 app` → 退出 0；`build/mac15/botwrecomp` 链接成功；`apple/macos/bundle_macos.sh` → `build/BOTW Recomp.app: 13M, 5 dylibs, macOS 15.0+`；`codesign --verify --strict` 通过。
    - `LARECOMP_HIDDEN=1 LARECOMP_DATA_ROOT=<tmp> ./build/mac15/botwrecomp` 运行 8 秒无崩溃，日志：`[paths] data: ... (game version 100)`、`[launcher] banner: off ...`。
    - `LARECOMP_HIDDEN=1 LARECOMP_LAUNCHER_SHOT=120 ...` → 退出 0，生成 `<data root>/build/launcher.png`，`file` 报告 `PNG image data, 2560 x 1440, 8-bit/color RGB`：Metal 窗口、MetalFX/输出缩放、ImGui 启动器均真实工作。
    - `make -q runtime-objs` → 0（默认 B=build/macos 全部最新）；`tools/test_apple_compile.sh` → `APPLE COMPILE CHECK OK: 70 sources`；`tools/test_msl_paths.sh` → `MSL paths: 8 metal files compiled with xcrun metal`；`tools/test_guest_arena.sh`、`tools/test_darwin_platform.sh` 通过；`git diff --check` 干净。
  - **未验证 / 风险**：
    - 没有游戏 `exefs`，因此只验证到启动器；主世界未启动（`extracted/` 为空）。
    - 旧 Metal 后端为同步执行：`gfx_async_on()==false`，`rqueue.{c,h}` 未接入；CMake/Makefile 里没有 `runtime/nvn/metal/rqueue.c`。
    - 第 4.2 节 12 项大部分未完成：`CMD_BIND_TEXTURES_DEFERRED`、`CMD_SET_DEPTH_CLAMP`、`CMD_BARRIER`、bindless 句柄、`flags&0x40` 线性地形、线性 RT GPU→CPU 回写、3D RT、`RS_SCENE`+MetalFX 最佳插入点、macOS 16-bit 展开、命令列表快照仍需逐项核对/实现；旧后端虽已含 `CMD_SET_DEPTH_CLAMP`/部分宽屏，但未按 0.6.4-beta 的 NVN 前端逐项验证。
    - M0-6 Android 回归仍缺 SDK/NDK/Gradle 环境。
  - **下一步入口**：`M1b-2`，第一步移植 `LASRecomp/runtime/nvn/rqueue.{c,h}` 并接通 Metal 的异步渲染队列（需补 `renderer_submit_seq`/`renderer_issued_seq`/`backend_present_now`/`backend_upload_now`/`backend_pool_push/pop`，并让 `objects.c` 的 submit/present/fence 走 `rq_*`）；随后按第 4.2 节优先级嫁接 `CMD_BIND_TEXTURES_DEFERRED`、线性 RT 回写、`CMD_SET_DEPTH_CLAMP`、3D RT、`RS_SCENE`+MetalFX 场景上采样；每步用 `make app` + 启动器截图验证，若有 exefs 再进主世界。
- **`2026-12-05` | M1b-2 第一步：异步渲染队列 + 首批 CMD 嫁接**
  - **完成内容**：
    - 移植 `LASRecomp/runtime/nvn/rqueue.{c,h}` 到 `runtime/nvn/metal/`，适配 BOTW：去掉 LAS 的 `interp_replay_ns`/`kernel_hang_hooks`/`plat_thread_perf_core` 依赖，线程 id 改查 `kernel_current_thread()`，hang dump 段暂不移植。
    - Metal 后端接通 rqueue：`metal.m` 的 `backend_present` 在 `rq_on()` 时入队，新增 `backend_present_now`/`backend_represent` 队列路径、`backend_upload_now`、`backend_pool_push/pop`；`renderer.m` 增 `renderer_submit_seq`/`renderer_issued_seq`；`renderer_upload_rgba` 在游戏线程复制并入队、在渲染线程直接上传。
    - `objects.c`：`nvnQueueSubmitCommands` 在 Metal 上 `rq_submit`；`nvnQueueFenceSync` 用 `rq_fence_seq`；`nvnSyncWait` 先 `rq_wait_item` 再 `renderer_wait_seq`；`nvnQueueFinish` 先 `rq_drain`；`nvn_sync_set_seq` 在渲染线程不再覆盖入队时分配的 item 号。
    - `renderer.m` 新命令：`CMD_BIND_TEXTURES_DEFERRED`（按运行时的 guest 句柄数组绑定，BOTW 1.8.2 世界光照）、`CMD_SET_DEPTH_CLAMP`（draw 前 `setDepthClipMode:`）、`CMD_BARRIER`（结束当前 pass）、`CMD_SET_LINE_WIDTH`/`CMD_SET_POINT_SIZE`（记录/忽略）。
    - 新增 `tools/test_rqueue.{c,sh}` 单测（stub backend，验证 201 次 submit 顺序、present、upload、fence/drain）。
  - **改动文件**：`runtime/nvn/metal/rqueue.{c,h}`（新）、`runtime/nvn/metal/{metal.m,renderer.m}`、`runtime/nvn/objects.c`、`Makefile`（`RT_SRC` 加 rqueue.c、`RT_HDRS` 加 metal 头）、`tools/test_rqueue.{c,sh}`、`docs/APPLE-PORT-PLAN.md`。
  - **验证命令与结果**：
    - `tools/test_rqueue.sh` → `[rq] render thread on (first asked by guest thread 0)` / `rqueue: OK (201 executes, 1 presents, 1 uploads)`。
    - `make -j10 app` → 退出 0；`build/BOTW Recomp.app: 13M, 5 dylibs, macOS 15.0+`；`codesign --verify --strict` 通过。
    - `LARECOMP_HIDDEN=1 LARECOMP_LAUNCHER_SHOT=120 ...` → 退出 0，`launcher.png: PNG image data, 2560 x 1440`；日志含 `[rq] render thread on`。
    - `make -q runtime-objs` → 0；`tools/test_apple_compile.sh` → 71 sources；`tools/test_msl_paths.sh` → 8 metal files；`test_guest_arena`/`test_darwin_platform` 通过；`git diff --check` 干净。
  - **未验证 / 风险**：
    - 无游戏 `exefs`，rqueue 的真实 NVN 帧循环未跑；单测只覆盖队列语义，启动器不走 NVN submit。
    - 纹理销毁仍是 BOTW 的 `RETIRE_FRAMES` 路径，没有走 `rq_destroy_texture`（异步队列下理论上可能提前释放；需在主世界压测时改走队列或在 `texture_release` 前 drain）。
    - 线性 RT 回写、3D RT、`RS_SCENE`+MetalFX、bindless、16-bit 展开、命令快照仍未做；`CMD_BARRIER` 目前只 end_pass，未做 RT 反馈快照刷新。
  - **下一步入口**：线性 RT 回写（`flags & 0x40`）——在 `renderer.m` 的 pass 结束/RT 切换时把线性目标按 `nvn_linear_rt_pitch` 拷回 guest，并在 load 前上传；随后 3D RT、`RS_SCENE`+MetalFX、bindless。
- **`2026-12-05` | M1b-2：线性渲染目标 GPU→CPU 回写**
  - **完成内容**：
    - `runtime/nvn/metal/linear_wb.h`：`metal_linear_pitch(flags, stride, aligned)`（0x10 → `t->stride`，0x40 → `nvn_linear_rt_pitch`）与 `metal_linear_rows_copy`（按 guest pitch 逐行拷贝，拒绝 pitch < row）。
    - `renderer.m`：`linear_wb_eligible()` 限定单 level/单 layer/单 sample、`FormatInfo.bw==bh==1`、`bpb != 3`、Metal texel 与 guest 字节一致（`renderer_format_guest_copy`）；`end_pass()` 在结束编码器后把线性颜色/深度目标 blit 到 shared `MTLBuffer`，提交当前 command buffer 并等待，再按 guest pitch 写回 `t->addr`；`begin_pass()` 在目标尚未 GPU-owned 时先 `renderer_texture(t,nil,false)` 从 guest 上传（CPU 初始化/上次回写后的内容），再以 `MTLLoadActionLoad` 继续。
    - `metal.m`：`renderer_format_guest_copy()`（排除 RGB→RGBA 展开、比较 Metal texel 字节数与 guest bpb）；`upload_texture` 的 linear 分支支持 `flags & 0x40`（按 `nvn_linear_rt_pitch` 取源行距），此前只认 0x10。
    - 新增 `tools/test_linear_wb.{c,sh}`：128 对齐 pitch、0x10 stride、行拷贝不越界、pitch<row 拒绝。
  - **改动文件**：`runtime/nvn/metal/{linear_wb.h,renderer.m,metal.m}`、`tools/test_linear_wb.{c,sh}`、`docs/APPLE-PORT-PLAN.md`。
  - **验证命令与结果**：
    - `tools/test_linear_wb.sh` → `linear_wb: OK`。
    - `make -j10 app` → 退出 0；`build/BOTW Recomp.app: 13M, 5 dylibs, macOS 15.0+`；`codesign --verify --strict` 通过。
    - `LARECOMP_HIDDEN=1 LARECOMP_LAUNCHER_SHOT=120 LARECOMP_LOG_WRITEBACK=8 ...` → 退出 0；`launcher.png: PNG image data, 2560 x 1440`（启动器无线性 RT，日志无回写属预期）。
    - `tools/test_rqueue.sh` → `rqueue: OK (201 executes, 1 presents, 1 uploads)`；`tools/test_apple_compile.sh` → 71 sources；`make -q runtime-objs` → 0；`git diff --check` 干净。
  - **未验证 / 风险**：
    - 无游戏 `exefs`，地形高度 tile（256x256 R16）的实际回写/脚部落地未验证；启动器不创建线性 RT。
    - 回写是同步的（`end_pass` 内提交并 `waitUntilCompleted`），有线性目标的帧可能多一次 GPU 等待；M1c 主世界压测后改为 completed handler/槽位异步。
    - 目前只接受 Metal texel 与 guest 字节一致的格式（排除 RGB 展开）；16-bit 打包格式展开后需另写回写转换。
  - **下一步入口**：3D 纹理渲染目标（`depthPlane`/3D 视图 + 体噪声 mip 预上传），随后 `RS_SCENE`+MetalFX、bindless、16-bit 展开、命令列表快照。
- **`2026-12-05` | M1b-2：3D 纹理渲染目标**
  - **完成内容**：
    - `renderer.m` 的 `begin_pass()`：`NvnTexture.target == 2`（3D）时不再走 slice 视图，直接把 3D 纹理作为附件，按 `NvnTextureView` 设置 `level`（base_level）与 `depthPlane`（min_layer，按该 mip 的深度裁剪到有效范围）；3D 深度/模板附件同样设置 `level`/`depthPlane`。
    - 3D 首次绘制前，若目标尚未 GPU-owned，先 `renderer_texture(t,nil,false)` 把 CPU 填充的体数据（BOTW 32x32x32 噪声体/颜色 LUT）上传；随后才以 `MTLLoadActionLoad` 绘制 mip。
    - `attachment_formats()`/`rt_color_format()`/`rt_depth_format()`：3D 目标按 `NvnTextureView.format`（若有）选择 Metal 像素格式，不再为 3D 创建 slice 视图；颜色格式视图用 `v.setmask &= ~(1|2)` 只保留格式转换。
    - 新增 `tools/test_metal_3d_rt.m`/`.sh`：用真实 Metal 3D 纹理的 8 个 slice，以 `depthPlane` 分别 clear，再按 `sourceOrigin.z=3` 读回，验证 `depthPlane` 与 3D slice 寻址。
  - **改动文件**：`runtime/nvn/metal/renderer.m`、`tools/test_metal_3d_rt.m`、`tools/test_metal_3d_rt.sh`、`docs/APPLE-PORT-PLAN.md`。
  - **验证命令与结果**：
    - `tools/test_metal_3d_rt.sh` → `metal_3d_rt: OK (8 slices, depthPlane 3 read back as 96,64,128,255)`。
    - `make -j10 app` → 退出 0；`build/BOTW Recomp.app: 13M, 5 dylibs, macOS 15.0+`；`codesign --verify --strict` 通过。
    - `LARECOMP_HIDDEN=1 LARECOMP_LAUNCHER_SHOT=120 ...` → 退出 0；`m1b2-3drt-launcher.png: PNG image data, 2560 x 1440`。
    - `tools/test_linear_wb.sh`、`tools/test_rqueue.sh`、`tools/test_apple_compile.sh`（71 sources）、`tools/test_msl_paths.sh`（8 metal files）、`make -q runtime-objs`、`git diff --check` 全部通过。
  - **未验证 / 风险**：
    - 无游戏 `exefs`，BOTW 的 8x8x8 颜色 LUT 与 32x32x32 噪声体的实际绘制/采样未进主世界验证；启动器不创建 3D RT。
    - 3D 目标若使用非本机支持的视图格式（view format），Metal 可能需要格式兼容的 3D 视图；当前按 `newTextureViewWithPixelFormat` 尝试，失败时回退基础纹理但 pipeline 格式可能与实际不符，需主世界验证。
    - 3D 目标未做线性回写（线性回写限定单层/单样本），这符合 BOTW 3D 体数据由 GPU 采样而非 CPU 读取的用法；若后续发现 CPU 读取需扩展。
  - **下一步入口**：`RS_SCENE`+MetalFX 场景节点；随后 bindless、macOS 16-bit 展开、命令列表快照。
- **`2026-12-05` | M1b-2：RS_SCENE + MetalFX 场景上采样**
  - **完成内容**：
    - `runtime/nvn/metal/scale_group.h`：与 Vulkan `tex_scale_group` 同规则分类——16:9 2D/2D array、单 sample、flags 8/1、≥32x16；display 或 1920x1080 及其 1/2/1/4/1/8 → `RS_OUT`，其余 16:9 渲染目标 → `RS_SCENE`。
    - `metal.m`：`TexBackend.rs_group`，`g_rs[3][2]`（none/out/scene）；`renderer_set_scale` 设 OUT、`renderer_set_scene_scale` 设 SCENE；纹理按组分配/在组 scale 变化时重建；`renderer_texture_group()` 供 renderer 查询；present 同时设置两个 scale。
    - `metal.m` 新增独立的 `MTLFXSpatialScaler`（`renderer_metalfx_scene`）：场景图 → 最终图像尺寸，8-bit unorm 用 Perceptual、10-bit/float 用 Linear，独立输出纹理避免与 present 的 scaler 冲突。
    - `renderer.m` 新增 `scene_upscale_draw()`：在绘制前识别“RS_OUT 颜色目标 + 覆盖大部分画面的 composite draw + 全尺寸 RS_SCENE 纹理”，结束当前 pass，用 MetalFX 把场景升到最终图像尺寸，再以 `st.rt_dirty` 重开 pass；`bind_textures` 对该纹理槽替换为 upscaled 纹理并把 `tex_sc` 设为 `ow/guest_width`，让着色器 `rscale` 与 1:1 采样一致；带格式/ swizzle view 的纹理跳过（保留游戏自身采样）。
  - **改动文件**：`runtime/nvn/metal/{metal.m,renderer.m,scale_group.h}`、`tools/test_scale_group.{c,sh}`、`tools/test_metalfx_scene.{m,sh}`、`docs/APPLE-PORT-PLAN.md`。
  - **验证命令与结果**：
    - `tools/test_scale_group.sh` → `scale_group: OK`（1600x900/1280x720/800x450 → SCENE；1920x1080/960x540/display → OUT；非 16:9/无 flags → NONE）。
    - `tools/test_metalfx_scene.sh` → `metalfx_scene: OK (1600x900 -> 1920x1080, centre 40,90,140,255)`（真实 MTLFXSpatialScaler 编解码）。
    - `make -j10 app` → 退出 0；`build/BOTW Recomp.app: 13M, 5 dylibs, macOS 15.0+`；`codesign --verify --strict` 通过。
    - `LARECOMP_HIDDEN=1 LARECOMP_LAUNCHER_SHOT=120 ...` → 退出 0；`m1b2-scene-launcher.png: PNG image data, 2560 x 1440`。
    - `tools/test_metal_3d_rt.sh`、`tools/test_linear_wb.sh`、`tools/test_rqueue.sh`、`tools/test_apple_compile.sh`（71 sources）、`tools/test_msl_paths.sh`（8 metal files）、`make -q runtime-objs`、`git diff --check` 全部通过。
  - **未验证 / 风险**：
    - 无游戏 `exefs`，真实 composite draw 的识别、场景纹理尺寸（1600x900/1280x720）与 MetalFX 输出未进主世界验证；启动器不创建 NVN 场景。
    - 场景纹理带格式/swizzle view 时跳过上采样，BOTW 快速菜单的 alpha-one 场景副本仍走原采样；需主世界确认是否影响观感。
    - 场景上采样与 present 的 MetalFX 各自持有 scaler/output；同一帧多次不同场景尺寸会重建，可能造成短 hitch。
  - **下一步入口**：bindless 纹理句柄解析（`exec.c:4625-4633` 的 `st_->bindless` 查表）；随后 macOS 16-bit 展开与命令列表快照。
- **`2026-12-05` | M1b-2：bindless 纹理句柄解析**
  - **完成内容**：
    - 新增 `runtime/nvn/metal/bindless.h`：`metal_texture_handle()` —— 普通绑定按 `handle_offset` 从 32 槽 texture pool 句柄表取 64 位句柄；bindless 按 `bindless_cbuf`/`bindless_offset` 从已绑定的 uniform buffer（`st.ubuf[stage][cbuf - cbuf_base]`）读取 32 位句柄，越界/无 buffer 返回 0。
    - `renderer.m` 新增 `shader_texture_handle(stage, ShaderTexture*)`，替换 draw/compute/`shader_texture_object`/scene upscale 中所有直接 `handle_offset` 读取；`ShaderTexture.bindless`（TMML.B 等）现在能定位实际纹理。
    - 与 Vulkan `exec.c:4623-4633` 的 `shader_texture_handle` 语义一致；`cbuf_base` 沿用运行时（默认 3），uniform buffer 范围用 `st.ubuf` 的 `Range{addr,size}`。
    - 新增 `tools/test_bindless.{c,sh}`：普通 slot 0/5、越界 slot、bindless 32-bit handle、offset 越界、空 buffer。
  - **改动文件**：`runtime/nvn/metal/{bindless.h,renderer.m}`、`tools/test_bindless.{c,sh}`、`docs/APPLE-PORT-PLAN.md`。
  - **验证命令与结果**：
    - `tools/test_bindless.sh` → `bindless: OK`。
    - `make -j10 app` → 退出 0；`build/BOTW Recomp.app: 13M, 5 dylibs, macOS 15.0+`；`codesign --verify --strict` 通过。
    - `LARECOMP_HIDDEN=1 LARECOMP_LAUNCHER_SHOT=120 ...` → 退出 0；`launcher.png: PNG image data, 2560 x 1440`。
    - `make -q runtime-objs` → 0；`tools/test_apple_compile.sh` → 71 sources；`test_scale_group`/`test_metal_3d_rt`/`test_metalfx_scene`/`test_linear_wb`/`test_rqueue` 通过；`git diff --check` 干净。
  - **未验证 / 风险**：
    - 无游戏 `exefs`，bindless 实际 shader（TMML.B）与主世界光照/粒子未验证；启动器不执行 NVN draw。
    - 当前翻译器对 TEX.B（bindless 采样）仍与 LASRecomp v0.6.2 一样报 `bindless tex`（BOTW 已知使用 TMML.B；若后续版本使用 TEX.B，需在 `emit_tex` 中按 `handle_cbuf`/`bindless_slot` 补采样路径）。
    - 32 位句柄的 texture index/sampler index 解析沿用现有格式；非 0 高位/特殊句柄（如 0xFFFFFFFF）会落到 dummy 纹理，需主世界确认。
  - **下一步入口**：macOS 16-bit 打包格式（ABGR4/B5G6R5/A1BGR5）CPU 展开至 RGBA8；随后命令列表快照。
- **`2026-12-05` | M1b-2：macOS 16-bit 打包纹理展开**
  - **完成内容**：
    - 新增 `runtime/nvn/metal/pack16.h`：`metal_unpack16(kind, uint16, out[4])` 将 ABGR4（A4B4G4R4）、B5G6R5、A1BGR5 解到 RGBA8；整数舍入 `(v*255 + max/2)/max`。
    - `metal.m`：`MtlFormat.expand16`；macOS 上 NVN 0x39/0x3A/0x3B/0x3C/0x95/0x96/0x97 映射为 `MTLPixelFormatRGBA8Unorm` + 展开 kind（iOS 保留原生 ABGR4/B5G6R5/A1BGR5）；上传时在 de-swizzle 后逐 texel 展开，行宽改为 `wb*4`，再 blit 到 RGBA8 纹理。
    - `renderer_format_guest_copy()` 排除 `expand16`，避免把展开后的纹理误当线性回写目标。
    - 新增 `tools/test_pack16.{c,sh}`：全 0/全 1、ABGR4 分量、B5G6R5 红/绿、A1BGR5 alpha/red。
  - **改动文件**：`runtime/nvn/metal/{pack16.h,metal.m}`、`tools/test_pack16.{c,sh}`、`docs/APPLE-PORT-PLAN.md`。
  - **验证命令与结果**：
    - `tools/test_pack16.sh` → `pack16: OK`。
    - `make -j10 app` → 退出 0；`build/BOTW Recomp.app: 13M, 5 dylibs, macOS 15.0+`；`codesign --verify --strict` 通过。
    - `LARECOMP_HIDDEN=1 LARECOMP_LAUNCHER_SHOT=120 ...` → 退出 0；`launcher.png: PNG image data, 2560 x 1440`。
    - `make -q runtime-objs` → 0；`tools/test_apple_compile.sh` → 71 sources；`test_bindless`/`test_scale_group`/`test_metal_3d_rt`/`test_metalfx_scene`/`test_linear_wb`/`test_rqueue` 通过；`git diff --check` 干净。
  - **未验证 / 风险**：
    - 无游戏 `exefs`，真实 16-bit 打包纹理（BOTW UI/地形）未在启动器路径出现；展开逻辑仅单元测试。
    - 0x95/0x96/0x97 的分量位置按 Vulkan 映射（R5G5B5A1）与注释（BGR5/BGR5A1/A1BGR5）统一处理；若主世界颜色异常，需按实际格式细分。
    - 展开后纹理为 RGBA8，采样精度从 5/6/4 位提升到 8 位，颜色应更平滑；渲染目标若使用这些格式，写回/混合语义按 RGBA8，需主世界验证。
  - **下一步入口**：命令列表快照（rqueue 异步翻译前保护控制/命令内存与描述符），完成后 M1b-2 收口。
- **`2026-12-05` | M1b-2 收口：命令列表快照**
  - **完成内容**：
    - `runtime/nvn/metal/rqueue.c` 新增命令列表快照：`rq_submit()` 在入队前调用 `snap_list()`，按 `CMD_JUMP`/`CMD_CALL`（深度 ≤8）展开复制记录到私有缓冲，追加 `CMD_END`；渲染线程执行副本后 `snap_buf_put` 归还 4 槽缓冲池（单块上限 8 MB，`LARECOMP_NO_LIST_COPY=1` 可关）。
    - `Item.copy` 记录副本指针；`rq_submit` 对副本做 fence prescan，避免游戏随即复写控制/命令内存后丢 fence。
    - 与 BOTW Vulkan 异步队列 `snap_list` 同策略；`tools/test_rqueue.c` 增加“submit 后改写原 list，渲染线程仍看到旧值”的断言。
  - **改动文件**：`runtime/nvn/metal/rqueue.c`、`tools/test_rqueue.c`、`docs/APPLE-PORT-PLAN.md`。
  - **验证命令与结果**：
    - `tools/test_rqueue.sh` → `rqueue: OK (202 executes, 1 presents, 1 uploads)`（含快照语义）。
    - `make -j10 app` → 退出 0；`build/BOTW Recomp.app: 13M, 5 dylibs, macOS 15.0+`；`codesign --verify --strict` 通过。
    - `LARECOMP_HIDDEN=1 LARECOMP_LAUNCHER_SHOT=120 ...` → 退出 0；`m1b2-snap-launcher.png: PNG image data, 2560 x 1440`。
    - 全部单测通过：`test_bindless`/`test_pack16`/`test_scale_group`/`test_metal_3d_rt`/`test_metalfx_scene`/`test_linear_wb`/`test_rqueue`；`tools/test_apple_compile.sh` 71 sources；`tools/test_msl_paths.sh` 8 metal files；`make -q runtime-objs` 0；`git diff --check` 干净。
  - **未验证 / 风险**：
    - 无游戏 `exefs`，快照在真实 NVN frame loop 的压力/正确性未验证；单测覆盖改写原 list 的场景。
    - 快照只覆盖命令记录；uniform buffer/描述符池仍依赖游戏的 fence 纪律（与 LAS rqueue 契约一致），主世界若出现描述符复用问题需扩展快照范围。
    - `CMD_CALL` 深度 >8 时按原记录复制（与 Vulkan 异步一致），极深调用仍需验证。
  - **下一步入口**：`M1c-1` 主世界验收——需要用户提供游戏 `exefs`；否则转 M2a-1（iOS 平台层）。
- **`2026-12-05` | M2a-1：iOS 平台层迁入**
  - **完成内容**：
    - 从只读上游 `LASRecomp` v0.6.2 迁入并适配：`runtime/platform/ios.c`、`ios_glue.m`、`ios_bookmark.m`、`ios_picker.m`、`ios_prompt.m`、`ios_sdl.h`、`ios_internal.h`、`ios.entitlements`、`runtime/ui/mobile/touch_safe.h`；`NOTICE.md` 的 MIT 归属扩展到 iOS 文件。
    - `ios.c`：Mach guest 窗口/`plat_place_guest`（1 GB 对齐、2^39 以下最小空洞 + vm map 诊断）、`plat_ios_memory_entitled`、`os_proc_available_memory` 预算日志、Documents 日志、SDL fatal box（日志尾部）、`plat_spawn`/`proc_wait`/`proc_kill` 空实现（iOS 不启动子进程）。
    - `ios_glue.m`：Documents/bundle/OS 版本、iPad 判定、Metal HUD 快捷项（保留 SDL scene delegate hook）；去掉 randomizer seed 快捷项与 `rando.h` 依赖。
    - `ios_bookmark.m`/`ios_picker.m`/`ios_prompt.m`：Security-Scoped Bookmark、UIDocumentPicker 文件夹/文件选择、`shareddocuments://`、UIAlertController 文本输入；类名改 `BOTW*`，显示名 `BOTW Recomp`。
    - `ios.entitlements`：`increased-memory-limit` + `com.apple.developer.networking.multicast`。
    - `platform.h` 增补 PLAT_IOS 声明；新增 `tools/test_ios_compile.sh` 与 `make test-ios`。
  - **改动文件**：`runtime/platform/{ios.c,ios_glue.m,ios_bookmark.m,ios_picker.m,ios_prompt.m,ios_sdl.h,ios_internal.h,ios.entitlements}`、`runtime/ui/mobile/touch_safe.h`、`runtime/platform.h`、`NOTICE.md`、`Makefile`、`tools/test_ios_compile.sh`、`docs/APPLE-PORT-PLAN.md`。
  - **验证命令与结果**：
    - `tools/test_ios_compile.sh` → `IOS COMPILE CHECK OK: 5 sources (arm64-apple-ios16.4)`（iPhoneOS 26.5 SDK；`ios.c` + 4 个 UIKit `.m`）。
    - macOS 侧未回归：`make -q runtime-objs`、`tools/test_apple_compile.sh`（71 sources）、`make app`/`codesign`、启动器截图均通过。
  - **未验证 / 风险**：
    - 仅编译检查，未链接/签名/真机运行；iOS 5.25 GB 布局与 paths/bookmark 路由在 M2a-2，AOT `BOTWGame.framework` 与打包在 M2a-3。
    - `ios_picker.m`/`ios_prompt.m` 依赖 SDL 3 的 UIKit window properties；Homebrew SDL 头与 iPhoneOS SDK 编译通过，但真机 SDL 静态库需 M2a-3 构建。
    - `ios_glue.m` 的 scene delegate hook 依赖 SDL 3.4.18 的方法名；升级 SDL 时需同步。
  - **下一步入口**：`M2a-2`，iOS 5.25 GB 紧凑窗口 + `paths.c` 书签/多版本路由 + `SDL_main.h` 入口 + AOT 框架构建准备。
- **`2026-12-05` | M2a-2：iOS 5.25 GB 紧凑 Guest 窗口 + paths + SDL_main**
  - **完成内容**：
    - `runtime/rt.h`：布局改为与 LASRecomp 相同的“偏移常量 + GUEST_SIZE”结构；iOS (`PLAT_IOS`) 为 5.25 GB：`GUEST_SIZE 0x1500_0000`、HLE `+0x800_0000`、TLS `+0x900_0000`、HLE_HEAP `+0xA00_0000`（224 MB）、HEAP `+0x1800_0000`（3.25 GB）、STACK `+0xE800_0000`（1 GB）、ALIAS `+0x1300_0000`（512 MB）；桌面/Android 保持原 12.5 GB 间距。新增 region 重叠/越界 `_Static_assert`。iOS 的 host-owned arena 放在 stacks 与 alias 之间的 128 MB 空洞。
    - `runtime/kernel.h`：`STACK_BASE` 改用 `GUEST_STACK_BASE`。
    - `runtime/platform/ios.c`：定义 `g_guest_lo = GUEST_CANON`。
    - `runtime/main.c`：`PLAT_IOS && LARECOMP_DYN_BASE` 时构造器调用 `plat_place_guest(GUEST_SIZE)` 并写入 `g_guest_lo`，失败直接报错（iOS 不 re-exec）；启用 `<SDL3/SDL_main.h>`（Android 与 iOS）。
    - `runtime/paths.c`：iOS 默认数据目录为 `plat_ios_documents()`；若存在 `data_root.bookmark`，按 Security-Scoped Bookmark 解析（stale 时重写），再走现有 `v160/v182/v190` 多版本目录路由；`rt_resource` 在 iOS 从 `.app` 根读取资源。
    - `tools/test_ios_layout.c`：iOS 布局 compile-time asserts（窗口大小、各偏移、heap/stack/alias 边界、arena 大小）；`tools/test_ios_compile.sh` 扩到 8 源（ios.c/paths.c/main.c/layout + 4 UIKit .m）。
  - **改动文件**：`runtime/{rt.h,kernel.h,main.c,paths.c,platform.h}`、`runtime/platform/ios.c`、`tools/test_ios_compile.sh`、`tools/test_ios_layout.c`、`docs/APPLE-PORT-PLAN.md`。
  - **验证命令与结果**：
    - `tools/test_ios_compile.sh` → `IOS COMPILE CHECK OK: 8 sources (arm64-apple-ios16.4)`（iPhoneOS 26.5 SDK，含 5.25 GB layout static asserts）。
    - macOS 零回归：`make -j10 runtime-objs` 退出 0；`make -j10 app` 成功；启动器截图 `2560 x 1440`；`tools/test_apple_compile.sh` 71 sources；`codesign --verify --strict` 通过。
    - `git diff --check` 干净。
  - **未验证 / 风险**：
    - 仅 iOS 编译检查；`plat_place_guest` 在真实 iOS 进程的空洞选择未真机验证（M2b）。
    - iOS 上 game code 必须用 `gen.py --dyn-base` 生成，`BOTWGame.framework` AOT 构建/签名在 M2a-3。
    - `data_root.bookmark` 由未来文件选择器写入；当前默认 Documents。
  - **下一步入口**：`M2a-3` 依赖构建与 bundle 脚本；M1c-1 仍等待用户 exefs。
- **`2026-12-05` | M2a-3：iOS 依赖、AOT 框架与打包**
  - **完成内容**：
    - `apple/deps/build_deps_ios.sh`：固定 SDL3 3.4.18（静态）+ FFmpeg 9.0.2（动态 LGPL：VP8/VP9/Vorbis/Opus/H.264/AAC、matroska/mov、swscale），`-target arm64-apple-ios16.4`、`--install-name-dir='@rpath'`，安装到 `build/deps-ios`；SDL 打 `apple/deps/patches/SDL3-3.4.18-ios27-orientation.patch`；`CHECK=1` 只校验源码。
    - `apple/ios/build_ios.sh <exefs>`：`gen.py --simd asm --dyn-base` 生成到 `generated-ios-dyn`，heavy.txt `-O0`，iPhoneOS clang 编译，链接 `BOTWGame.framework/BOTWGame`（`-dynamiclib -undefined dynamic_lookup`），写 `Info.plist`/`.id`；`SKIP_GEN=1` 供无游戏文件时测试编译/链接路径。
    - `apple/ios/bundle_ios.sh`：`BOTW Recomp.app` 组装、`Frameworks/BOTWGame.framework`、动态 `libav{codec,format,util,swscale}.framework`（`install_name_tool` 改 id/依赖为 `@rpath/libav*.framework/*`）、Info.plist（UIFileSharing/OpeningDocumentsInPlace、横屏、Metal、Game Mode、本地网络）、ad-hoc/SKELETON（带 `increased-memory-limit`+`multicast`）/TEAM_ID+PROFILE 签名、`.ipa` 与 `devicectl` 安装。
    - 新增 `tools/test_ios_packaging.sh` 与 `make deps-ios`/`ios-gamelib`/`ipa`/`test-ios-packaging`。
  - **改动文件**：`apple/deps/build_deps_ios.sh`、`apple/deps/patches/SDL3-3.4.18-ios27-orientation.patch`、`apple/ios/{build_ios.sh,bundle_ios.sh}`、`apple/README.md`、`Makefile`、`tools/test_ios_packaging.sh`、`docs/APPLE-PORT-PLAN.md`。
  - **验证命令与结果**：
    - `IOS_MIN=16.4 apple/deps/build_deps_ios.sh` → `deps_ios_exit=0`；`libSDL3.a` + `libavcodec/format/util/swscale.dylib`，`otool` 显示 `minos 16.4`、install name `@rpath/libav*.dylib`。
    - `tools/test_ios_packaging.sh` → 合成游戏库经 `build_ios.sh` 生成 `BOTWGame.framework`（Mach-O arm64 dynamic library）；probe app 链接动态 FFmpeg；bundle 输出 `6.2M, 5 frameworks, signed`；`otool -L` 显示 `@rpath/libavformat.framework/libavformat` 等重映射；`codesign --verify` 通过。
    - `SKELETON=1` 打包 → `build/ios-test-sk/dist/BOTW Recomp-0.6.4-iOS.ipa (2.5M)`；`codesign -d --entitlements` 含 `increased-memory-limit` 与 `networking.multicast`。
    - `tools/test_ios_compile.sh` → `IOS COMPILE CHECK OK: 8 sources (arm64-apple-ios16.4)`。
    - macOS 零回归：`tools/test_apple_compile.sh` 71 sources；`make app`/`codesign`；`git diff --check` 干净。
  - **未验证 / 风险**：
    - 无游戏 `exefs`，`build_ios.sh` 的真实 gen.py 路径未运行（用合成 `main/sdk` 表验证编译/链接）；真实 `BOTWGame.framework` 需玩家文件。
    - 未真机安装/启动；`-undefined dynamic_lookup` 在 iOS 上有 deprecation warning，实际符号由主程序导出（M2b 构建 app 时验证）。
    - 动态 FFmpeg framework 的签名顺序/`@rpath` 在 M2b 的真机 .ipa 中需复验；当前 probe 只验证 Mach-O 依赖与 codesign。
    - M1c 主世界/音频/存档/Co-op 与 M0-6 Android 回归仍分别阻塞于游戏 exefs 与 Android SDK/NDK。
  - **下一步入口**：M2b-1（BC 双轨/6 GB 内存策略），随后 M2b-2 触控与真机。
- **`2026-12-05` | M2b-1：BC 双轨、BcShadow 与低内存回收**
  - **完成内容**：
    - `runtime/nvn/metal/bc_fallback.h`（新增，header-only）：BC 格式策略与上传期解码。BC1/BC3→ASTC 4×4（sRGB 变体保留 sRGB），BC5_UNORM→ASTC 4×4 LA（逻辑 R 在 L、G 在 A，配 `(R,A,Zero,One)`），BC2/BC7→RGBA8，BC4→R8/R8Snorm，BC5_SNORM→RG8Snorm，BC6H→RGBA16F；ASTC 转码复用 BOTW 既有 `runtime/nvn/bc1_astc.c`，其余复用 `runtime/nvn/bcdec.h`（`BCDEC_BC4BC5_PRECISE`）。
    - `runtime/nvn/metal/metal.m`：`g_bc_native` 由 `MTLDevice.supportsBCTextureCompression` 决定（`LARECOMP_NO_BC=1`/`LARECOMP_BC_NATIVE=1` 可强制，供 Mac 测试）；`mtl_storage_format()` 选择实际分配格式；`renderer_pixel_format()` 让 BC 视图保持解码后的格式；ASTC 纹理只申请 `ShaderRead`（不可作 RT）；上传路径按 level/slice 转码并按 block 行/texel 行分别计算 `sourceBytesPerRow`/`sourceBytesPerImage`；BC5U 的 LA descriptor swizzle。
    - `runtime/nvn/metal/renderer.m`：BC5U 视图 swizzle 组合；`BcShadow`（最多 8 个槽）——BC 纹理经“块大小 texel”视图绘制时（Vulkan `bc_shadow_format` 同条件），附着到 block-grid 的 shadow（按 mip 补齐尺寸），pass 结束后回读块、`bcf_decode` 解码并 blit 回游戏采样的纹理；纹理销毁/重启时释放槽；`renderer_purge_caches()` 在 `SDL_EVENT_LOW_MEMORY` 时释放 render-target snapshot 副本。
    - `metal.m` 低内存事件 watch + 客堆 `maxBufferLength` 启动检查（不足时明确警告；当前仍为单 no-copy 堆缓冲）。
    - 新增 `tools/test_bc_fallback.{c,sh}`、`tools/test_metal_bc_upload.{m,sh}`、Makefile `test-bc`；`tools/test_ios_compile.sh` 增加 `bc1_astc.c` 与 fallback 单测的 iPhoneOS 编译检查（10 源）。
  - **改动文件**：`runtime/nvn/metal/{bc_fallback.h,metal.m,renderer.m}`、`tools/test_bc_fallback.{c,sh}`、`tools/test_metal_bc_upload.{m,sh}`、`tools/test_ios_compile.sh`、`Makefile`、`docs/APPLE-PORT-PLAN.md`。
  - **验证命令与结果**：
    - `make test-bc` → `bc_fallback: OK (BC1/BC3/BC5U -> ASTC 4x4, BC2/4/5/6/7 decode, targets)`；Metal：`BC1 -> ASTC: 255 0 0 255`、`BC5 -> ASTC LA (descriptor swizzle): 200 100 0 255`、`BC5 -> ASTC LA (view swizzle): 200 100 0 255`、`metal bc upload: OK (Apple M4, BC native)`。
    - `tools/test_ios_compile.sh` → `IOS COMPILE CHECK OK: 10 sources (arm64-apple-ios16.4)`。
    - `make -j10 app` 退出 0；`codesign --verify --strict` 通过；launcher `LARECOMP_HIDDEN=1 LARECOMP_LAUNCHER_SHOT=120` 输出 `2560 x 1440` PNG；native 日志 `Apple M4: BC textures native`，`LARECOMP_NO_BC=1` 日志 `Apple M4: BC textures decoded at upload (no hardware BC)`，两者均退出 0。
    - `tools/test_apple_compile.sh` → 71 sources；`tools/test_rqueue.sh` → 202 executes；`git diff --check` 干净。
  - **未验证 / 风险**：
    - 无游戏 `exefs`：未实际加载 BOTW 的 BC 纹理/BcShadow（32×32×32 BC4 噪声体）跑主世界；`BcShadow` 的 RG32Uint 类块视图在 A15/A16 上的 RT 可渲染性未真机验证。
    - 6 GB 机型 `maxBufferLength` 未测量；若小于 3.25 GB，当前单 no-copy 堆缓冲会明确 FATAL，分块需要改 shader 的绝对地址寻址（或缩小 `GetInfo(5/6)` 报告堆），留待真机数据。
    - `LARECOMP_NO_BC=1` 在 Mac 上只验证到启动器（启动器走独立 ImGui Metal 路径，不创建游戏 BC 纹理）；纹理路径由两套 Metal/CPU 单测覆盖。
    - 动态 sRGB/BC7/BC6H 真实资产未采样对比。
  - **下一步入口**：M2b-2（iOS 触控/音频/后台与 `PLATFORM=ios` 主程序）；M1c-1 等待游戏 `exefs`。
- **`2026-12-05` | M1c 解锁：从用户 XCI 提取游戏文件（构建中）**
  - **背景**：`/Volumes/MacOS_External_SSD/Downloads/BOTW/publish/ROOM/The Legend of Zelda ... (1G+1U+2D).xci`（16.8 GB）是用户的游戏卡镜像；此前只看了目录顶层，误判为无 exefs。`prod.keys` 与镜像齐全。
  - **提取方法**（只在本机、未提交任何游戏文件到仓库）：
    - 本地构建 `jakcron/nstool`（依赖 mbedtls/lz4 子模块，写入 `$TMPDIR`），用 `publish/prod.keys` 读取 XCI。
    - Secure HFS0 12 个 NCA；解密头确认：`94a6...nca` = Program/update（ExeFS：`main` 18 MB、`sdk` 5.9 MB、`subsdk0` 3.2 MB、`main.npdm`、`rtld`），`8617...nca` = Program/base（14.5 GB，含 RomFS），其余为 Meta/Manual/PublicData。
    - `extracted/exefs`（update ExeFS）已落地；`nstool --part1` 提取 base RomFS，`--basenca extracted/base.nca --part1` 提取 update 补丁后的完整 RomFS 到 `extracted/romfs160`（进行中）。
  - **顺带修复的 M1c 构建缺陷**：
    - `Makefile` 缺少 `GAMELIB := $(B)/botwgame.dylib`（`make gamelib` 因此 “Nothing to be done”），已补；`gen:` 的 `-d extracted/exefs/sdk` 改为 `-f`（sdk 是文件）。
    - `apple/macos/build_gamelib.sh`/`apple/ios/build_ios.sh` 的 `-d "$EXEFS/main"`/`sdk` 改为 `-f`，EXEFS 相对路径转为绝对路径，`"../$PY"` 改为 `"$PY"`（venv 绝对路径）。
    - 本机建立 `tools/venv`（`unicorn 2.1.4`、`capstone 5.0.7`、`lz4`）；生成 452 个 main chunk + 165 个 sdk chunk（约 29 s + 7 s）。
  - **版本确认**：update ExeFS 的 `main` build id `cd57b23fa4bbad65` = **v1.9.0**（`runtime/loader.c` 表项，SDK 21.4.1 / NVN 55.15）；`extracted/romfs160/System/Version.txt` 也是 `1.9.0`。因此按第 5 节的 v190 布局：`<data root>/game_version.txt=190`，游戏文件在 `<data root>/v190/extracted/`，`g_main` 仍是数据根。
  - **构建结果**：`build/macos/botwgame.dylib` 110 MB（Mach-O arm64），`.id=18daed2df891302f`；修复了 `GAMELIB_FULL_ID` 多出的 `-unknown` 后缀（app 用 `GAMELIB_ID` 严格比较，曾会拒绝加载）。
  - **当前验证**：`gen.py` 解析 update ExeFS 成功；dylib 已链接；RomFS 补丁提取（`--basenca extracted/base.nca`）已到 14 GB 且 `System/Version.txt=1.9.0`。
  - **下一步入口**：组装 `v190/extracted/{exefs,romfs,romfs.link,botwgame.dylib,botwgame.dylib.id}`，`LARECOMP_LAUNCHER_AUTOPLAY=1 LARECOMP_WINDOW_SHOT=<frame>` 启动 macOS 主世界并抓图；随后按 M1c-1 做音频/存档/Co-op 验收。
- **`2026-12-05` | M1c 首次启动：v1.9.0 开场渲染成功（2 个 Metal 崩溃已修）**
  - **组装**：`v190/extracted/{exefs,romfs,romfs.link,botwgame.dylib,botwgame.dylib.id}`，`game_version.txt=190`；`romfs.link` 指向已解密的 update+base 补丁 RomFS，避免再生成 15 GB `romfs.bin`。
  - **启动证据**：launcher 显示 `Game files ready. Nintendo Switch · v1.9.0`；`LARECOMP_LAUNCHER_AUTOPLAY=1 LARECOMP_WINDOW_SHOT=1800` 运行 88 s、1787 帧、约 25k draws/frame、225 dispatches，保存 `build/m1c-window-1800.png`（2560×1440，开场 “Open your eyes.” 画面）；无 signal。
  - **修复的两个 Metal 崩溃**：
    1. `runtime/nvn/cmdbuf.c` `nvnCommandBufferClearColor`：浮点清屏的 `x6` 不是实参，`ClearColori/ui` 才写 `x[5]`；渲染线程把 `x[5]` 当 kind 读，越界访问 `fs[kind]`（`clear+0x2cc`）。现在浮点清屏显式写 `x[5]=0`。
    2. `runtime/nvn/metal/renderer.m` `view_texture`：cube/六面纹理的 view 在 `ly0=1` 时仍取 `nly=6`，Metal 断言 `slice range 7 <= 6`。现在按 base 的总切片数（cube 6、cube array arrayLength×6）钳制 `ly0/nly`，cube 视图强制 `ly0=0`。
  - **6000 帧里程碑**：`LARECOMP_WINDOW_SHOT=6000`（约 565 s、5985 帧、约 8.7 fps）保存 `build/m1c-window-6000.png`：画面出现 **3 颗心 HUD** 与 **“Move L / Controls + / Camera R”** 提示，已进入初始神庙的可操作开场（不再只是片头文字）。`boot5_exit=0`。
  - **未完成 / 风险**：尚未走出初始神庙进入主世界；可操作开场约 8.7 fps，`fbcopy` 在部分帧达数千次（feedback 快照过频，需按 Vulkan 的共享/失效策略优化）；texdump 偶见一个 `allocatedSize` 异常的巨大值（统计/生命周期问题，待查）；音频/存档/Co-op 未验收。
  - **下一步入口**：等 `LARECOMP_WINDOW_SHOT=6000` 抓标题画面；用 `LARECOMP_INPUT="<frame>:A:2,..."` 自动按 A 进入新游戏/主世界，随后验收音频/存档/Co-op；再优化 feedback 快照与 draw 数。
- **`2026-12-05` | macOS 运行文档与启动脚本**
  - 新增 `docs/MACOS-RUN.md`：本机已就绪的素材路径/版本（v1.9.0、`v190/extracted`）、直接运行命令、`--play/--shot/--input/--check` 选项、换机时从自己的 dump/XCI 准备 exefs+romfs、生成 `botwgame.dylib`、`game_version.txt` 与 `romfs.link` 的步骤、`.app` 与开发版数据根的区别、常见错误。
  - 新增 `tools/run_macos_game.sh`（默认启动器；`--play` 直进游戏；`--shot` 抓帧退出；`--input` 脚本输入；`--check` 自检），`make run` / `make run-play`；`apple/README.md` 链接到该文档。
  - 本机自检：`tools/run_macos_game.sh --check` → `BOTW Recomp macOS: v190 ... Game files ready.`
- **`2026-12-05` | M1c：脚本输入、存档与读档界面验证**
  - `LARECOMP_INPUT="6100:STICK_UP:1200,7400:STICK_RIGHT:1200,8600:A:2,8800:A:2"` 运行到第 8950 帧（约 301 s，30 fps）后截图 `build/m1c-moved.png`：显示 **“Load save data?”**、存档条目 **“12/05/2026 15:41 / Shrine of Resurrection / Autosave”**，以及 **Start / Cancel** 按钮；日志出现 `[input] id 0 buttons 0x1`，证明脚本按键进入了游戏。
  - 存档已落盘：`v190/save/save_0/0/{game_data.sav 1.0 MB, caption.sav, caption.jpg}`、`option.sav`、`tracker/trackblock00.sav`，总计约 1.1 MB；已备份到 `build/save-m1c-backup`。caption 截图当前是全黑（保存时正好在黑屏/淡出帧），不影响存档条目和读档。
  - 正在运行：`LARECOMP_INPUT="9000:A:2,9300:A:2,11000:STICK_UP:1500,12500:STICK_LEFT:1500,14000:A:2,14200:A:2"` + 第 15000 帧截图，验证 Start 读档、离开初始神庙与移动；结果写入下一轮日志。
- **`2026-12-05` | M1c：读档进入初始神庙 + feedback 快照优化**
  - **读档验证**：`LARECOMP_INPUT="9000:A:2,9300:A:2,11000:STICK_UP:1500,12500:STICK_LEFT:1500,14000:A:2,14200:A:2"` 第 15000 帧截图 `build/m1c-loaded.png`：心之容器 HUD 与 Move/Controls/Camera 提示出现在初始神庙，说明 Start 读档成功；日志 `[metalfx] scene 2048x1152 -> 2560x1440 (ok)`、`scene composite ... (nvn 0x3d)` 证明 RS_SCENE→RS_OUT 合成生效。旧二进制读档后约 **8.9 fps**，`fbcopy 7740/2s`、约 65k draws/2s、6.9k passes/2s，作为优化基线。
  - **feedback 优化**：`renderer.m` 新增 `g_pass_written`（bit 8 深度、0-7 颜色）和 `attachment_written_now()`。若某 draw 采样的附件**本 draw 不写**且**本 pass 尚未写过**，直接原地采样（Metal 验证层实测允许只读深度/颜色附件与纹理采样同绑），不再做全尺寸快照拷贝与 pass 重启；已写过的附件仍按原逻辑拷贝。这覆盖软粒子读深度、MRT 中只读的附件。
  - **测试**：新增 Metal 验证层实验：只读深度附件 + 纹理采样、只读颜色附件 + 纹理采样，`MTL_DEBUG_LAYER=1` 均 `no command buffer error`（临时测试，未入库）。
  - **进行中**：同一读档脚本的优化后基准（`build/m1c-loaded-opt.log`），完成后对比 `fbcopy` 与 fps 并写回。
- **`2026-12-05` | M1c：音频输出验证 + feedback 优化结论**
  - **音频**：`LARECOMP_AUDIO_WAV=$PWD/build/m1c-audio.wav` 运行到第 2962 帧（约 3 分钟、初始神庙），得到 67 MB Float32 / 48 kHz / stereo WAV；Python 分析最后 5 s：RMS **0.0062**、峰值 **0.028**、非零样本 **99.9%**（之前开场静音段为 0）。`[audren] renderer 48000 Hz, 240 samples/frame, 96 voices, 2 mixes`、`mix 0/1 vol 1.000` 正常；`IAudioRenderer cmd 12 (ok)`。音频输出链路已验证。
  - **快速进入游戏**：A 连打脚本 `800:A:2 ... 6400:A:2` 把开场从约 9000 帧压缩到 **2962 帧**（约 3 分钟）就进入初始神庙重场景，后续测试用这个前缀。
  - **feedback 优化结论**：新增 `g_pass_written`/只读附件原地采样后，同一读档脚本第 15000 帧：**9.4 fps / fbcopy 8094**，旧二进制 **8.9 fps / fbcopy 7740**（场景 draw 数略有差异）。说明大多数 feedback 拷贝是“本 draw 写 + 采样”的真反馈环，不是只读附件；收益在噪声内。优化保留（正确且覆盖只读 MRT），但下一步需用 `LARECOMP_LOG_FEEDBACK=1` 统计拷贝尺寸/失效原因，再决定是否做按视图子资源拷贝或降内部渲染分辨率。
  - **进行中**：A 连打 + 第 7000 帧截图（`build/m1c-spam.png`），观察初始神庙内的进度；之后脚本化左摇杆走出神庙。
- **`2026-12-05` | M1c：有界测试与反馈拷贝尺寸**
  - **测试工具**：`tools/run_macos_game.sh` 新增 `--timeout N`（N 秒后 kill，防止卡死）；`LARECOMP_INPUT` 的 `frame:shot:<name>` 解析修复（原先只接受大写按钮名，`shot` 被忽略），截图写到游戏工作目录 `v190/build/<name>.png`。20 秒有界测试验证：`LARECOMP_INPUT="100:shot:testshot"` → `v190/build/testshot.png` 66 KB，随后 `--timeout` 正常结束。
  - **反馈拷贝尺寸**：renderer stats 新增 `(X MP avg)`；`LARECOMP_SCALE=0.7` 运行到第 10621 帧（418 s、**23.9 fps**）显示 `fbcopy 23184 (0.44 MP avg)`。即大量拷贝是 ~0.44 MP 的小目标（约 660×660 / 1280×360），不是 2560×1440；总带宽仍高，但 pass 次数与 draw 数（226k/2s）才是主要成本。`fbcopy` 是“本 draw 写 + 采样”的真反馈环，只读优化收益在噪声内。
  - **移动测试（有界）**：`LARECOMP_HOST_INPUT="3000:lstick:0/32767:2000,5500:lstick:0/32767:3000,5000:shot:walk5,7000:shot:walk7,9000:shot:walk9"` + `--timeout 420`；`v190/build/walk{5,7,9}.png` 显示镜头随摇杆缓慢变化，但 “Move L” 提示仍在（初始神庙的唤醒/镜头段未结束），尚未走出神庙进入主世界。
  - **下一步入口**：用更长的右摇杆/镜头+左摇杆组合或直接 A 推进唤醒对话，分段截图（每 1000 帧）而不是等待退出；确认离开神庙后验收主世界/存档/Co-op。`--timeout` 已可用于所有测试。
- **`2026-12-05` | M1c：3D 纹理 MSL 修复 + cube array 视图 + 暂停菜单验证**
  - **Shader 修复（关键）**：`runtime/nvn/maxwell/translate.c` 的 MSL `TEX` 偏移一律生成 `int2(...)`；3D 纹理 `texture3d.sample` 需要 `int3`，导致大量 `[shader] FS compile failed: no matching member function for call to 'sample'`（初始神庙加载时 30+ 次）。现在按 target 生成：3D→`int3(x,y,0)`、1D→`int`、cube→无 offset、其余 `int2`。修复后同场景 `compile failed` 计数 **0**（`build/m1c-shaderfix.log`）。
  - **Cube array 视图**：`sampled_texture` 对 `TEXTYPE_CUBE_ARRAY`（Metal CubeArray=6）与 base Cube（=5）不兼容，30 次 `[tex] type mismatch: want 6 have 5` 后返回 dummy 1×1 cube。现在允许 Cube↔CubeArray 的 6 面视图互转；修复后 mismatch **0**，初始神庙几何/Link 模型可见（`v190/build/cu3.png`）。
  - **暂停菜单验证**：脚本 `4000:PLUS:2` 成功打开 **System** 菜单（`v190/build/menu4.png`）：Inventory / System / Save / Load / Options / Ability Controls / DLC / Return to Title、心之容器、卢比、Basic Controls、X Jump / A Action / B Put Away / Move L / Camera R 全部正常渲染。证明游戏已完全进入可交互状态，输入/UI/渲染管线都工作，不是加载卡死。
  - **移动/交互进展**：`STICK_DOWN`（ly=-32767，日志确认 `0x80000`）让 Link 从躺卧到站起并走到初始神庙的台座前（`v190/build/down4.png`、`ped7.png`）；`Move L` 提示仍在。A（2 帧和 30 帧按住）、`UP`/`STICK_UP` 均未触发拿走 Sheikah Slate 的对话或移动存档对话框焦点（Save 对话框默认停在 **Cancel**，`v190/build/save5.png`）。自动存档继续工作（存档条目时间更新到 17:40/17:45/17:49）。
  - **画面块状伪影**：初始神庙的 3D 世界有 64×64 状色块；`LARECOMP_NO_BC=1`（关闭硬件 BC、上传期解码）仍存在（`v190/build/nobc4.png`），排除 BC 上传/解码；UI/菜单完全正常。怀疑是 RS_SCENE 合成/feedback 部分写入、某个 compute/后处理未完成或唤醒视觉效果，需下一步定位。
  - **有界测试**：所有运行使用 `--timeout 120..420`，未再无限等待；`--timeout` 到点主动结束，截图/日志保留。
  - **验证命令**：`make -j10 app` 退出 0；`tools/test_msl_paths.sh` 8 个 MSL 文件通过；`tools/test_bc_fallback.sh`、`tools/test_rqueue.sh` 通过；`git diff --check` 干净。
  - **下一步入口**：优先定位块状伪影（对比 `LARECOMP_NO_FEEDBACK=1`、`LARECOMP_NO_SCENE_UPSCALE=1`、关闭 compute/后处理的组合，抓同一帧）；然后解决台座交互（尝试手动真实手柄/键盘一次，确认脚本时序是否只是相位问题），离开神庙后验收主世界/存档/Co-op。
- **`2026-12-05` | M1c：块状伪影定位（阴影）+ 线性 0x40 + 台座卡点**
  - **有界对比**（同一 A 连打 + STICK_DOWN 输入，第 4000 帧截图，均 `--timeout 200`）：
    - 基线 `v190/build/base4.png`：块状伪影。
    - `LARECOMP_NO_FEEDBACK=1` → `nofb4.png`：仍在。
    - `LARECOMP_SCENE_UPSCALE=0` → `nosc4.png`：仍在。
    - `LARECOMP_NO_BC=1`（此前）→ `nobc4.png`：仍在。
    - `LARECOMP_TEX_FULLHASH=1` → `full4.png`：仍在。
    - **`LARECOMP_NO_SHADOW=1` → `noshadow4.png`：块状阴影基本消失**，场景显著干净。结论：伪影主要来自**阴影贴图**的渲染/采样（深度/立方体阴影），不是 feedback、MetalFX、BC 解码或动态上传。
  - **顺带修复**：`runtime/nvn/metal/metal.m` 的 `flags & 0x40` 线性纹理行距改为按宽度紧凑（与 Vulkan `LIN_STRIDE` 一致，之前用 RT 对齐 pitch 会逐行错位）；`make app` 通过。该修复未必影响本次阴影伪影，但修正了 CPU 填充高度图等线性纹理。
  - **台座卡点**：`LARECOMP_NO_SHADOW=1` 下再次运行到第 10247 帧（359 s，28 fps），`STICK_DOWN` + A（2/30 帧）仍未触发 Sheikah Slate 拾取/对话；`v190/build/exit6/7/8.png` 始终停在台座前的固定镜头。PLUS 仍可打开 System 菜单，说明不是加载死锁，更像**唤醒/拾取过场动画**未结束或交互距离/方向不对。
  - **验证命令**：`make -j10 app` 退出 0；`tools/test_msl_paths.sh`（8 个 Metal 文件）、`tools/test_bc_fallback.sh`、`tools/test_apple_compile.sh`（71 源）通过；`git diff --check` 干净。
  - **下一步入口**：
    1. 阴影：检查阴影贴图的深度格式/视图（cube 阴影每面是否都渲染，`begin_pass` 的 slice/depthPlane、compare func/bias）；用 `LARECOMP_NO_SHADOW=1` 作为主世界验收的临时绕过。
    2. 台座：记录/定位过场状态（`game_level_name`、过场帧计数、交互半径），或手动真实手柄一次确认；若是过场动画资源缺失，查 `[fs]` 读取与动画 shader。
    3. 离开神庙后验收主世界/存档/Co-op。
- **`2026-12-05` | M1c：台座按钮扫描（无进展）**
  - `LARECOMP_NO_SHADOW=1` 下在第 5500 帧依次按 X、X、A、B、PLUS、B、Y、L、R（`btn5/btn6.png`），画面仍停在初始神庙台座的固定镜头；PLUS 仍能打开 System 菜单（B 关闭），说明输入与菜单正常，但过场/交互状态未推进。
  - 结论：台座处不是简单的“A 没按到”；需要定位过场状态或交互触发条件（或真实手柄手动确认），阴影伪影则优先用 `LARECOMP_NO_SHADOW=1` 绕过以便主世界验收。
- **`2026-12-05` | M1c：过场事件追踪 + 玩家位置诊断**
  - 在 `metal.m` 的 `LARECOMP_LOG_EVENT=1` 中输出 1.9.0 的 `framepace_in_event()` / `framepace_event_name()`（hle/framepace.c 的 1.9.0 地址）和 `PlayerInfo` 位置（coop.c 的 `A_PLAYER_INFO=0x7001e13ed0`、`+0x88`）。
  - 结果：开场事件 **`Demo025_0`** 出现在约第 2041 帧，2161 帧后 `in_event=0`，之后无事件，说明神庙内是**自由操作状态**，不是过场锁定；`Move L` 是持续的教学提示。
  - `PlayerInfo` 在神庙内读出 `0/0/0`（指针可能为空或该结构在神庙内未建立），因此暂时无法用坐标做导航；下一步需要找神庙内的 player actor 地址或改用相机/actor 矩阵。
  - 已用 `STICK_DOWN`、`STICK_UP`、`STICK_LEFT/RIGHT`、`STICK_315/225` 分别 0.8–2.5k 帧测试；镜头/几何随输入变化（`diag8.png`、`fwd7.png`），但没有走到出口，且 `fwd7.png` 显示相机贴近墙面/几何。台座的 A 交互仍未触发。
  - **下一步入口**：① 用 `Demo025_0` 结束后的自由状态，先不按 A，只用 `STICK_UP`/`RSTICK` 找门；② 定位神庙内 player actor 坐标（`PlayerInfo` 为空时从 actor 管理器取）；③ 若仍无进展，请用户用真实手柄/键盘手动从唤醒点走到台座并按 A 一次，确认是脚本时序还是逻辑/资源问题。
- **`2026-12-05` | M1c：Demo025_0 后仍无玩家坐标/出口**
  - `LARECOMP_LOG_EVENT=1`：`Demo025_0` 在约第 2041 帧出现，2161 帧后结束；之后无事件，但 `PlayerInfo` 指针 `0x72e74d8e38` 有效，`+0x88` 位置始终 `0/0/0`（神庙内 player actor 尚未建立或该地址布局不同），无法用坐标导航。
  - 有界测试（均 `--timeout`）：全量/半量左摇杆、`STICK_UP/DOWN/LEFT/RIGHT/315/225`、X/B/PLUS/Y/L/R 扫描，镜头和场景会变化（`diag8.png`、`gentle5.png`、`fwd7.png`），但始终没有触发 Sheikah Slate 拾取，也没有走到出口；相机多次贴近墙面/几何。
  - **结论**：更像神庙内的**玩家 actor/过场状态未正确建立**（位置 0），或脚本无法复现真实手柄的交互；需要一次**真实手柄/键盘手动操作**确认，或继续从 actor 管理器/相机矩阵定位玩家。
  - **下一步入口**：请用户用真实手柄（或键盘 WASD）在唤醒点尝试走两步、走到台座按 A，并告知 Link 是否移动、是否出现 A 提示；同时代码侧继续查找神庙内 player actor 地址/过场状态。主世界与 Co-op 仍未验收。
- **`2026-12-05` | M1c：标题/读档流程 + 线程看门狗（神庙仍无 player actor）**
  - **正确的标题流程**（无输入时截图 `build/m1c-idle.png`）：游戏在约第 4921 帧到达真正标题画面（Continue / New Game / Options / amiibo / DLC，Ver. 1.9.0）；`Continue` 后出现 `Select save data to load`（`v190/build/load4.png`，Shrine of Resurrection / Autosave），再 A 才读档。此前把标题背景/存档选择误当成神庙 gameplay，导致摇杆都发在加载前。
  - **按正确时序**：`5200:A`（Continue）→ `7000:A`（选存档）→ `7300:A`（Start），随后到第 12000+ 帧仍是带心之容器 HUD、`Move L/Controls/Camera` 提示的神庙画面（`post3.png`、`phase13.png`、`pick13.png`），`PlayerInfo` 位置仍 `0/0/0`、`+0x60` player actor 仍 0。存档加载界面本身已确认可用。
  - **线程看门狗**：`LARECOMP_WATCHDOG=15` 的 dump：主线程在 `nn::os::TimeoutHelperImplByHorizon::Sleep`，其余线程在 `InternalConditionVariableImplByHorizon::Wait` / `InterProcessEventImplByHorizon::TimedWait`（`sym.py` 符号化），没有明显卡死的 guest 函数；主循环/渲染仍在跑。说明更像**读档/过场事件同步或 player actor 创建条件**问题，而非脚本按键时序。
  - **下一步入口**：① 用干净存档（先移走 `v190/save`）从标题选 **New Game**，走同样看门狗/PlayerInfo 观察 actor 是否创建；② 在 demo/读档结束路径加 guest 调用跟踪（`LARECOMP_WATCHDOG` + `hle_slot_name`/`sym.py`），定位未 signal 的 event；③ 阴影可用 `LARECOMP_NO_SHADOW=1` 继续主世界验收。
- **`2026-12-05` | M1c：干净 New Game 测试（player actor 仍为 0）**
  - 移走 `v190/save`（备份 `build/save-before-cleannew`），无存档启动：约第 241 帧进入 **`Demo169_0`**（新游戏开场），2161 帧左右结束；`LARECOMP_LOG_EVENT` 全程 `PlayerInfo +0x60 actor = 0`，位置 `0/0/0`。第 5500 帧截图 `v190/build/newtitle.png` 仍是带心之容器 HUD、`Move L/Controls/Camera` 的神庙画面。
  - 这与读档路径的 `Demo025_0` 结果一致：**不是存档状态问题**；新游戏/读档都在唤醒 demo 结束后没有创建 player actor。
  - `LARECOMP_WATCHDOG=15` 的线程 dump 只有正常的 `nn::os` 等待/Sleep（`InterProcessEventImplByHorizon::TimedWait`、`InternalConditionVariableImplByHorizon::Wait`），没有卡死的 guest 函数。
  - 新游戏自动存档已写到 `v190/save/save_0`（19:54）；原读档备份保留。
  - **结论/下一步**：唤醒 demo（`Demo169_0`/`Demo025_0`）结束到 player actor 创建的路径有问题，优先在 `create_now`/demo 结束回调加 guest 调用跟踪，或对比 1.0.0 base 版本（`extracted/base.nca` 的 ExeFS/RomFS）判断是否 v1.9.0 update 的运行时兼容问题。主世界/Co-op 仍未验收。
- **`2026-12-05` | M1c：create_now 跟踪 + PlayerInfo 写点 + 1.0.0 base 构建**
  - **`create_now` 跟踪**（临时包装 `generated/main/main_444.c` 的 `f_7001535900`，仅 `LARECOMP_TRACE_CREATE=1` 输出）：读档流程中只有 **10 次**调用，全部返回有效 actor（如 `TipsSystemActor`），没有玩家 actor；`TipsSystemActor` 之后的 actor 名字在 `+0x1c` 读不出（`(?)`），说明玩家不是走 `create_now` 创建的。
  - **PlayerInfo+0x60 写点**：`LARECOMP_WATCH_READ_ADDR=72e74d8e98:8`（PlayerInfo+0x60）只记录了 `f_7000c42ffc`、`f_7000cc7590`、`f_7000c49760` 的**读取**，没有写入。游戏从未给 `PlayerInfo+0x60` 赋 player actor；需要找真正的 player 创建函数/全局，而不是继续修输入。
  - **1.0.0 base**：从 `extracted/base.nca` 提取 `v100/extracted/exefs`，`main` build id `2094f152836683a3` = v1.0.0（loader 表项 100）。正在后台提取 `v100/extracted/romfs` 并用 `GAMELIB_GEN=generated-100 GAMELIB_OUT=build/macos-100` 生成/编译 1.0.0 游戏库；完成后设置 `game_version.txt=100`、`v100/extracted/{romfs,romfs.link,botwgame.dylib}`，用同样的有界流程检查 player actor 是否创建。若 1.0.0 正常，则是 v1.9.0 update 的运行时兼容问题。
  - **阴影**：继续用 `LARECOMP_NO_SHADOW=1` 绕过；主世界/Co-op 仍未验收。
  - **下一步入口**：1.0.0 构建完成后做有界 New Game/Continue 测试并观察 `PlayerInfo+0x60`；若仍为 0，转去在生成代码里定位 player 创建函数（搜索 PlayerInfo 全局的写入者），而不是猜输入。
- **`2026-12-05` | M1c：v1.0.0 base RomFS 完成**
  - `v100/extracted/romfs` 已完整提取（14 GB，`System/Version.txt=1.0.0`），`romfs.link` 已写入绝对路径；`v100/extracted/exefs` 的 `main` build id `2094f152836683a3`。
  - `generated-100` 已生成 467 个 main chunk；`build/macos-100` 正在编译（`GAMELIB_GEN=generated-100 GAMELIB_OUT=build/macos-100`）。完成后复制 dylib 到 `v100/extracted/`，设 `game_version.txt=100`，用 `LARECOMP_NO_SHADOW=1` + 有界 New Game 测试对照 player actor/主世界。
- **`2026-12-05` | M1c：v1.0.0 base 运行（HLE 版本不兼容，崩溃）**
  - 已构建 `build/macos-100/botwgame.dylib`（99.6 MB）并放到 `v100/extracted/`，`v100/extracted/romfs`（14 GB，1.0.0）+ `romfs.link` 就绪。
  - 以 `LARECOMP_DATA_ROOT=$PWD/v100` + `LARECOMP_NO_LAUNCHER=1` 运行：在 `[lm] cmd 0` 处崩溃，`lm_logger+144` 访问 `0x46da0a9`（IPC 缓冲区地址 `0x46da090` 被当成 host 指针）。这是 v1.0.0 的 `lm` IPC 布局与当前 HLE（面向 1.9.0）不兼容，不是游戏代码/渲染问题；继续修需要按 1.0.0 SDK 重做 lm/ipc 解码，性价比低。
  - 结论：v1.0.0 暂不作为对照路径；继续以 v1.9.0 为目标，定位 player actor 创建函数。`game_version.txt` 保持 190，`tools/run_macos_game.sh --check` 通过。
- **`2026-12-05` | M1c：v1.0.0 HLE 不兼容 + 可见窗口仍无 player actor**
  - v1.0.0：`lm` 越界日志已加保护（`am.c` 忽略 guest 窗口外的 lm buffer），随后在 `_platform_memmove` 访问 `0x23ffffcf0` 崩溃（SIGBUS，sdk/main 的 IPC/内存路径），属于 v1.0.0 与面向 1.9.0 的 HLE 全面不兼容；**v1.0.0 对照路径放弃**。
  - 可见窗口（非 hidden）按正确标题/读档时序跑到第 7921 帧，`PlayerInfo+0x60 actor` 仍为 0；排除“隐藏窗口失焦”假设。
  - `create_now` 跟踪 10 次全部是系统 actor；`PlayerInfo+0x60` 只读不写。下一步改为**扩展 watchdog**：对 svc/事件等待的线程打印 guest 调用链并符号化，找出是哪个 main 函数在等待/未调用 player 创建；不再猜输入或版本。
  - `game_version.txt` 保持 190，`tools/run_macos_game.sh --check` 通过；v1.0.0 文件保留在 `v100/` 供以后 HLE 版本适配。
- **`2026-12-05` | M1c：PlayerInfo 扫描 + watchdog 调用链**
  - 新增 `LARECOMP_LOG_PINFO`：扫描 `PlayerInfo`（`0x7001e13ed0`）`+0..0x400`，对 guest 指针跟进 actor 名字（`+0x1c`）。在标题/读档后第 7561 帧扫描 **没有任何候选 actor 指针/名字**，`pi` 对象基本为空，确认 player 创建函数没有被调用，而不是“存在但写在别的偏移”。
  - watchdog 扩展为等待线程打印 guest 帧链。典型 worker 链：`ReceiveMessageQueue`（sdk）→ `7000eb0680/7000eb0888`（main 的线程入口/消息循环）→ `7000eb0204`；主线程仍在 `TimeoutHelperImplByHorizon::Sleep`。没有看到某个 main 函数在等待“player 创建完成”事件——更像是主循环从未走到创建 player 的分支。
  - v1.0.0 对照路径已在 `_platform_memmove` SIGBUS，HLE 版本不兼容，放弃。
  - **需要用户提供的解除方式（可选）**：一个 **1.9.0 Great Plateau/神庙外存档**（`save_0` 目录或 `game_data.sav`），或手动玩过初始神庙后生成一个存档。这样可以直接验证主世界/存档/Co-op，不必等 player 创建问题修完。代码侧下一步仍是静态定位 main 的 player 创建分支/条件。
- **`2026-12-05` | M1c：存档位置检查 + PlayerInfo 静态扫描**
  - 解析 `v190/save/save_0/0/game_data.sav`（头 `0x4730`，128404 pairs）：`PlayerSavePos` = **(-1130.17, 237.38, 1914.23)**，`PlayerSavePosMapType=MainField`、`MapName=D-6`。这是**大高原**坐标，不是神庙内部；说明存档本身已经在神庙外，但读档后画面仍是神庙加载/唤醒状态、player actor 仍为 0。**用户再提供“神庙外存档”大概率也不能绕过**，问题在读档完成/player 创建路径。
  - 静态扫描生成代码：146 个函数引用 `PlayerInfo` 全局（`0x7001e13000+0xed0`），其中只有 4 个函数含 `ST64 ... +0x60`，但都是**栈/其他对象**的 +0x60（如 `c->sp+0x60`），没有对 PlayerInfo+0x60 的写入。与 watchpoint 结果一致。
  - `LARECOMP_LOG_PINFO` 扫描 PlayerInfo `+0..0x400` 无候选 actor；PlayerInfo 对象为空。
  - **下一步入口**：不再找存档/输入；沿读档完成路径（`Demo169/Demo025` 结束 → save mount/场景切换 → player create）加 guest 调用/写点跟踪，重点看 `PlayerInfo` 全局的初始化函数和 `nn::fs`/`am` 的完成事件；或对照 Android 1.9.0（同一运行时，Vulkan）的 `vi/am` HLE 差异。
- **`2026-12-05` | M1c：运行模式/呈现等待排除 + PlayerInfo 空对象**
  - `LARECOMP_HANDHELD=1`（OperationMode=handheld）：标题/读档到第 7081 帧，`PlayerInfo+0x60 actor` 仍 0。
  - `LARECOMP_PRESENT_WAIT=0`（不锁 vsync，70-83 fps）到第 10441 帧，actor 仍 0；排除帧率/呈现节流导致唤醒流程未推进。
  - `LARECOMP_LOG_PINFO` 扫描 `PlayerInfo +0..0x400` 无任何候选 actor；静态扫描 146 个引用 PlayerInfo 的函数，只有 4 个含 `+0x60` 的 `ST64`，均为栈/其他对象。
  - 结论：v1.9.0 在 macOS 上**读档/新游戏都不会执行 player 创建**；与输入、窗口焦点、运行模式、帧率、存档位置（存档已在 MainField D-6 大高原）无关。下一步需要 guest 级跟踪读档完成/PlayerInfo 初始化函数，或对照 Android 1.9.0 的同一路径（同一运行时、Vulkan）。
- **`2026-12-05` | M1c：存档实际读取 + 读档后停滞点**
  - **关键修正**：此前的 A 时序太早，游戏只读了 `caption.sav/option.sav`，没有读 `game_data.sav`。用 `5000:A, 5500:A, 6000:A` 后日志出现：
    - `[save] open save/save_0/0/game_data.sav`
    - `[save] read save/save_0/0/game_data.sav off 0 size 1027248 = 1027248`
    - 随后 `caption.sav`、`option.sav`、`tracker/trackblock00.sav`。
  - **读档后仍停滞**：从第 ~6000 帧读完存档到第 11881 帧（约 6 分钟、26 fps），`PlayerInfo+0x60 actor` 仍 0；romfs reads 停在 1024（325 MB），没有继续读大高原 `Map/MainField/D-6`；watchdog 只看到 worker 的 `ReceiveMessageQueue` 等待，主线程正常 Sleep/SVC。说明卡在**读完 game_data.sav 后的应用/场景切换**，不是文件未读。
  - **下一步入口**：在读档完成回调/`game_data.sav` 解析处加 guest 调用跟踪（save mount → apply → map load），重点看是否因校验、version/DLC 或场景切换条件而 return；对照 Android 1.9.0 同一存档读取后的 romfs 读取序列（应继续读 D-6 地图）。
- **`2026-12-05` | M1c：game_data 读取调用链**
  - 在 `fs.c` 的 `game_data.sav` 读取处打印 guest 调用链，得到：
    `nn::fs::ReadFile`（sdk）← `f_7000e8fe00`（main，异步读回调）← `f_7001158f50`/`f_7001158e70`（main 的 save/async worker）← `f_7000eb0680/7000eb0204`（worker 消息循环）。
  - 读取本身成功（1,027,248 bytes + tracker 65,536 bytes）；之后 romfs 仍停在 1024（325 MB），没有 D-6 地图读取；PlayerInfo+0x60 actor 仍 0。
  - 下一步：包装/跟踪 `f_7001158f50`、`f_7001158e70` 及读回调的完成消息，确认 save apply 是否被调用、是否因 `+0x105a` 等 guard 提前 return；对照 Android 1.9.0 的同一队列读取后是否继续 map load。
- **`2026-12-05` | M1c：PlayerInfo 误报澄清 + 拿石链路 + vertex rscale 槽位修复**
  - **PlayerInfo 一直是有效的**：`metal.m` 的 `[event]` 诊断把地址上界写死成 `0x7200000000`，而本机 PlayerInfo 在 `0x72e74d8e38`，所以 pos/actor 分支被整体跳过，误报“player actor 0”。改用 `GUEST_LO..GUEST_HI` 后，读档帧即打印 `actor 72e8ded148`、pos `(-1130.17, 237.38, 1914.23)`（与存档一致）。`coop.c` 的 `in_window` 本来就正确。
  - **新增 `LARECOMP_DUMP_ACTORS=<frame>[,<frame>]`**（`runtime/coop.c`，仅诊断）：扫描 heap 找 `TipsSystemActor`/`Link`，走 process ring，打印活 actor 和玩家 40 m 内的对象。读档后确认 `GameROMPlayer`（`GameROMPlayer` 名、状态 1）在出生点；`Obj_DRStoneStand` 在 `(-1125.0,237.3,1903.2)`，`Obj_StartPointShutter` 在第一道门 `(-1118.5,237.4,1900.1)`。
  - **拿石链路可用**：走到台座按 A 触发 `Obj_DRStone_A_01` 事件（`as 0.0 'DemoWait'` → `'Demo700_0-C05-Link-A-0'`），约第 10400 帧出现 Sheikah Slate 物品弹窗（截图 `build/m1c-stand-10400.png`），必须再按 A 关闭；此前在门外按 A 无效。弹窗关闭后事件回到 0，但固定 `STICK_UP` 在过场后是相机相对方向，会撞侧墙停在 `(-1122.5,1899.4)`，还未穿过第一道门；后续脚本需过场后先转相机或改用相对台座/门坐标的分段方向。
  - **阴影 rscale 槽位冲突（实锤并修复）**：`translate.c` 的 MSL vertex `rscale [[buffer(18)]]` 与 `renderer.m` 的顶点流 `bufferIndex = 18 + stream`（stream 0 也是 18）冲突，绘制时顶点流会覆盖 rscale。改为在每个 vertex shader 的 `cbuf_mask` 中挑一个未用槽（`ShaderInfo.vs_rscale_slot`，fragment/compute 仍为 18），`tools/test_msl_paths.c` 的断言同步为 `buffer(2)`。修复后 `make app` 与 8 个 MSL 文件编译通过；但 `LARECOMP_NO_SHADOW=1`、`LARECOMP_SCALE=0.7` 截图仍有方块网格，说明它**不是本次块状伪影的充分根因**。
  - **新线索**：`[texdump]` 出现 `guest 36x20 f0x3f tgt 1`，在 0.7 缩放下正好分配为 25×14；日志中 compute dispatch 只有 0/1/2/3×1×1，没有 25×14 的 cluster dispatch，因此优先查这个 36×20 低分辨率 render target 的写入 pass 与采样它的 shader/scale，而不是先改 compute→UBO。
  - **验证**：`make -j10 app` 退出 0；`tools/test_apple_compile.sh` → `APPLE COMPILE CHECK OK: 71 sources`；`tools/test_msl_paths.sh` → `MSL path test: OK` / `8 metal files compiled`；`tools/run_macos_game.sh --check` → `Game files ready.`；`git diff --check` 干净。
  - **下一步入口**：给 36×20 `f0x3f` RT 加 guest 地址/写入 pass/绑定 shader 日志，并用 `renderer_save_texture` 导出；先做“强制该 RT 为常量/跳过其 pass”的隔离实验，再对照 `LARECOMP_SCALE=1` 截图；阴影 slice/compare 留到块状网格消失后复验。
- **`2026-12-06` | M1c-1：走出复苏神庙、进入大高原主世界（含主世界音频）**
  - **完成**：从读档开始全自动走完“复苏床 → 希卡之石台座 → 第一道门 → 第二台座 → 外门 → 大高原”，关键日志：
    - 拿石：`[event] frame 6721 in_event 1 name 'Obj_DRStone_A_01'`，物品弹窗在 ~10400 帧出现并由 A 关闭。
    - 第二台座：`[event] frame 11881..12841 in_event 1 name 'Demo701_0'`，外门开启。
    - 出门：帧 13321 玩家 `(-1090.06, 239.92, 1862.14)`；`romfs reads` 从 1024 增至 **2048（585 MB）**，D-6 主世界地图已加载。
    - 截图 `v190/build/m1c-out10.png`：室外大高原、小地图、心、`Jump X / Sprint S` 提示（不再有神庙内 UI）。
  - **测试基础设施**（都只在环境变量开启时生效，不影响正常启动）：
    - `runtime/hle/input.c` 新增 `LARECOMP_AUTO_WALK="x,z[;x,z[;x,zaN]]"` + `LARECOMP_AUTO_WALK_FROM/ RADIUS/ SHOT`：闭环路点行走，到点可按 A 并等待 N 帧；用上一帧实际位移在线估计相机 yaw（贴墙滑动不更新），卡住时 ±60° 侧滑。
    - `runtime/coop.c` 新增 `LARECOMP_LOG_CAM` 调试相机钩子：`hle_override` 包装 1.9.0 的 `sead::LookAtCamera::doUpdateMatrix`（`0x7000eb2d5c`），从 eye/look-at 读真实相机 yaw。修正了摇杆映射 `stick = world - camera_yaw + 90°`（原公式少 90°，是此前自动寻路总偏右撞墙的根因）。
    - 注意：路点半径不能小于 0.8 m，台座/门框有碰撞体；0.6 m 会导致永远到不了点。
  - **主世界音频**：`LARECOMP_AUDIO_WAV=build/m1c-main-audio.wav` 录得 366 MB Float32 48 kHz 立体声；0–180 s 为静音/菜单，240 s 起 100% 非零，出门段（540 s 附近）RMS 0.0169，最后 120 s RMS 0.00234、峰值 0.1177，确认室外环境音/脚步/风声有真实输出。
  - **阴影**：本轮未再改；`LARECOMP_NO_SHADOW=1` 下主世界截图仍有方块网格（rscale 槽位修复后的 `build/m1c-rscale-9500.png` 同现象），36×20 `f0x3f` RT 线索仍待查。
  - **验证**：`make -j10 app` 退出 0；`tools/test_apple_compile.sh` → `APPLE COMPILE CHECK OK: 71 sources`；`tools/test_msl_paths.sh` → `MSL path test: OK` / 8 files；`tools/run_macos_game.sh --check` → `Game files ready.`；`git diff --check` 干净。
  - **下一步入口**：主世界内存档验收——在室外按 PLUS 打开暂停菜单 → System → Save 写一个新存档，再 Return to Title/Load 该存档，用 `[save] write`/`game_data.sav` 时间戳和 `[event]` 玩家坐标确认回到高原；随后做 Co-op 双实例联机与阴影 36×20 RT 隔离实验。自动存档在外门后走了 ~40 m 仍未触发（`game_data.sav` 仍是 12-05 19:54），不要继续等自动存档。
- **`2026-12-06` | M1c-1：主世界存档/读档验收通过**
  - **暂停菜单序列**（1.9.0，实测）：
    - 打开：`PLUS` → `R`（Inventory → System）。
    - 存档：System 光标在 Save → `A` 打开 `Save progress?`（默认高亮 **Cancel**）→ `UP` 移到 Save → `A`；写档后显示 `Progress saved.`。
    - 读档：System → `DOWN` 到 Load → `A` 打开 `Select save data to load.`（顶部为最新手动档、其下 Autosave）→ `A` 选槽 → 确认框默认 **Cancel** → `UP` → `A`。
  - **主世界写档**：出神庙后（玩家 `(-1090.3, 239.9, 1862.5)`）按上述序列保存；`v190/save/save_0/1/game_data.sav` 时间戳更新为 **12-06 03:47:44**、1,027,248 B，截图 `v190/build/frames/frame_14760.png` 为 `Progress saved.`。
  - **同局读回**：随后 System → Load 选中该槽，日志 `[save] open save/save_0/1/game_data.sav mode 0x1`、`caption.sav`；加载后帧 20761 玩家位置 `(-1089.98, 239.99, 1861.99)`，截图 `build/m1c-afterload.png` 显示大高原、小地图、`Jump X / Sprint B`。**存档内容确为主世界，不是神庙 Autosave。**
  - **磁盘内容核对**：解析 `game_data.sav` 的 `PlayerSavePos` CRC `0xa40ba103`：`save_0/0` = `(-1130.17, 237.38, 1914.23)`（神庙），`save_0/1` = `(-1089.97, 239.996, 1861.97)`（室外），与运行时坐标一致。
  - **备份**：`v190/save/save_0.bak`（原始神庙 Autosave，12-05 19:54），`save_0/0` 仍是神庙自动档，`save_0/1` 是主世界手动档。启动时游戏默认读取最新档（现在是 `save_0/1`），后续测试可直接从室外主世界开始，不必再走神庙路线。
  - **验证**：`git diff --check` 干净；`tools/test_apple_compile.sh` → `APPLE COMPILE CHECK OK: 71 sources`；`tools/test_msl_paths.sh` → `MSL path test: OK` / 8 files；`tools/run_macos_game.sh --check` → `Game files ready.`。
  - **下一步入口**：Co-op 双实例联机验收（同一 1.9.0 主世界存档、SAVAGEWIND_COOP_PORT/_PEER，先验证一台上线、另一台看到 Link  puppet/位置同步，再做装备/地图图标）；阴影继续用 `NO_SHADOW=1` 绕过，36×20 `f0x3f` RT 隔离实验待做。
- **`2026-12-06` | M1c-1：Co-op 双实例联机基础验收**
  - **启动方式**（本机双实例，均读主世界档 `save_0/1`）：
    - 主机：`LARECOMP_SAVE_DIR=v190/coop_a LARECOMP_COOP_OVERLAY=coop/overlay_a SAVAGEWIND_COOP_PORT=47001 SAVAGEWIND_COOP_CODE=coop1 SAVAGEWIND_COOP_NAME=Host`
    - 客机：`LARECOMP_SAVE_DIR=v190/coop_b LARECOMP_COOP_OVERLAY=coop/overlay_b SAVAGEWIND_COOP_PORT=47002 SAVAGEWIND_COOP_PEER=127.0.0.1:47001 SAVAGEWIND_COOP_CODE=coop1 SAVAGEWIND_COOP_NAME=Guest`
    - 两个实例必须用各自的 overlay 目录，否则 `coop/overlay` 的临时文件 rename 会撞车（首轮客机 `overlay NOT built ... .tmp`）；`SAVAGEWIND_COOP_CODE` 必须相同，否则主机丢弃所有包（首轮 `not the same join code`）。
  - **连接与同步证据**（`build/coop4-*.log`）：
    - 主机：`player 1 joined from 127.0.0.1:47002`、`the world partner`、`called "Guest"`、`player 1: in our area`。
    - 两端：`create Dm_CoopLinkE at -1090.0 240.0 1862.0`；`Dm_CoopA_Armor_Default_Head`、`Dm_CoopW_Slate`、`Dm_CoopBody`、`PlayerFootStep` 均创建。
    - 客机：`we are player 1`、`player 0 is called "Host"`、`session: waiting no more`、`entry: our Link, player 1 arrives`、`maparrow: player 0 (minimap) ...`、`phase lock`。
  - **截图**：`build/coop4-host.png`、`build/coop4-guest.png`（玩家已在主世界；受方块伪影影响，第二人视觉不清晰，但 actor/护甲/武器/小地图同步日志完整）。
  - **性能/注意**：双实例各约 10–15 fps，需 ≥800 s 超时；两实例共用 romfs 只读没问题；`LARECOMP_SAVE_DIR` 让两边各有独立 save/option/coop 状态。
  - **验证**：`git diff --check` 干净；`tools/test_apple_compile.sh` → `APPLE COMPILE CHECK OK: 71 sources`；`tools/test_msl_paths.sh` → `MSL path test: OK` / 8 files；`tools/run_macos_game.sh --check` → `Game files ready.`。
  - **下一步入口**：Co-op 行为同步（移动/奔跑/跳跃、装备切换、地图图标更新、受伤/复活）和长时间稳定性；阴影根因（36×20 `f0x3f` RT 隔离/导出）；M2b-2/M2c 与 Android 构建机回归。
- **`2026-12-06` | M1c-1：Co-op 行为同步（位置/动画/地图箭头）量化验收**
  - 新增仅测试日志 `LARECOMP_LOG_COOPSTATE=1`（`runtime/coop.c`）：每 60 帧打印本机位置、网络收到的远端位置、puppet 实际矩阵位置和 puppet 层 0.0 的 AS 名；AS 变化时立即打印。
  - **移动同步**（`build/coop5-*.log`，主机走、客机看）：
    - 客机收到主机 `-1089.98 239.99 1861.99 → -1087.74 240.66 1858.13 → -1079.30 240.79 1846.72 → -1075.27 241.06 1841.64`，puppet 矩阵逐帧完全一致。
    - AS `Wait → Move → Wait` 随主机移动切换；主机看到客机 `Fall → DemoWait → Wait`，puppet 位置一致。
  - **地图箭头**（`build/coop5-guest.log`）：`maparrow: player 0` 从 `layout 510.1 -224.7 angle 0.0` 更新到 `514.9 -225.5 angle -89.4`，与主机移动方向一致。
  - **装备/护甲同步**：两端均创建 `Dm_CoopA_Armor_Default_Head` 与 `Dm_CoopW_Slate`（当前存档仅有默认头/希卡之石）；`coop4` 还创建了 `Dm_CoopBody`、`PlayerFootStep`。
  - **未验证**：跳跃 AS（主机 A 连打窗口内客机只看到 Wait/CoopIdle，可能 A 落在加载/过场；需专门测试）；装备切换（早期存档没有第二套武器/护甲）；受伤/复活（无敌人/可控坠落）；长时稳定性目前只到约 15 分钟双实例无崩溃（各 2.6–2.7 GB）。
  - **注意**：双实例必须使用独立 `LARECOMP_SAVE_DIR`、独立 `LARECOMP_COOP_OVERLAY`，并设置相同 `SAVAGEWIND_COOP_CODE`；否则分别出现 overlay `.tmp` rename 失败和 `not the same join code` 丢包。
  - **验证**：`make -j10 app` 退出 0；`tools/test_apple_compile.sh` → `APPLE COMPILE CHECK OK: 71 sources`；`tools/test_msl_paths.sh` → `MSL path test: OK` / 8 files；`tools/run_macos_game.sh --check` → `Game files ready.`；`git diff --check` 干净。
  - **下一步入口**：跳跃/装备/受伤专门测试（建议用带第二套装备和敌人/悬崖的存档或受控坠落）；阴影 36×20 `f0x3f` RT 导出/隔离；M2b-2/M2c 与 Android 构建机回归。
- **`2026-12-06` | M1c-1：Co-op 跳跃同步通过 + 36×20 RT 排除**
  - **跳跃是 X，不是 A**：截图提示 `Jump X`。单实例 `LARECOMP_LOG_MEAS=1` 确认 `[meas] 0.0 'Jump'` / `1.0 'Jump'`，Y 239.99→240.23，随后 `Land`。
  - **双实例跳跃同步**（`build/coop9-*.log`）：客机看到主机 `Wait → Jump (Y 240.27) → Land (239.97) → Wait → Jump (Y 240.28) → Land ...`，`sent` 与 `puppet` 位置逐帧一致；主机本地 `me AS 'Jump'`（Y 240.48）→ `Land` → `Wait`。
  - **装备切换/受伤/复活仍无法测**：当前存档只有默认头 + 希卡之石，没有第二套武器/护甲；没有敌人或可控悬崖测试点。需要带装备且附近有敌人/落差的主世界存档，或受控伤害工具。
  - **36×20 `f0x3f` RT 定位与排除**：
    - 创建 `addr 72cd25f600 fmt 0x3f target 1`；写入 `fs 72cadd8400 / vs 72cadd8100`；被 `fs 72cadd8b00` 在 `rt 288x164` 中采样（36×20 正好是 288×164 的 1/8）。
    - 新增 `LARECOMP_LOG_TEX36=1`（创建/写入/绑定日志）与 `LARECOMP_TEX36_LINEAR=1`（仅把该纹理的 sampler 换成 linear）。
    - 实验：linear 覆盖生效后截图 `build/m1c-tex36lin.png` 与基线 `build/m1c-tex36.png` 的方块仍在；像素自相关主周期约 **46 px**，不对应 36×20 在 2560 输出上的 ~71 px 网格。结论：36×20 是 bloom/光柱类低分辨率通道，**不是块状伪影主因**。
  - **验证**：`make -j10 app` 退出 0；`tools/test_apple_compile.sh` → `APPLE COMPILE CHECK OK: 71 sources`；`tools/test_msl_paths.sh` → `MSL path test: OK` / 8 files；`tools/run_macos_game.sh --check` → `Game files ready.`；`git diff --check` 干净。
  - **下一步入口**：用同样的“只改该 RT 采样/强制常量”隔离法测 `288×164`、`448×252` 和 shadow map/cube 的深度采样；装备/受伤用带装备+敌人的存档或受控伤害工具；M2b-2/M2c 与 Android 构建机回归。
- **`2026-12-06` | M1c-1：Co-op 跳跃通过 + 光照缓冲定位（640×360）**
  - **跳跃同步（X 键）**：单实例 `[meas] 0.0/1.0 'Jump'`（Y 239.99→240.23）→ `Land`；双实例客机看到 `Jump (Y 240.27) → Land (239.97) → Jump (240.28)`，`sent` 与 `puppet` 逐帧一致。
  - **阴影定位**：
    - `36×20 f0x3f` 是 288×164 通道的 1/8 mip（bloom/光柱）；`LARECOMP_TEX36_LINEAR=1` 后方块仍在，**排除**。
    - 新增 `LARECOMP_LOG_TEX640=1` / `LARECOMP_TEX640_LINEAR=1` / `LARECOMP_LOG_LIGHTMAP=1`。
    - 发现真正的块状来源是 **640×360 光照缓冲**（`dtex_4642_3.png` 本身就是红色块状光照图；`448×252` 是它在 0.7 缩放的物理分配）。
    - `LARECOMP_TEX640_LINEAR=1` 后 `build/m1c-tex640lin.png` 方块仍在，排除采样过滤。
    - 写 640×360 的光照 shader（`72cb120100`、`72cb11f300`、`72cb2b3600` 等）只采样 `640×360`/`1280×720`，没有低分辨率 cluster 纹理，说明块状来自 shader 内部的光照/light-list 计算（cbuf/SSBO）或 tile 索引。
  - **装备/受伤/复活**：仍缺第二套装备与敌人/可控落差；需要带装备+敌人的主世界存档或受控伤害工具。
  - **30+ 分钟 Co-op 稳定性**：未跑（本轮双实例约 15 分钟无崩溃）。
  - **验证**：`make -j10 app` 退出 0；`tools/test_apple_compile.sh` → `APPLE COMPILE CHECK OK: 71 sources`；`tools/test_msl_paths.sh` → `MSL path test: OK` / 8 files；`tools/run_macos_game.sh --check` → `Game files ready.`；`git diff --check` 干净。
  - **下一步入口**：导出 `72cb120100`/`72cb11f300`/`72cb2b3600` 的 MSL，检查 light-list/tile 索引与 cbuf/SSBO 的取整；再决定是否做 30+ 分钟双实例稳定性。
- **`2026-12-06` | M1c-1：640×360 shader MSL 检查——模糊链而非 tile 源头**
  - 导出并检查 `v190/build/msl/72cb120100_fs.metal`、`72cb11f300_fs.metal`、`72cb2b3600_fs.metal`：
    - `72cb120100` / `72cb11f300`：各 4 次 `t0.sample`，权重 `0x3e969697`（≈0.294）后与 `cb1` 累加——光柱/bloom 的 4-tap 模糊。
    - `72cb2b3600`：4 次 `t0.sample` × `0x3e800000`（0.25）——box 降采样/模糊。
  - 三个 shader 都只采样 `640×360` 或 `1280×720`，没有 light-list/cluster 纹理；块状在 1280×720 输入中已经存在，模糊链保留并扩散它。
  - 结论：640×360 是光柱/bloom 链，不是 tile 源头；继续向上追第一次写 1280×720 光罩的 pass（light-volume/light-list），检查其 cbuf/SSBO 的 tile 索引。
  - **验证**：`make -j10 app` 退出 0；`tools/test_apple_compile.sh` → `APPLE COMPILE CHECK OK: 71 sources`；`tools/test_msl_paths.sh` → `MSL path test: OK` / 8 files；`tools/run_macos_game.sh --check` → `Game files ready.`；`git diff --check` 干净。
  - **下一步入口**：用 `LARECOMP_LOG_TEX640` 的写入顺序找第一次写 1280×720 光罩的 fs/vs（在 blur 之前），导出其 MSL 检查 tile 索引；然后跑 30+ 分钟双实例 Co-op 稳定性。
- **`2026-12-06` | M1c-1：光罩写入链再下一层**
  - `LARECOMP_LOG_LM=1` 记录 1280×720 绑定/写入地址：
    - 光罩 `addr 72cc71f000 fmt 0x25` 由 `fs 72e2744600 / vs 72e2743e00` 写入；其 MSL 只有一次 `t0.sample` + `cb3` 颜色矩阵，t0 是 **640×360 f0xa/f0x25**。
    - 640×360 f0xa/f0x25 由光体积 pass `vs 72cb759a00 / fs 72cb75fd00`（864 元素、双颜色附件）写入。
    - `72cb75fd00` MSL：按 `cb3` 缩放的 UV 采样 t0/t1/t2，无 gmem、无显式 tile 索引；因此块状来自更上游的光照/光体积输入或 UV 映射。
  - 已排除：36×20（bloom mip）、640×360 的采样过滤（linear 覆盖无效）、640×360 模糊 shader（仅 4-tap blur）。
  - **下一步入口**：检查 `72cb75fd00` 的 t2（64×64 f0x5）与 64×64x6 f0x3f cube shadow，测试只对该 64×64 采样做 linear/zero 隔离；同时核对 `cb3` 缩放 UV 是否把 640×360 光罩映射到正确 tile。
  - **验证**：`make -j10 app` 退出 0；`tools/test_apple_compile.sh` → `APPLE COMPILE CHECK OK: 71 sources`；`tools/test_msl_paths.sh` → `MSL path test: OK` / 8 files；`tools/run_macos_game.sh --check` → `Game files ready.`；`git diff --check` 干净。
- **`2026-12-06` | M1c-1：64×64 光体积纹理隔离（否定）**
  - 新增 `LARECOMP_LOG_TEX64=1` / `LARECOMP_TEX64_LINEAR=1`，并限定到写 640×360 光罩的 light-volume pass。
  - 光体积 shader `72db108200`、`72db10ac00`、`72db113600`、`72db10f400` 绑定：
    - 64×64 target 8 depth 6（cube shadow）；
    - 64×64 target 1 depth 1（2D mask）。
  - 对这些绑定做 linear 覆盖后，截图 `build/m1c-tex64lv.png` 方块仍在。
  - 尺寸分析：64×64 上采样到 640×360 只会产生约 10 px 块；当前块约 23 px（640/28 ≈ 22.9），更像 **28×16 的 light-list/tile 输入**（cbuf/SSBO），而不是 64×64 纹理。
  - **下一步入口**：导出光体积 shader 的 MSL，检查 cbuf/SSBO 中 28×16 light-list/tile 索引与取整；用 `LARECOMP_LOG_LM=1` 的 640×360 写入顺序确认哪个 pass 首次产生 23 px tile。
  - **验证**：`make -j10 app` 退出 0；`tools/test_apple_compile.sh` → `APPLE COMPILE CHECK OK: 71 sources`；`tools/test_msl_paths.sh` → `MSL path test: OK` / 8 files；`tools/run_macos_game.sh --check` → `Game files ready.`；`git diff --check` 干净。
- **`2026-12-06` | M1c-1：light-volume MSL 检查 + 首次稳定性 680 s**
  - 检查 `v190/build/msl/72db108200_fs.metal`、`72db10ac00_fs.metal`、`72db113600_fs.metal`、`72db10f400_fs.metal`：
    - 四者均无 `gmem`、无显式 tile/cluster 索引；全部使用 `cb3/cb4/cb5` 常量 + `texture2d`/`texturecube`，`72db10f400` 额外使用 `depth2d_array<float> t4` 与 `rscale`。
    - 采样 UV 由 cb3/cb4 常量缩放；23 px 块不是来自显式 tile 代码，仍需查 cb4 里的光照/阴影几何与 depth2d_array 切片。
  - **64×64 linear 隔离（上一轮）**：只覆盖 light-volume pass 的 64×64 2D/cube 绑定后，`build/m1c-tex64lv.png` 方块仍在；64×64 上采样只产生 ~10 px 块，当前 ~23 px（640/28）不匹配。
  - **稳定性第一次运行**（`build/coop-long-host.log` / `coop-long-guest.log`）：
    - 两实例同时运行 **680 s（约 11.3 分钟）**；主机 20.7 fps / frame 12317 / mem 2586 MB，客机 11.7 fps / frame 12770 / mem 2600 MB。
    - 无 FATAL/SIGSEGV；主机日志见 `entry: player 1 leaves`、`figure removed`、`body deleted`，两端随后 `window closed`。
    - 不是 30+ 分钟：约 11 分钟时窗口同时关闭（疑似宿主/工具窗口生命周期，不是游戏崩溃）；需要后台长跑。
  - **进行中**：后台 35 分钟双实例稳定性测试（shell `sh_248c2891e001ENoKsLgCFa76Yd`，日志 `build/coop-long2-host.log` / `coop-long2-guest.log`），完成后按同样指标检查 FATAL/断线/内存/帧号。
  - **验证**：`make -j10 app` 退出 0；`tools/test_apple_compile.sh` → `APPLE COMPILE CHECK OK: 71 sources`；`tools/test_msl_paths.sh` → `MSL path test: OK` / 8 files；`tools/run_macos_game.sh --check` → `Game files ready.`；`git diff --check` 干净。
  - **下一步入口**：后台 35 分钟结果出来后核对；同时检查 `72db10f400` 的 depth2d_array t4 尺寸/compare 与 cb4 光照常量，定位 23 px 块的来源。
- **`2026-12-06` | M1c-1：长跑被窗口关闭截断 + ignore-quit 长跑**
  - 两次 35 分钟尝试都在 **620–680 s** 以 `window closed` 结束（无 FATAL/SIGSEGV；host 20.7/18.1 fps、guest 11.7/11.8 fps，mem 约 2.58–2.62 GB）。日志尾部为主机 `entry: player 1 leaves`、`figure removed`、`body deleted`，随后两端 `window closed`——疑似宿主/工具在约 10 分钟时发送窗口关闭/SIGTERM（SDL 转成 `SDL_EVENT_QUIT`），不是游戏崩溃。
  - 新增仅测试用 `LARECOMP_IGNORE_QUIT=1`（`runtime/main.c`、`runtime/nvn/metal/metal.m`）：忽略 `SDL_EVENT_QUIT` 并打印 `[test] window close ignored`；正常启动不受影响。
  - 已启动后台 35 分钟双实例长跑（shell `sh_248ccd43b001S1mg6DbbqnAGtk`，日志 `build/coop-long3-host.log` / `coop-long3-guest.log`，2100 s 后由外层 `pkill -9` 停止）。
  - **`72db10f400` 静态检查**：阴影是 `depth2d_array.sample_compare` 的 5-tap PCF + `t0.gather(..., rscale[1].xy)`；无 23 px tile 的显式索引。下一步查 cb4 的光照/阴影常量与 light-volume 几何。
  - **验证**：`make -j10 app` 退出 0；`tools/test_apple_compile.sh` → `APPLE COMPILE CHECK OK: 71 sources`；`tools/test_msl_paths.sh` → `MSL path test: OK` / 8 files；`tools/run_macos_game.sh --check` → `Game files ready.`；`git diff --check` 干净。
  - **下一步入口**：long3 完成后核对 30+ 分钟指标（FATAL/断线/内存/帧号）；阴影继续查 cb4 常量与 depth2d_array 切片。
- **`2026-12-06` | 文档/脚本更新 + 临时调试代码清理**
  - `docs/MACOS-RUN.md`：
    - 新增 **1.1 素材路径速查**：原始 XCI `/Volumes/MacOS_External_SSD/Downloads/BOTW/publish` → `v190/extracted/{exefs,romfs,romfs.link,botwgame.dylib,id}`、`game_version.txt=190`、`v190/save/save_0`。
    - 3.2 明确本机 XCI 路径与最终产物固定放到 `v190/extracted/`；6 更新当前验证边界（主世界/存档/Co-op 跳跃已过，阴影/装备/30+ 分钟/回归仍未完成）。
  - `tools/run_macos_game.sh`：头部注释列出素材目录约定；`--check` 现在打印解析后的 `exefs`、`romfs`、`gamelib`、`saves` 路径。
  - **清理的临时调试代码**：`coop.c` 的 actor 扫描/相机钩子/`[coopstate]`/`[meas]`，`input.c` 的 `LARECOMP_AUTO_WALK` 自动寻路，`renderer.m` 的 36×20/640×360/64×64/1280×720/lightmap 日志与 linear 覆盖，`metal.m` 的 `[tex36]` 创建日志，`fs.c` 的 save 调用链，`main.c`/`metal.m` 的 `LARECOMP_IGNORE_QUIT`。
  - **保留的真实修复**：VS `rscale` 动态槽位（`translate.c`/`shader.h`/`renderer.m`）、`[event]` 诊断的 `GUEST_LO..GUEST_HI` 边界修正、`LARECOMP_NO_SHADOW=1` 绕过开关。
  - **验证**：`make -j10 app` 退出 0；`tools/test_apple_compile.sh` → `APPLE COMPILE CHECK OK: 71 sources`；`tools/test_msl_paths.sh` → `MSL path test: OK` / 8 files；`tools/run_macos_game.sh --check` 打印素材路径并 `Game files ready.`；`--play --hidden --timeout 90` 到 frame 2514/30 fps，无 FATAL/SIGSEGV；`git diff --check` 干净。
  - **下一步入口**：30+ 分钟双实例稳定性（宿主约 10 分钟会关闭隐藏窗口，需要更长会话/专用环境）；阴影根因继续查 cb4 光照常量与 depth2d_array；装备/受伤需带装备+敌人的存档。

- **`2026-12-06` | M1c：soft Equal/NotEqual 旁路 + matid 写侧 dump（块状未消）**
  - **改动文件**：`runtime/nvn/maxwell/shader.h`（`soft_depth_cmp`、`SOFT_DEPTH_TEX_INDEX`）、`runtime/nvn/maxwell/translate.c`（FS 采 `soft_d` + unorm16 比较后 `discard_fragment`）、`runtime/nvn/metal/renderer.m`（0x32 Equal/Notequal 强制 Always；blit 快照绑定 tex30；`[[depth(any)]]` 强制 `depthWriteEnabled`；writer 编码后 `end_pass`+`LARECOMP_DUMP_DEPTH` 的 `[matid-post]`）。
  - **旁路覆盖**：已命中 Pass54 `a8fe71a62bd7a042`（Equal/`72cb759900`）、`be21f3bb9b8d8efb`（NotEqual/`72cb798e00`）及 Pass76 系 1600×900 Equal；默认仅 guest `format==0x32`（`LARECOMP_SOFT_DEPTH_D34` 可扩）。
  - **验证**：`make -j10 app` + `test_apple_compile`/`test_msl_paths`/`test_rqueue`/`test_bc_fallback` OK。神庙脚本截图 `v190/build/softdepth6.png`（对照 `d16quant.png`）：r16/r32 网格比仍 ~1.56/1.76，目视块状仍在。
  - **写侧结论**：post-encode `matid_depth_*_f32.raw` 显示 800×450/1600×900 在 `72cb6d6200` 后为平坦 `0.0156863`（4/255），**不是** 16×16 tile 噪声；软采样读到的也是坏/平数据意义上的「无材质分流」。需继续修写通路或改路由介质。未 commit/push。
- **`2026-12-06` | M1c：块状伪影攻坚（D16→D32+量化）——Equal 能亮但仍有 16×16/32×32 块**
  - **根因核实**（对照用户 A/B 与本轮实机）：
    - Pass 54 的 `72cb759900`（hash `a8fe71a62bd7a042`, ds Equal）是**无采样的纯白填充** FS，完全靠硬件 Equal 分流；`72cb798a00` VS 在 `depth_minus_one` 后 `pos.z=0`，即 Equal 目标为 material-ID **0**。
    - `72cb6d6200`（hash `2be2b4c654bc45c0`）向 d0x32 写 `k/255` 式 material-ID（`[[depth(any)]]`）；`LARECOMP_D16_AS_D32` 单独开启会让 Equal 全灭（场景黑），证实依赖 16-bit 量化边界。
    - 块在 Pass 54/76 写入、跳过二者后消失；帧间跳变 + 严格 50×29 网格仍指向 Apple TBDR 与 Equal/material-ID 深度路径的交互，而非 gather/frame-clear/chunk/OPT_DEPTH（用户已排除）。
  - **本轮落地修改**（未 commit / 未 push）：
    1. `runtime/nvn/maxwell/shader.h`：新增 `ShaderKey.depth16_quant`。
    2. `runtime/nvn/maxwell/translate.c`：MSL/GLSL 在 VS `depth_minus_one` 之后与 FS `o.depth`/`gl_FragDepth` 之后插入 `floor(z*65535+0.5)/65535`（仅 key 打开时）。
    3. `runtime/nvn/metal/metal.m`：guest `0x32` **默认** `Depth32Float`（`LARECOMP_D16_NATIVE=1` 回退真 D16）；新增 `renderer_depth_frame_fresh()`（非 scalable 深度也可每帧首次 Clear 到 1.0）；`LARECOMP_D16_AS_D32` 排查开关收敛为上述默认策略。
    4. `runtime/nvn/metal/renderer.m`：对 `format==0x32` 设 `depth16_quant`；D16-as-D32 时 polygon bias units ×256（`LARECOMP_DEPTH16_BIAS`，对齐 Vulkan）；`draw_writes` 按 `fi->out_mask`+channel_mask/`writes_depth` 标记脏；fragment depth 写完后 `end_pass()` 强制 TBDR store（`LARECOMP_NO_DEPTH_STORE=1` 可关）；`LARECOMP_CHUNK_PASSES` 默认 **8→24**；begin_pass 对深度首次绑定走 `renderer_depth_frame_fresh` Clear。
  - **实机验证**（machine 本机，`v190`，神庙读档脚本 `250:A:2,370:A:2,490:A:2,610:A:2,1000:shot:…`）：
    - `make -j10 app` 退出 0；`tools/test_apple_compile.sh` → 71 sources OK；`tools/test_msl_paths.sh` → OK / 8 files；`tools/test_rqueue.sh` → OK；`tools/test_bc_fallback.sh` → OK；`tools/run_macos_game.sh --check` → Game files ready。
    - `LARECOMP_NO_SCALE=1 LARECOMP_NO_FEEDBACK=1` → `v190/build/d16quant.png` / `d16fix2.png`：场景**有光照（非 D32 全黑）**，说明 unorm16 量化下 Equal 匹配成功；但 **16×16/32×32 块状伪影仍在**（与 `nofc.png` 同类）。异常实心块计数 ≈0～1（与基线同级），但目视网格仍明显。
    - Feedback 开启：读档后约 **18 fps**、`fbcopy ~15k/2s`、`flushes ~860–920/2s`；`NO_FEEDBACK=1` 时约 **45–48 fps**、fbcopy 0。`draw_writes` 收紧未消除真反馈环拷贝（与先前 Vulkan 结论一致）。
  - **未完成**：
    - 块状伪影根治（D16→D32+量化/清深度/强制 store **不足**）；下一步建议：把 material-ID 从 depth Equal 改为 **颜色/模板侧车**（或 FS 内采样深度做 Equal+discard），并继续查 `72cb6d6200` 写后的 depth raw 是否本身已按 tile 损坏。
    - `snapshots_mark_fb_dirty` 延迟 flush 全量移植、动态分辨率 `up_fix`/`up_patch`（`LARECOMP_NO_SCALE` 仍需）、`LARECOMP_OPT_DEPTH` 最终删除。
  - **下一步入口**：在 `renderer.m` 对 ds Equal/NotEqual + `format==0x32` 做「硬件深度测 → 采样 depth 纹理 + discard」旁路实验（可先只挡 `72cb759900` 类无纹理填充）；同步导出 material-ID depth 的 `LARECOMP_DUMP_DEPTH` 可视化；动态分辨率与 fbcopy 延迟 dirty 并行。
- **`2026-12-07` | macOS Metal 60 FPS 性能优化（Round 1–3：实现初始台地 1.0× + MetalFX → 1440p 稳态 60.0 fps）**
  - **落地改动**（`runtime/nvn/cmdbuf.c`、`runtime/nvn/objects.c`、`runtime/nvn/metal/{backend_gfx.m,metal.m,renderer.m}`，未改 Android Vulkan 路径）：
    1. **原生 `MTLLoadActionClear` 折叠与 Clear DSS 缓存**（`renderer.m`）：pass 起始全屏浮点 `CMD_CLEAR_COLOR` 与 `CMD_CLEAR_DEPTH_STENCIL` 折叠进 `begin_pass()`，fallback `clear()` 缓存 `cdss_tab[32]`，全屏 `draw_copy()` 使用 `MTLLoadActionDontCare`（`LARECOMP_NO_LOAD_CLEAR=1` 可关）。
    2. **Shadow Map 原生 `Depth16Unorm` + 小深度 `depth-decomp` 跳过 + `g_settings.shadows` 接线**（`metal.m`/`renderer.m`）：正方形 `0x32` 阴影贴图走原生 `Depth16Unorm` 并跳过 `depth16_quant` 与 256× bias 缩放（16:9 matid 保持 `Depth32Float`）；`allowGPUOptimizedContents=NO` 时跳过 `<640×360` `0x34` 冗余 double-blit；Metal `draw()` 接入 `g_settings.shadows` / `LARECOMP_SHADOWS`。
    3. **UBO 零拷贝直绑 `g_guest_buffer` + 编码器状态镜像缓存**（`cmdbuf.c`/`backend_gfx.m`/`renderer.m`）：开放 `gfx_ubo_inline_mark()` 256B block 脏表（带 `ubo_inline_count` 与 min/max block 快速短路），未内联改写的对齐 heap UBO 与不可变编译器常量（`k==1`）直绑 `g_guest_buffer`；新增 `ec` 镜像缓存去重管线/DSS/视口/裁剪/纹理/采样器/缓冲状态。
    4. **1 帧 `sync_lag` + 帧耗时接入 + `presentDrawable:atTime:` + `LARECOMP_AA` + scissor 裁剪 fbcopy**（`objects.c`/`metal.m`/`backend_gfx.m`/`renderer.m`）：消除 `waits fence` 停顿；接入 `gfx_frame_gpu_ms()`/`gfx_frame_work_ms()`；60 fps 目标启用 deadline present；2D 单层反馈拷贝按物理 scissor 裁剪。
    5. **GPU 压缩 RT + 硬件 `Depth32Float` Early-Z**（`metal.m`/`renderer.m`）：默认开启 `>=640×360` RGBA8/RGB10A2/sRGB RT 的 `allowGPUOptimizedContents=YES`（`LARECOMP_NO_OPT_RGBA8=1` 可关）；`soft_depth_cmp` 默认关闭（`LARECOMP_SOFT_DEPTH=1` 可回退），恢复硬件 Equal/NotEqual Early-Z。
    6. **根治渲染线程 CPU/停顿热点**（基于 macOS `sample` 采样，`renderer.m`/`metal.m`）：
       - `linear_writeback()`（原占渲染线程 35.7% 停顿）：对齐且在 heap 内的线性 RT 直接 GPU blit 至 `g_guest_buffer`，零临时 buffer、零 flush、零 `[c waitUntilCompleted]`；非对齐回退走 `addCompletedHandler` 异步回写（`LARECOMP_WB_SYNC=1` 可回退）。
       - `upload_texture()`（原占 9.7%）：4 路展开 64-bit `hash_full` + 64-bit 抽样 `fnv_sample` + 静态纹理复检间隔 8→32 帧（`LARECOMP_TEX_CHECK_MASK` 可调）。
       - `bind_cbufs()`（原占 7.0%）：新增 `ring_alloc_raw()` 与 `ring_ptr` 缓存，仅清零 `alloc_sz - ncopy` 尾部；`pipeline_state_hash()` 改 64-bit `hmix64()`；缓存热路径 `getenv()`（`LARECOMP_DUMP_DEPTH`、`LARECOMP_DUMP_LIGHT`、`LARECOMP_CHUNK_BREAK_D34`）。
  - **实测基准（Apple M4 16 GB，初始台地主世界稳态，`v190`）**：
    - `1.0x + MetalFX -> 2560×1440 (Retina), AA=off`：**60.0–60.7 fps**（max 18–24 ms，`waits fence 0ms/0`，[wb_diag.png](file:///Volumes/MacOS_External_SSD/BOTWRecompMobile/v190/build/wb_diag.png) 蓝天草地树影完全正常）。
    - `0.75x + MetalFX -> 2560×1440 (Retina), AA=off`：**58.1–60.0 fps**（较 Round 2 的 44.3 fps 提升 **+31%–35%**，[r3_075x_mfx.png](file:///Volumes/MacOS_External_SSD/BOTWRecompMobile/v190/build/r3_075x_mfx.png)、[bench_075x_mfx.png](file:///Volumes/MacOS_External_SSD/BOTWRecompMobile/v190/build/bench_075x_mfx.png) 画面干净）。
    - `720p (0.8x)`：基线 40.1 fps → **46.5+ fps（峰值 59.0 fps）**。
    - `Match 1.6x 原生 1440p + SMAA`：31.2 → **32.2 fps**（该档位已纯 GPU 像素/fbcopy 2.63 MP 受限）。
  - **验证**：`make -j10 app` 退出 0；`tools/test_apple_compile.sh`（71 sources）、`tools/test_msl_paths.sh`（8 files）、`tools/test_rqueue.sh`、`tools/test_bc_fallback.sh`、`tools/test_linear_wb.sh`、`git diff --check` 全部通过；`MTL_DEBUG_LAYER=1` 0 条 Metal API 校验错误。
  - **偶发黑/棕/灰天根因定位与彻底修复（Sticky Encoder `color_remap` 缓存键缺失 + BC4 3D 视图修复）**：
    - **真正根因**：通过 `LARECOMP_DEBUG_FRAME=1000` 逐 pass 对比黑天局与蓝天局（`cloud_dbg.log` vs `cloud_dbg2.log`、`pass_080.png` vs `pass_082.png`），证实不是夜晚/天气/云层着色器/3D 噪声，而是天空穹顶着色器（`vs=72cb88d400 fs=72cb890500`）同时用于 `64×64` 环境 cubemap（`g_rt_remap[0]=0` → `[[color(0)]]`）和 `1600×900` 主场景 G-buffer（sticky encoder 重映射 `g_rt_remap[0]=5` → `[[color(5)]]`），而 `get_program()`（`runtime/nvn/metal/renderer.m`）的快速哈希 `h` 与字典键 `key` **均未包含 `fkey->color_remap[0..7]`**！当 `64×64` cubemap 先编译时，主场景天空穹顶复用了 `[[color(0)]]` 变体把蓝天写进错位 RT，HDR 槽 5 保持全黑 `#000000`，后续正常白云叠在黑底上便呈现黑/棕/深灰天空。
    - **彻底修复**（`runtime/nvn/metal/renderer.m`）：① `get_program()` 哈希 `h` 与 `NSString *key` 补齐 `fkey->color_remap[0..7]`（`rm%02x...` 显式编码防 elide）；② `pipeline_state_hash()` 补齐 `g_rt_remap` 与 `g_enc_col_active`；③ 顺带修复 `bc_shadow_pf()`/`bc_slot_resolve()`（macOS 原生 BC4 渲染目标走 shadow + GPU-to-GPU 原始块直拷）、`bc_shadow_fill()` 3D `sourceBytesPerImage: row * hb` 越界及离屏烘焙目标同步编译（`LARECOMP_NO_SYNC_BAKE=1` 可关）。
    - **最终验证**：连续 3 轮初始台地实测 + 1 轮 `MTL_DEBUG_LAYER=1` 共 **4/4 纯净蓝天 + 正常白云**（[sky_fix_1.png](file:///Volumes/MacOS_External_SSD/BOTWRecompMobile/v190/build/sky_fix_1.png)、[sky_fix_2.png](file:///Volumes/MacOS_External_SSD/BOTWRecompMobile/v190/build/sky_fix_2.png)、[sky_fix_3.png](file:///Volumes/MacOS_External_SSD/BOTWRecompMobile/v190/build/sky_fix_3.png)、[sky_fix_dbg.png](file:///Volumes/MacOS_External_SSD/BOTWRecompMobile/v190/build/sky_fix_dbg.png)），`1.0x + MetalFX -> 2560×1440 (AA=off)` 保持 **58.0–60.1 fps**（Run 3 `60.1 fps max 18ms`），`MTL_DEBUG_LAYER=1` 0 条校验错误，全部 5 项单测与 `git diff --check` 通过。
- **`2026-12-07` | 修复默认配置下频繁闪烁 / 紫红区块 / 竖直白条 / HUD 损坏与默认低帧率**
  - **根因定位（A/B 实证）**：
    1. **闪烁 / 紫红区块 / 竖直白条 / HUD 损坏**：此前同时开启了可变 guest UBO 零拷贝直绑 `g_guest_buffer`（`UBO_DIRECT`）与 1 帧 `sync_lag`；当 GPU 负载较重（如默认 `match` 1440p+ 或神殿眺望场景）时，CPU 提前 1 帧覆写 `g_guest_buffer` 中复用的 UBO 槽，导致 GPU 仍在执行的上一帧读到错乱的粒子/雾效/大气/HUD 常量（基线 `def_repro` 6 帧中 `def_900`/`def_930`/`def_960` 3 帧严重损坏，关闭 `sync_lag` 或关闭 `UBO_DIRECT` 均 6/6 完全干净）。
    2. **默认低帧率**：`runtime/settings.c` 在 macOS 下默认内部渲染分辨率为 `RES_MATCH`（原生 2560×1440+ 3D 场景，`fbcopy` 达 2.63 MP 且禁用 MetalFX 场景上采样），叠加本地 `v190/botwrecompandroid.ini` 中的 `resolution = match` + `antialias = smaa`，导致实机跌至 18–31 fps。
    3. **顺带修复**：格式覆写 color view（如 `BC4` 视作 `RGBA16Uint`）未在 `fkey.rt_kind` 与 `blend_on` 中读取 `st.rt.cview[m].format`，触发 `[metal] pipeline failed: output of type float4 is not compatible with a MTLPixelFormatRGBA16Uint color attachment`。
  - **改动文件**：
    - `runtime/nvn/metal/renderer.m`：默认关闭可变 guest UBO 的 `UBO_DIRECT`（保留不可变编译器常量 `k==1` 零拷贝，`LARECOMP_UBO_DIRECT=1` 可选），新增按提交去重的 `ubo_ring_snap()` 快照缓存（对齐 Vulkan `guest_copy`，在 `backend_execute`/`ring` 轮换/`CMD_UPDATE_UNIFORM_BUFFER`/`CMD_DISPATCH`/`CMD_COPY_BUFFER_TO_BUFFER` 递增 `gcopy_gen` 瞬时失效）；修复 `fkey.rt_kind` 与 `blend_on` 对格式覆写 `cview` 的判定。
    - `runtime/nvn/objects.c`：在 `ubo_ring_snap()` 保障 UBO 线程安全后保留 1 帧 `sync_lag` 默认开启（与 Android Vulkan 一致，`LARECOMP_SYNC_LAG=0` 可关）。
    - `runtime/settings.c`、`runtime/ui/menu.mm`：Apple 平台默认内部渲染分辨率改为 `1x`（Switch 900p 3D 场景经 MetalFX 空间上采样至原生 Retina 显示，HUD 保持原生 Retina 清晰度）、`AA_OFF`，菜单默认标记 `RES_DEFAULT_AT` 同步指向 `1x`；并同步更新本机未入库配置 `v190/botwrecompandroid.ini`。
  - **验证**：
    - 全新 macOS 默认配置（`1x + MetalFX + AA=off`）：稳态锁定 **60.0 fps max 18ms**（`waits fence 0ms/0`，`lag_fresh_{900..1080}.png` 4/4 完全干净）；
    - 重压配置（`match + SMAA`）：`lag_match_{880..1090}.png` **8/8 全部干净**（0 紫红、0 竖直白条、0 HUD 损坏、0 `pipeline failed`，31.7–34.3 fps）；
    - 无环境变量直跑（`final_def.png`）与 `MTL_DEBUG_LAYER=1`（`final_dbg.png`）：画面纯净、**0 条 Metal API 校验错误**；全部 5 项单测（`test_apple_compile`/`test_msl_paths`/`test_rqueue`/`test_bc_fallback`/`test_linear_wb`）及 `git diff --check` 全部通过。
- **`2026-12-09` | Apple 版 Co-op 联机补齐（菜单链路 + iOS 编译覆盖）**
  - **审计结论**：macOS 双实例 env 直连（`SAVAGEWIND_COOP_PORT`/`_PEER`）已于 12-06 验收（见上文 `2026-12-06` 双实例条目），运行时 `framepace.c` 的 `rt_coop_frame` 钩子、通配符源文件列表、STUN 候选枚举（`coop_stun.inc` 已过滤 `awdl*`/`llw*`）、LAN 信标发现、`ios.entitlements` 多播权限与两端 `NSLocalNetworkUsageDescription` 均已就绪。唯一功能缺口：`runtime/ui/coop_menu.mm` 的 `lan_address()` 仅在 `__ANDROID__`/`__linux__` 下枚举网卡，Apple 上恒返回 false → 房主「Address」显示 Unknown 且「Copy invite link」按钮被禁用（`room_section()` 中 `have` 判定依赖它）。
  - **改动文件**：
    - `runtime/ui/coop_menu.mm`：`lan_address()` 守卫扩展到 `__APPLE__`；Apple 网卡评分——`en*`（Wi-Fi/以太网）+4、`utun*`（VPN/Tailscale）与 `pdp*`（iOS 蜂窝）−1、过滤 `awdl*`/`llw*`（AirDrop/AirPlay 点对点）、169.254 链路本地 −2，私有网段 +2 沿用 Android 规则；Android/Linux 行为不变。
    - `tools/test_ios_compile.sh`：新增 coop C 源（`coop.c`、`coop_net.c`、`coop_session.c`、`coop_save.c`、`coop_overlay.c`）与 UI 源（`coop_menu.mm`、`coop_draw.mm`）的 iPhoneOS SDK 编译检查（INC 补 ImGui 头路径）；语音部分仍由 `coop_net.c` 内 `#ifdef __ANDROID__`（JNI/DTLS/Opus）与 `BOTW_VOICE_CHAT=0` 跳过。
    - `docs/APPLE-PORT-PLAN.md`：本条日志 + 接力指针 + M2c-1 状态修订。
  - **验证**：
    - `tools/test_apple_compile.sh` → OK（71 源，macOS）；`tools/test_ios_compile.sh` → OK（17 源，`arm64-apple-ios16.4`，含 coop 7 源）。
    - `make -j10 app` → 退出 0，`.app` 签名通过；`nm build/mac15/botwrecomp` 含 `_coop_net_start`/`_rt_coop_frame`/`coop_menu_draw`/`_coop_session_enter`。
    - 双实例冒烟复验（`build/coop_smoke.sh`，host 47001 / guest 47002、`SAVAGEWIND_COOP_CODE=coop1`、各用 `v190/coop_a|coop_b` 存档与独立 overlay、脚本化输入读档+主机行走，日志 `build/coop-smoke-{host,guest}.log`）：guest 加入为 player 1、房主为 world partner；两端均 `create Dm_CoopLinkE`（`72f04f3db8`/`72f0506960`）+ `Dm_CoopA_Armor_Default_Head` + Slate puppet；地图星标 `mapicon: star placed`；共享过场 `Demo102_0` 双端确认；敌人 `Enemy_Chuchu_Ice_Junior` 已 attached；收尾计数 `sent 8016, received 8015`、双实例约 37 fps。主机日志的 `not the same join code` 来自本机 LAN 地址的发现信标回声（无害噪声，非联机失败）。
    - `tools/test_coop_net_units.sh`（macOS clang + ASan/UBSan）：`2415 checks, 0 failed`（wire 打包/STUN/NAT 单元）。
  - **风险 / 未验证**：
    - 菜单内邀请链接复制路径仅代码审计 + 编译验证，未做 UI 自动化点击验收；`lan_address()` 在真实 Mac 上取到 `en0` 地址需人工开一眼确认。
    - iOS 仍无 app 可执行文件构建目标（M2b，未在 Makefile 落地），故 iPhone 端 Co-op 只有编译级就绪，运行级验收归 M2c-1；macOS↔Android/PC 互通未在本次复验（协议与 Android 共用同一 `coop_net.c`，12-06 台账已验 Apple 双实例）。
  - **下一步入口**：性能接力指针第 1–2 项（CB3 Programmable Blending + `0x32` 硬件 Stencil Equal）不变；Co-op 侧待 M2b 的 `PLATFORM=ios` app 目标完成后做 iPhone 真机三端验收。
