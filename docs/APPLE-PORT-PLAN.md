# BOTWRecompMobile 跨平台（Android / macOS / iOS）移植方案与实施计划

> **文档状态**：方案规划（尚未开始代码实施）  
> **审计基准**：commit `37a5d50`（`0.6.4-beta`）  
> **兼容目标**：**Android（既有能力零回归） + macOS（Apple Silicon `arm64`） + iPhone / iPad（iOS `arm64`）** 三端长期共存

---

## 1. 已确认的核心技术决策

| 决策维度 | 最终方案 | 说明 |
|---|---|---|
| **多端兼容原则** | **Android / macOS / iOS 三端共存** | 所有跨平台解耦均通过特性宏与抽象接口实现，严禁破坏 Android 现有的 Gradle/NDK 构建、Vulkan/Turnip/Mali 渲染、Native Mode、LSFG、Java 壳层与自动化测试。 |
| **实施顺序** | **M0 解耦 → M1 macOS → M2 iPhone** | 先完成跨平台抽象与公共缺陷修复，再在 macOS 跑通完整原生 Metal + MetalFX 管线，最后向 iPhone 推进动态地址、AOT 静态链接与 iOS 壳层。 |
| **图形后端** | **直接实现原生 Metal + MetalFX** | **不做 MoltenVK / KosmicKrisp 过渡**。复用 `runtime/nvn/` 后端无关前端与 `runtime/nvn/maxwell/translate.c` 既有 MSL 生成器，新建 `runtime/nvn/metal/`，彻底免除 `shaderc` / `MoltenVK` / `SPIRV-Cross` 二次翻译与体积膨胀。 |
| **CPU 执行模式** | **Apple 端锁定 Recompiled Mode（免 JIT）** | Android 继续保留 Recompiled + Native 双模式；macOS 支持本机或宿主端生成 `botwgame.dylib`；**iPhone 采用 Mac 宿主端 AOT 编译 + `--dyn-base` + 静态链接（或已签名内嵌框架）+ 个人证书/Xcode 签名装机，零 JIT 依赖**。 |
| **iPhone 机型定位** | **推荐 8 GB RAM 机型，兼容低内存模式 6 GB 机型** | 申请 `extended-virtual-addressing` 与 `increased-memory-limit` 权限；6 GB 机型默认开启低内存模式与 `unit_scale=1`；4 GB 机型受 Jetsam 限制不做官方保证。 |
| **Co-op 联机** | **保留完整游戏联机同步，首版跳过语音聊天** | 保留 `coop.c`、`coop_net.c`、`coop_session.c`、`coop_save.c`、`coop_overlay.c` 及局域网/STUN/PC（SavageWind Co-op 0.3.5）互通；跳过依赖 Android Java + BouncyCastle 的语音聊天栈（`CoopVoice*.java`），仅在 Android 保留。 |
| **过场动画解码** | **动态链接 FFmpeg** | 继续复用 `runtime/hle/movie.c` + LGPL-2.1 配置的 FFmpeg（macOS 使用 `.dylib`，iOS 使用动态 `.framework` / `.xcframework`）。 |
| **帧生成 / 驱动工具** | **Apple 端禁用 LSFG 与 `libadrenotools`** | LSFG（GPL-3.0-or-later，依赖 Windows `Lossless.dll`）与 `libadrenotools` 仅保留在 Android 构建中；Apple 构建保持纯 MIT + 动态 LGPL FFmpeg + 宽松许可依赖。 |

---

## 2. 仓库现状审计摘要

### 2.1 可直接复用的“Apple 遗产”与 Android 提前铺平的基础
项目脱胎于曾支持 macOS Metal 的 LASRecomp（旧 `runtime/nvn/metal.m`、`renderer.m`、`platform/macos.c`、`Makefile` 在 `2026-10-22` commit `4bd6f94` 删除），当前代码库保留了大量关键基础设施：

1. **Mach-O 段注册仍完好**：`runtime/hle.h`（`__DATA,__hle_impls`、`__DATA,__rt_reset`）、`runtime/ipc.h`（`__DATA,__services`）、`runtime/dispatch.c`、`runtime/ipc.c`、`runtime/main.c` 的 `section$start$` / `section$end$` 均已实现 `#ifdef __APPLE__`。
2. **UI 与 Metal ImGui 骨架仍在**：`runtime/ui/menu.mm`、`runtime/ui/launcher.mm` 仍保留 `#ifdef __APPLE__` 的 Metal / `CAMetalLayer` / `ImageIO` 代码，`third_party/imgui/backends/imgui_impl_metal.mm` 仍在仓内；`runtime/ui/touch_controls.mm` 为纯 SDL3 + ImGui，**零 JNI 耦合**。
3. **Darwin 路径与 APFS 特性仍在**：`runtime/paths.c` 已有 macOS `~/Library/Application Support` / `.app/Contents/Resources` 逻辑；`runtime/romfs_build.c` 已有 APFS `clonefile()`；`runtime/hle/pl.c` 已有 macOS Hiragino 字体查找。
4. **Maxwell → MSL 翻译器仍在**：`runtime/nvn/maxwell/translate.c`（L3275–L3429）完整保留了 `key->glsl == 0` 的原生 MSL 代码生成路径（含 Apple M1 `half2` 合并修复），同时 `runtime/nvn/` 核心（`objects.c`、`cmdbuf.c`、`formats.c`、`tegra.c`、`output_scale.c`、`bc1_astc.c`、`bcdec.h`、`astc.c`、`smaa_data.c`）均为后端无关设计。
5. **Android 已提前解决了 iPhone 的两大硬难题**：
   - **`--dyn-base` 动态 Guest 地址窗口**：iOS 无法映射固定 `0x70_0000_0000`（448 GB），Android 的动态窗口机制恰好直接适用。
   - **无硬件 BC1–BC7 纹理（iPhone A 系列 GPU 限制）**：Android 为 Mali 编写的 `runtime/nvn/bc1_astc.c`（BC1/BC3/BC5 → ASTC 4×4 解析转码）+ `bcdec.h` 并行 CPU 解码 + `BcShadow` 机制可直接被 Metal 后端复用。

> [!WARNING]
> **切勿直接还原 `4bd6f94~1` 的旧版 `metal.m` / `renderer.m` 作为最终渲染器！**  
> 自 `4bd6f94` 至今已历经 **645 个提交、+111,960 行新增代码**（仅 `runtime/nvn/` 就新增了 +15,696 行 BOTW 专属修复），且历史 `metal.m`/`renderer.m` 在 BOTW 阶段从未实际编译验证过。旧代码仅用作 `MTLFXSpatialScaler`、`MTLVertexFormat` 与对象生命周期的参考，正式 Metal 后端须以当前 `0.6.4-beta` 的 `runtime/nvn/` 语义和 `exec.c`/`textures.c` 修复为准重构。

### 2.2 审计定位的关键阻断项（必须在 M0–M2 根治）

| # | 位置 | 问题描述 | 影响范围 | 修复策略 |
|---|---|---|---|---|
| 1 | `runtime/kernel.c:626` | 每个 Guest 线程设宿主栈 `256 MB`（BOTW ~45 线程 = **11.52 GB VA 黑洞**） | **iOS 致命** | 平台化配置线程栈（Android 保持原样，macOS 16–32 MB，iOS 4–8 MB） |
| 2 | `runtime/hle/heaps.c:78-82` | `CreateUnitHeap` 用宿主 `posix_memalign` 分配并把原始指针交给 Guest；macOS `malloc` 常返回 47-bit 指针（`0x6000_xxxx_xxxx`），违反 39-bit 与 `[GUEST_LO, GUEST_HI)` 校验 | **macOS / iOS 高危** | 改为从 Guest 窗口内子区（`HLE_HEAP` 或专用区域）分配；iOS 默认 `unit_scale=1` |
| 3 | `tools/gamelib_entry.c:9-13` 等 | 27 个 `subsdk1..9_*` 及 `kernel.c:294` / `coop_net.c` 的 ELF 风格弱 `extern` 引用在 Apple `ld64` 下直接报 `Undefined symbols`（且 iOS 禁用 `-undefined dynamic_lookup`） | **macOS / iOS 编译阻断** | 按实际存在模块生成 `gamelib_entry.c`，其余弱引用提供默认桩或宏隔离 |
| 4 | `runtime/kernel.c:94-113, 221-542, 734-907` | ① Apple 缺 `pthread_condattr_setclock` 退回 `CLOCK_REALTIME`；② Core 0 轮转与多处锁/仲裁器并发修复锁在 `#ifdef __ANDROID__` 内；③ Watchdog `SIGUSR2` 用 Linux `ucontext_t` + `pthread_gettid_np` | **macOS / iOS 稳定性** | Apple 用 `pthread_cond_timedwait_relative_np`；抽离 `BOTW_CORE_TURNS` 开放并发修复；Watchdog 适配 Darwin `__ss` 与 `pthread_threadid_np` |
| 5 | `runtime/platform/android.c:668-778` | Darwin 保护页缺页发送 **`SIGBUS`**（非仅 `SIGSEGV`）；`uc_mcontext` 为指针且 `__ss.__x` 仅 29 项（`__fp`/`__lr` 独立），ESR 直接位于 `__es.__esr` | **macOS / iOS 崩溃/异常** | `apple.m` 统一捕获 `SIGSEGV \| SIGBUS` 并正确读写 Darwin `mcontext64` 与 `__es.__esr` |
| 6 | 16 KB 页假设（`textures.c:1527` 等） | Apple Silicon & iOS 为 16 KB 页（`0x4000`）；`textures.c:1527` 用 4 KB 对齐 + Linux 专有 `MADV_COLD`/`MADV_PAGEOUT` 及不同语义的 `MADV_DONTNEED` | **macOS / iOS 内存驱逐** | 抽象 `plat_memory_discard()`，Apple 端向内 16 KB 对齐并调用 `MADV_FREE_REUSABLE` |
| 7 | `runtime/hle/setjmp.c:55`, `tools/gen.py:46`, `kernel.c:218` | Darwin `setjmp`/`longjmp` 每次触发 `sigprocmask` 系统调用 | **macOS / iOS 性能** | `__APPLE__` 下改用 `_setjmp`/`_longjmp` |
| 8 | `runtime/nvn/maxwell/translate.c` MSL 滞后 | 自 `4bd6f94` 后新增的 17 个 BOTW 着色器修复中有多项仅写了 GLSL 分支；且 Metal 直接绑定上限为 16 个采样器（BOTW 最多 31 个） | **macOS / iOS 渲染正确性与性能** | 补齐 MSL 全部 8 项对等修复 + Metal Argument Buffers Tier 2（详阅第 4.2 节） |
| 9 | 跨模块直调 `vk_*` 符号 | `objects.c`、`coop_world.inc`、`touch_controls.mm`、`ui_theme.mm`、`menu.mm`、`launcher.mm`、`perf_overlay.mm` 等直接引用 15+ 个通用 `vk_*` 函数 | **三端共存阻断** | M0 建立 `runtime/nvn/backend.h`，统一抽离为 `gfx_*` 后端中立接口 |
| 10 | 零散 Linux-ism | `bc_parallel.h`（`<sys/prctl.h>`、`sched_setaffinity`、`/sys`）、`objects.c`（`gettid()`）、`watch_map.c`（`/proc/self/mem`）、`fopen(..., "re")`、`menu.mm:817`（未声明 `vk_low_ram`）、`coop_menu.mm:35`（缺 `defined(__APPLE__)` 与 `en0`） | **macOS / iOS 编译与联机** | M0 统一清理或平台抽象 |

---

## 3. 三端共存总体架构

```mermaid
flowchart TD
    subgraph Core["跨平台核心层（三端完全共享）"]
        CPU["Recompiled Guest C 代码\n(tools/gen.py --simd asm)"]
        HOS["Horizon 内核 / IPC / 服务 / HLE\n(kernel / ipc / fs / audio / input / motion / movie)"]
        Coop["Co-op 联机同步\n(coop / coop_net / coop_session / coop_save)"]
        UI["SDL3 + Dear ImGui 统一 UI\n(launcher / menu / touch_controls / osk / coop_menu)"]
        NVN["NVN 前端与公共算法\n(objects / cmdbuf / formats / tegra / bc1_astc / bcdec / maxwell)"]
    end

    subgraph GfxIf["后端中立接口 (runtime/nvn/backend.h)"]
        IF["backend_* / renderer_* / gfx_*"]
    end

    subgraph Backends["平台原生图形后端（彻底分离）"]
        VK["Android: runtime/nvn/vulkan/\n(Vulkan 1.1-1.3 / Turnip / Mali / LSFG)"]
        MTL["macOS & iOS: runtime/nvn/metal/\n(原生 Metal 2.3-3 + MetalFX + MTLBinaryArchive)"]
    end

    subgraph Plat["平台适配与 App 壳层"]
        AND["Android\n(platform/android.c + Java/Gradle + Voice + Native Mode)"]
        MAC["macOS\n(platform/apple.m + AppKit + botwgame.dylib / AOT)"]
        IOS["iOS\n(platform/apple.m + UIKit + 静态 libbotwgame.a 零 JIT)"]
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

### 3.1 特性宏矩阵（替换宽泛的 `#ifdef __ANDROID__`）

在 `runtime/platform.h` 集中派生以下功能宏，彻底避免“把移动端通用能力锁死在 Android 宏里”：

| 特性宏 | Android | macOS (Apple Silicon) | iOS (iPhone / iPad) | 作用说明 |
|---|---|---|---|---|
| `BOTW_BACKEND_VULKAN` | `1` | `0` | `0` | 编译 `runtime/nvn/vulkan/`、`volk`、`VMA`、`shaderc`、`imgui_impl_vulkan` |
| `BOTW_BACKEND_METAL` | `0` | `1` | `1` | 编译 `runtime/nvn/metal/`、`MetalFX`、`imgui_impl_metal` |
| `BOTW_DYN_BASE` | `1` | `0`（或可选 `1`） | `1`（**强制**） | 启用 `g_guest_lo` 动态 Guest 地址窗口与 `--dyn-base` 表重定位 |
| `BOTW_STATIC_GAMELIB` | `0` | `0`（默认 `dylib`） | `1`（**默认**） | 直接静态链接 `libbotwgame.a`，跳过 `dlopen` 与机上编译 |
| `BOTW_NATIVE_EXEC` | `1` | `0` | `0` | 启用 `runtime/native.c` + `native_gate.S`（仅 Android） |
| `BOTW_ON_DEVICE_BUILD` | `1` | `1`（可选） | `0`（**禁止**） | 启用 `gamebuild.c` 子进程生成并编译游戏代码 |
| `BOTW_BC_TRANSCODE` | `1` | `0`（原生 BCn） | `1`（**强制**） | 启用 `bc1_astc.c`（BC1/3/5→ASTC 4×4）+ `bcdec.h` 并行解码 + `BcShadow` |
| `BOTW_CORE_TURNS` | `1` | `1` | `1` | 启用 `kernel.c` Core 0 协作轮转与 ARM64 并发修复 |
| `BOTW_MOBILE_UI` | `1` | `0`（桌面布局） | `1` | 移动端设置面板分组、状态栏/刷新率/低内存策略 |
| `BOTW_TOUCH_UI` | `1` | `0` | `1` | 启用 `touch_controls.mm` 触控按键、轮盘与灵动岛安全区适配 |
| `BOTW_VOICE_CHAT` | `1` | `0`（首版关闭） | `0`（首版关闭） | 控制 `coop_voice_wire.inc` 及语音 UI 入口 |
| `BOTW_LSFG` | 可选 `1/0` | `0`（**强制关闭**） | `0`（**强制关闭**） | GPL-3.0 帧生成模块，仅 Android 可选 |
| `BOTW_LOW_RAM_MB_THRESH` | `4096` | `0`（不自动） | `6656`（≤6 GB 自动） | 自动启用低内存配置的系统内存阈值 |

### 3.2 统一渲染后端接口契约（`runtime/nvn/backend.h`）

在 M0 阶段新增 `runtime/nvn/backend.h`，收口当前分散在 `objects.c`、`main.c`、`coop_world.inc`、`movie.c`、`framepace.c` 和 `runtime/ui/*.mm` 的后端调用。**Android 的 `runtime/nvn/vulkan/` 仅需新增薄适配函数或宏别名即可无缝实现，不改动 Vulkan 核心逻辑**：

1. **生命周期与执行（已有标准名，统一声明）**：
   - `backend_init`, `backend_reset`, `backend_guest_memory_reset`, `backend_clear_window`
   - `backend_execute(uint64_t handle)`, `backend_present(NvnTexture *t)`, `backend_represent(void)`
   - `backend_texture_destroyed(NvnTexture *t)`, `backend_pool_written(uint64_t addr, uint64_t size)`
   - `backend_vsync_offset(uint64_t t, uint64_t grid, int64_t *off, uint64_t *period)`
   - `ui_run(void)`, `nvn_background(bool on)`, `nvn_background_paused(void)`
2. **渲染同步、纹理与格式查询（已有 `renderer_*` 名，统一声明）**：
   - `renderer_flush`, `renderer_sync`, `renderer_fence_seq`, `renderer_wait_seq`, `renderer_present_count`, `renderer_stats`
   - `renderer_origin_lower_left`, `renderer_format_is_depth`, `renderer_format_has_stencil`, `renderer_format_alpha_one`
   - `renderer_mark_gpu_owned`, `renderer_is_gpu_owned`, `renderer_texture_scalable`, `renderer_upload_rgba`
   - `renderer_get_scale`, `renderer_set_scale`, `renderer_get_scene_scale`, `renderer_set_scene_scale`
   - `renderer_texture_first_write`, `renderer_texture_frame_fresh`, `renderer_texture_level_fresh`, `renderer_texture_mark_presented`, `renderer_texture_presented`, `renderer_texture_scale`
3. **从 `vk_*` 抽离的中立接口（`gfx_*`，Vulkan 与 Metal 各自实现）**：
   - **UI 纹理上传**：`gfx_imgui_texture_rgba(const void *rgba, int w, int h)`（供 `touch_controls.mm`、`ui_theme.mm`、`launcher.mm` 共享；Vulkan 返回 `VkDescriptorSet`，Metal 返回 `(__bridge_retained void *)id<MTLTexture>`）
   - **场景帧与内存模式**：`gfx_scene_frame()`, `gfx_low_ram()`, `gfx_low_ram_auto()`
   - **帧节奏与异步队列**：`gfx_pace_frame()`, `gfx_between_fps()`, `gfx_display_hz()`, `gfx_async_on()`, `gfx_async_drain()`, `gfx_async_call(...)`, `gfx_slot_async_default()`
   - **性能监控与看门狗**：`gfx_gpu_name()`, `gfx_gpu_desc()`, `gfx_frame_gpu_ms()`, `gfx_frame_work_ms()`, `gfx_pipelines()`, `gfx_compiles_total()`, `gfx_skipped_total()`, `gfx_skipped_building_total()`, `gfx_wd_enter()`, `gfx_wd_leave()`
   - **全局内存写回同步**：`gfx_last_gmem_store_seq()`, `gfx_last_writeback_seq()`, `gfx_ubo_inline_mark(...)`（Metal 统一内存下直接映射到命令缓冲 fence，无 CPU copy-back）
4. **仅 Android Vulkan 保留的 `vk_*` 符号**：`vk_adreno_*`、`vk_driver_*`、`vk_turnip_*`、`vk_dyn_render_*`、`vk_lrz_*`、`vk_heap_file_possible`、`vk_fg_*` 等全部保留在 `#if BOTW_BACKEND_VULKAN` 内。

---

## 4. 原生 Metal + MetalFX 后端详细设计（无 MoltenVK 过渡）

### 4.1 模块划分（`runtime/nvn/metal/`）

相比 Vulkan 后端的 ~19,700 行（其中大量代码用于应对 Android 碎片化驱动、Image Layout 转换、Descriptor Pool、Dynamic Rendering / Sync2 / EDS 兼容层、Copy Mode 写回与页追踪），**原生 Metal 后端体量预计仅 ~4,500–6,000 行 Objective-C / Objective-C++**，结构清晰且贴合 Apple 统一内存硬件：

| 文件 | 职责 |
|---|---|
| `runtime/nvn/metal/mtl_internal.h` | 共享状态结构体（`MtlG`、`TexBackend`、`MtlProgram`、`MtlPipeKey`、`MtlSampler`）、统计与调试开关 |
| `runtime/nvn/metal/mtl_device.m` | `MTLDevice`、`MTLCommandQueue`、`CAMetalLayer`（SDL3 `SDL_Metal_CreateView`）、`g_guest_buffer` 统一内存包装（含 iOS 分块兜底）、Present 循环、ProMotion 刷新率与前后台暂停 |
| `runtime/nvn/metal/mtl_textures.m` | NVN→`MTLPixelFormat` 映射、纹理池缓存与所有权/视图共享、Swizzle 视图（`newTextureViewWithPixelFormat:textureType:levels:slices:swizzle:`）、macOS 16-bit 打包格式展开、iOS `bc1_astc.c` + `bcdec.h` + `BcShadow` 集成、16 KB `MADV_FREE_REUSABLE` 驱逐、采样器缓存 |
| `runtime/nvn/metal/mtl_shaders.m` | 调用 `maxwell_translate(..., key->glsl = 0)` 生成 MSL、磁盘 MSL 缓存、`[device newLibraryWithSource:]` 异步编译队列、**`MTLBinaryArchive`** 磁盘管线二进制缓存、内置清屏/呈现/SMAA/FXAA MSL 着色器 |
| `runtime/nvn/metal/mtl_exec.m` | NVN 61 个命令码执行器（VS/FS 渲染管线、Compute 调度、Render-Target 反馈循环快照、延迟纹理绑定 `CMD_BIND_TEXTURES_DEFERRED`、首清合并 `MTLLoadActionClear`、间接绘制/多视口/裁剪/混合/深度模板、Sync Lag 异步提交与 GPU 时间戳统计） |
| `runtime/nvn/metal/mtl_metalfx.m` | `MTLFXSpatialScaler` 封装（macOS 13+ / iOS 16+）、缩放分辨率切换、与 `output_scale.c` 及 SMAA/FXAA 的后处理编排 |
| `runtime/nvn/metal/mtl_imgui.mm` | `imgui_impl_sdl3` + `imgui_impl_metal` 桥接、`gfx_imgui_texture_rgba`（返回持久 `MTLTexture`）与启动器/游戏内叠加层绘制 |

### 4.2 Maxwell → MSL 翻译器对等升级清单（`runtime/nvn/maxwell/translate.c`）

`translate.c` 当前的 MSL 路径（`key->glsl == 0`）仍停留在 `4bd6f94` 时期，**必须在 M1 阶段补齐以下 8 项升级**，才能保证 BOTW 全版本（1.0.0 / 1.6.0 / 1.8.2 / 1.9.0）画质与性能不输 Android Vulkan 版：

1. **开启结构化控制流（性能核心）**：解除 `translate.c:3242` 对 `c->glsl` 的限制，让 MSL 路径也使用 `maxwell_static_stacks` + `maxwell_structured` + `maxwell_struct_skips` + `maxwell_brx_window`，把 `switch (pc)` 状态机与栈数组消除为原生 `if / else / for`，大幅降低 Apple GPU 寄存器压力与管线编译时间。
2. **顶点着色器纹理坐标 `1/256` 纹素舍入（`9c3a0f3`）**：在 MSL 顶点纹理采样路径中镜像 `glsl_sample()` 的 1/256 舍入逻辑，消除地形接缝点状裂缝。
3. **Texture Gather `1/256 + 0.25` 坐标微调（`1ff912a`）**：在 MSL `gather()` 路径中镜像 `glsl_gather()` 的微调逻辑，消除草地暗点。
4. **实现 `TMML`（`7c728c0`, `c8984b2`）**：将 `translate.c:1189-1199` 中 MSL 返回 `0` 的桩替换为原生 `t<slot>.calculate_clamped_lod(s<slot>, uv)` / `calculate_unclamped_lod`，输出无符号 24.8 定点格式 `uint(max(lod * 256.0f, 0.0f))`。
5. **顶点着色器 `rscale` 表与缩放 `TXQ` 查询（`c02d363`, `2901800`）**：解除 `translate.c:604, 1351, 3337` 对 MSL 顶点阶段的屏蔽，在 VS 绑定 `buffer(18)` `rscale` 并在 `TXQ` 返回按 `rscale` 还原的 Guest 纹理尺寸，完整支持内部渲染分辨率缩放。
6. **突破 Metal 16 采样器/Stage 上限（关键架构点）**：
   - Metal 直接参数槽每阶段最多 `[[sampler(0..15)]]`（16 个），而 BOTW 单着色器最多使用 31 个纹理槽（`translate.c:539`）。
   - **推荐方案**：采用 **Metal Argument Buffers（Tier 2，所有 Apple Silicon Mac 与 A12+ iPhone 均原生支持）**，把纹理与采样器表打包为每阶段 1 个 Argument Buffer（或对常见 ≤16 槽的着色器保留直绑快速路径、>16 槽自动切换 Argument Buffer，同时在 CPU 端按采样器描述符去重以进一步减少采样器槽位占用）。
7. **整型纹理与不可过滤格式软件双线性（`soft_linear`）**：
   - 扩展 `translate.c:3352`，根据 `ShaderTexture` / 纹理格式区分 `texture*<float>`、`texture*<uint>`、`texture*<int>`。
   - 针对不支持硬件线性过滤的格式（如未支持 `supports32BitFloatFiltering` 的旧 Apple GPU 采样 `R32Float`），镜像 `soft_linear` 逻辑到 MSL（大部分 Apple Silicon M 系列与新 A 系列已原生支持 32-bit float filtering，可零开销走硬件）。
8. **局部内存精确裁剪（`fc0bb10`）**：确认 MSL `uint lmem[N]` 按着色器实际访问的最高字偏移分配，而非固定 256 字（1 KB），减少线程寄存器溢出。

> **MSL 相比 GLSL 的天然优势（可直接利用）**：
> - `device uchar *gmem [[buffer(17)]]` 支持直接按字节/半字/字读写 Guest 堆，**无需 32-bit `atomicAnd`/`atomicOr` 模拟亚字存储**。
> - `MTLVertexFormatUChar`/`Char`/`UShort`/`Short` 绑定到 MSL `float4 [[attribute(i)]]` 时，**Metal 硬件顶点拾取器原生支持整数转浮点（`USCALED`/`SSCALED` 语义）**，无需 CPU 转换。
> - M1 `hpack` `half2` 合并修复（`translate.c:3287-3290`）与 `[[position, invariant]]`、`simd_shuffle*`、`depth2d_array::sample_compare(..., level(0))` 已现成可用。

### 4.3 统一内存（UMA）映射与 iPhone `maxBufferLength` 兜底

- **macOS Apple Silicon**：`dev.maxBufferLength` 通常 ≥ 4 GB–64 GB，直接在 `HEAP_BASE`（16 KB 对齐）上调用：
  ```objc
  g_guest_buffer = [dev newBufferWithBytesNoCopy:(void *)(uintptr_t)HEAP_BASE
                                          length:HEAP_MAX
                                         options:MTLResourceStorageModeShared
                                     deallocator:nil];
  ```
  全场景零拷贝：顶点缓冲、索引缓冲、常量缓冲、Storage Buffer 和全局内存 `gmem` 全部通过 `g_guest_buffer` + `(addr - HEAP_BASE)` 偏移直读直写，**不需要页写追踪（`mprotect`+`SIGBUS`）、不需要 `gcopy_mode`、不需要 `vcache` 设备内存拷贝**！
- **iPhone（iOS）**：
  - 8 GB 机型（iPhone 15 Pro / 16 系列）通常拥有足够大的 `maxBufferLength`，优先走单 Buffer 零拷贝。
  - 若 6 GB 机型或特定 iOS 版本返回 `dev.maxBufferLength < HEAP_MAX`（3.25 GiB），采用 **512 MB / 1 GB 等宽对齐分块 `newBufferWithBytesNoCopy:` 数组**（覆盖 `HEAP_BASE..HEAP_BASE+HEAP_MAX`），在绑定常规缓冲时按块号索引，在 `gmem` 着色器中通过小块表（类似简化版 `GMap` 或 2–4 个分块指针）零拷贝寻址，依然无需额外物理内存复制！
- **缓存一致性与同步**：Apple Silicon / iPhone 为一致统一内存，但 Metal 仍要求命令编码器间正确处理写后读（`[enc memoryBarrierWithScope:MTLBarrierScopeBuffers]` 或利用 `MTLCommandBuffer` 提交边界与渲染目标 `MTLStorageModePrivate` / `Shared` 分离，确保 GPU 写回 CPU 读取前等待对应 `MTLCommandBuffer` 完成）。

### 4.4 macOS 与 iOS 纹理格式矩阵

| NVN 格式类别 | macOS (Apple Silicon) | iPhone (iOS Apple GPU) | 说明 |
|---|---|---|---|
| **BC1 / BC2 / BC3 / BC4 / BC5 / BC6H / BC7** | **原生硬件 `MTLPixelFormatBC*`** | **无硬件 BCn**：复用 `bc1_astc.c` 将 BC1/BC3/BC5 → `MTLPixelFormatASTC_4x4_LDR` / `sRGB`（BC5 配合 Swizzle `(R,A,0,1)`）；BC2/BC4/BC6H/BC7 用 `bcdec.h` 并行解码；GPU 写 BC4 走 `BcShadow` 回读 | 完美复刻 Android Mali 成熟方案，显存压缩比极佳 |
| **ASTC 4×4 .. 12×12** | **原生硬件 `MTLPixelFormatASTC_*`** | **原生硬件 `MTLPixelFormatASTC_*`** | 均原生支持 |
| **16-bit 打包格式**（`0x39` RGBA4、`0x3A/0x3C` RGB565、`0x3B/0x95-0x97` RGB5A1） | **macOS Metal 不支持** → 在 `mtl_textures.m` 上传路径做 CPU 展开为 `RGBA8Unorm` | **原生硬件** `ABGR4Unorm` / `B5G6R5Unorm` / `A1BGR5Unorm` | 避免 macOS 纹理花屏 |
| **深度与模板**（`D16` / `D24` / `D32F` / `D24S8` / `D32FS8` / `S8`） | `D16→Depth16Unorm`、`D24/D32F→Depth32Float`、`D24S8/D32FS8→Depth32Float_Stencil8`、`S8→Stencil8` | 与 macOS 完全一致 | Apple GPU 无 `D24S8`，BOTW 已验证 `D32FS8` 兼容 |
| **Swizzle 共享视图**（`a2ce055`） | 使用 `MTLTextureSwizzleChannels` 创建零拷贝 `newTextureViewWithPixelFormat:...swizzle:` | 完全一致（macOS 10.15+ / iOS 13+ 原生支持） | 修复 BOTW 1.8.2/1.9.0 小地图等视图复用 |
| **Custom Border Color** | Metal 仅提供透明黑/不透明黑/不透明白 3 种预设，与 `textures.c:2308` 回退策略一致 | 与 macOS 一致 | 已知 BOTW 兼容 |

### 4.5 NVN 核心行为与 MetalFX 管线设计

1. **必须完整迁移的 BOTW 专属 NVN 机制（对照 `0.6.4-beta`）**：
   - 完整支持 `runtime/nvn/nvn.h` 全部 61 个 `CMD_*` 命令码，重点包括 `CMD_BIND_TEXTURES_DEFERRED`（1.8.2/1.9.0 光照关键）、`CMD_COPY_TEXTURE_TO_BUFFER` / `BUFFER_TO_TEXTURE`、`CMD_DISPATCH` / `DISPATCH_INDIRECT`、`CMD_REPORT_COUNTER`（GPU 计时器换算为 Switch 单位）。
   - 纹理去重与生命周期（依赖 `objects.c` 所有权表 + 4 帧延迟释放）、`nvnTextureCompare`、Render-Target 反馈循环检测与同 Pass 拷贝快照、同 Pass 首次清屏合并为 `MTLLoadActionClear`（对 Apple TBDR 瓦片 GPU 至关重要，避免无效的片上存储回写）。
   - `MTLBinaryArchive` 持久化：每个编译成功的 `MTLRenderPipelineState` / `MTLComputePipelineState` 异步写入 `cache/metal/pipelines.metallib` / `.binarchive`，配合启动管线预热，彻底消除二次进入的着色器卡顿。
   - **可选独立渲染线程**：参考 `vulkan/async.c`，在 Metal 端同样保留命令提交解耦，避免游戏主线程被 `newRenderPipelineState` 或 `nextDrawable` 阻塞；同时对接 `Sync Lag` 设置与 `framepace.c` 的 20/30/40/45/60 fps 节奏控制。
2. **MetalFX Spatial Upscaling 集成**：
   - 在 `runtime/settings.h` 为 Apple 开放 `UPSCALE_METALFX`（默认开启；仍保留 `Off` / `FXAA` / `SMAA` 选项）。
   - 启动时通过 `[MTLFXSpatialScalerDescriptor supportsDevice:dev]` 探测能力（macOS 13+ Apple Silicon 与 iOS 16+ 全部支持）。
   - 当内部渲染分辨率（如 720p/900p）低于输出分辨率（如 1080p/1440p/Retina）时：
     - 创建具备 `scaler.colorTextureUsage` 的输入纹理与 `scaler.outputTextureUsage` 的输出纹理，`colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual`。
     - 若开启 SMAA/FXAA，可在缩放前对场景纹理执行抗锯齿，再交由 `[scaler encodeToCommandBuffer:cb]` 上采样，最后复合 HUD / ImGui（确保 UI 始终以原生屏幕分辨率锐利渲染！）。

---

## 5. CPU 执行、内存架构与 Darwin 平台层设计

### 5.1 Darwin 平台层（`runtime/platform/apple.m`）
新建统一的 Apple 平台实现 `runtime/platform/apple.m`（使用 `#if TARGET_OS_IPHONE` 区分少量 iOS/macOS 差异），完整实现 `runtime/platform.h`：

- **Guest 地址空间管理**：
  - **macOS**：默认沿用固定窗口 `0x70_0000_0000`（`mach_vm_allocate(..., VM_FLAGS_FIXED)`，碰撞时 `plat_exec` 重试，同历史 `macos.c`）；亦可通过 `BOTW_DYN_BASE=1` 走动态寻址。
  - **iOS**：强制 `BOTW_DYN_BASE=1`。使用 `mach_vm_region_recurse()` 扫描进程映射，避开 `PAGEZERO` / 主程序 / dyld 共享缓存，在 `< 2^39`（512 GB）范围内寻找 4 GB 对齐的 12.5 GB 空洞并用 `mach_vm_allocate(mach_task_self(), &addr, GW_SIZE, VM_FLAGS_FIXED)` 原子占位（无 `VM_FLAGS_OVERWRITE`，语义等价 Linux `MAP_FIXED_NOREPLACE`）。
  - **进程内热重启 (`plat_reset_guest`)**：`mach_vm_allocate(..., VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE)` 一键释放旧物理页并复位为零页。
- **高精度时钟与调度**：
  - `plat_now_ns()`：`mach_absolute_time()` + `mach_timebase_info`（使用 `__uint128_t` 避免乘法溢出）。
  - `plat_sleep_until_ns()`：`mach_wait_until()`。
  - `plat_thread_realtime()`：`thread_policy_set(THREAD_TIME_CONSTRAINT_POLICY)`（macOS 防后台定时器合并）+ `pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)`。
  - `kernel.c` 条件变量定时等待：Apple 端统一使用 `pthread_cond_timedwait_relative_np()`，彻底规避 `CLOCK_REALTIME` 校时死锁。
- **信号、空页容错（`null_read`）与崩溃诊断**：
  - 安装 `sigaltstack`（每线程 128 KB，线程退出时释放，避免 45 MB/次泄漏）+ `SA_SIGINFO | SA_ONSTACK`，捕获 **`SIGSEGV`、`SIGBUS`、`SIGILL`、`SIGFPE`、`SIGABRT`**。
  - 正确解析 Darwin arm64 `ucontext_t`：`uc->uc_mcontext->__ss.__x[0..28]`、`__fp`（x29）、`__lr`（x30）、`__sp`、`__pc` 与 `__es.__esr`（WnR = `(esr >> 6) & 1`）。
  - 完整保留 Android 端解决 BOTW 希卡之石相机/磁力空指针崩溃的 `null_read()` 容错逻辑（对 `SIGSEGV | SIGBUS` 且非写入异常生效）。
  - 栈回溯使用 `<execinfo.h>` `backtrace()` + `dladdr()`。
- **系统内存与热状态监控**：
  - macOS：`sysctlbyname("hw.memsize")`、`task_info(MACH_TASK_BASIC_INFO)`、`NSProcessInfo.thermalState`、IOKit `IOPSCopyPowerSourcesInfo`（笔记本电池信息）。
  - iOS：`os_proc_available_memory()`（直接读 Jetsam 剩余可用额度！）、`task_info(MACH_TASK_BASIC_INFO)`、`NSProcessInfo.thermalState`（映射至 `framepace_thermal_sample` 0–6 级热节流）、`UIDevice.batteryLevel`/`batteryState`、`didReceiveMemoryWarning` 触发低内存纹理回收。

### 5.2 Recompiled Mode 构建流水线（macOS & iOS 免 JIT）

1. **代码生成器公共修正（保持 Android 100% 兼容）**：
   - `tools/gen.py`：在 `__APPLE__` 生成的 `setjmp_call` 中使用 `_setjmp`；将 `botwgame_gb` / `botwgame_set_guest_base` 改为单一非弱定义置于生成的入口文件，消除 Mach-O `weak + private_extern` 隐患。
   - `tools/gamelib_entry.c`：改为由构建脚本根据实际编译的模块列表生成（只引用真实存在的 `main`、`sdk` 及启用的 `subsdkN`），彻底解决 `ld64` 弱 `extern` 未定义符号报错。
   - `tools/analyze.py`：把 `import capstone` 移入 `census()` 内部，让 `gen.py` 在 Mac 上无需额外安装 Capstone 即可生成代码。
   - 保留 `heavy.txt` 大函数降 `-O0 -fno-stack-protector -g0` 规则（避免 BOTW 1.6.0 超大函数在 Apple Clang 中编译爆内存）。
2. **macOS 构建形态**：
   - 支持 **AOT 构建脚本**（`apple/macos/build_gamelib.sh <exefs>`，直接调用本机 Apple Clang 多核并行编译产出 `botwgame.dylib`，链接方式使用 `-bundle_loader` 或共享 `libbotwruntime.dylib`）与 **启动器内本机触发构建**（复用 `gamebuild.c` 桌面分支，自动 `codesign -s -` 签名，支持 Hardened Runtime 下加载）。
3. **iPhone (iOS) 免 JIT 构建与装机流水线**：
   - `apple/ios/build_ios.sh <exefs_dir>` 在用户的 Mac 上执行：
     1. 调用 `python3 tools/gen.py --simd asm --dyn-base` 生成 C 源码与定制 `gamelib_entry.c`。
     2. 调用 `xcrun -sdk iphoneos clang -arch arm64 -miphoneos-version-min=16.0` 并行编译并打包为 **`libbotwgame.a`**。
     3. 在 Xcode 工程中将运行时（对含注册段的库加 `-force_load`）、`libbotwgame.a`、静态 `SDL3`/`libopus`/`liblz4` 与动态 **`FFmpeg.xcframework`** 链接并由用户的个人 Apple 开发者证书签名部署至真机。
   - 必需的 iOS Entitlements（`apple/ios/BOTWRecomp.entitlements`）：
     - `com.apple.developer.kernel.extended-virtual-addressing = YES`
     - `com.apple.developer.kernel.increased-memory-limit = YES`
     - `com.apple.developer.networking.multicast = YES`
   - 必需的 `Info.plist` 配置：
     - `UIFileSharingEnabled = YES`、`LSSupportsOpeningDocumentsInPlace = YES`（通过 iOS“文件”App 管理存档/Mod/日志）
     - `CADisableMinimumFrameDurationOnPhone = YES`（解锁 120 Hz ProMotion）
     - `UISupportedInterfaceOrientations` 锁定横屏（`LandscapeLeft` / `LandscapeRight`）
     - `NSLocalNetworkUsageDescription`（局域网 Co-op 联机发现提示）
     - `GCSupportsGameMode = YES` / `LSSupportsGameMode = YES`（开启 iOS/macOS 游戏模式降后台抢占）

### 5.3 iPhone Jetsam 内存预算与前后台治理（8 GB / 6 GB 机型）

| 内存项 | 常规配置（8 GB iPhone / macOS） | 低内存配置（6 GB iPhone 自动启用） | 优化手段 |
|---|---|---|---|
| Guest 堆实际驻留（统一内存共享） | ~2.0–2.8 GB | ~1.8–2.4 GB | Metal `newBufferWithBytesNoCopy:` 零拷贝，**不产生 GPU 堆副本** |
| 游戏重编译代码（`libbotwgame.a`） | ~110–150 MB（只读代码页可被系统换出/重读） | ~110–150 MB | 只读 `__TEXT` 段不计入 dirty Jetsam 峰值 |
| UnitHeap 放大（`heaps.c`） | `unit_scale = 2`（Guest 窗口内） | `unit_scale = 1`（原尺寸，省 ~150+ MB） | 避免 4 倍宿主堆浪费 |
| 宿主线程栈（~45 线程） | 4–8 MB 虚拟 / ~10 MB 物理 | 4 MB 虚拟 / ~10 MB 物理 | 修复 `kernel.c:626` 256 MB 栈黑洞 |
| Metal 私有纹理 / RenderTarget / 管线 | ~400–700 MB | ~250–400 MB（BC→ASTC 4×4 + 16 KB `MADV_FREE_REUSABLE` 驱逐） | 复用 `bc1_astc.c`（比 RGBA8 省 75% 显存）；动态降内部分辨率 720p + MetalFX 上采样 |
| **预计 Dirty Footprint 峰值** | **~2.6–3.6 GB**（8 GB 机型 Jetsam 线 ~5–6 GB，余量充足） | **~2.2–2.9 GB**（6 GB 机型 Jetsam 线 ~3.0–4.0 GB，可控） | 监听 `didReceiveMemoryWarning` 与进后台事件主动释放临时缓存与空闲管线 |

---

## 6. Co-op 联机同步、动态 FFmpeg 与原生 App 壳层设计

### 6.1 Co-op 游戏联机同步（保留）与语音聊天（首版跳过）
- **完整保留**：`runtime/coop.c`、`runtime/coop_*.inc`（不含 `coop_voice_wire.inc`）、`runtime/coop_net.c`、`runtime/coop_session.c`、`runtime/coop_save.c`、`runtime/coop_overlay.c`、`runtime/ui/coop_menu.mm`、`runtime/ui/coop_draw.mm`。
- **三端无缝互通**：支持 Apple↔Apple、Apple↔Android、Apple↔PC（SavageWind Co-op 0.3.5）同局域网及互联网邀请码/STUN/IPv6/Tailscale 联机。
- **Apple 端必改小项**：
  - `runtime/ui/coop_menu.mm:35-40, 95-114`：放开 `defined(__APPLE__)` 的 `<ifaddrs.h>` 网卡扫描，补充 `en0`/`en1` Wi-Fi 优先级评分。
  - `runtime/coop_stun.inc:146`：在已有 `pdp` 过滤基础上额外跳过 Apple P2P 接口 `awdl0` / `llw0`。
  - `plat_multicast_lock` / `plat_wifi_lock`：macOS 为空实现；iOS 配合 `multicast` entitlement 并对 UDP Socket 设置 `SO_NET_SERVICE_TYPE = NET_SERVICE_TYPE_VI` 降低延迟。
  - 当 `BOTW_VOICE_CHAT == 0` 时，隐藏 Co-op 菜单中的语音开关与麦克风测试入口，跳过 `coop_voice_wire.inc` 及 `libopus` 链接，零残留依赖。

### 6.2 动态链接 FFmpeg 方案
- 沿用 `android/deps/build_ffmpeg.sh` 的精简 LGPL-2.1 配置（`--disable-everything`，仅启用 BOTW 过场所需的 VP8/VP9/H.264/Vorbis/Opus/AAC 与 MKV/MOV/MP4 解封装，无 GPL 组件）。
- 新增 `apple/deps/build_ffmpeg_apple.sh`：
  - **macOS**：编译 `arm64` 动态库 `libavformat/avcodec/avutil/swscale.dylib`，嵌入 `BOTWRecomp.app/Contents/Frameworks/` 并设置 `@executable_path/../Frameworks` rpath。
  - **iOS**：编译 `arm64-apple-ios` 动态库并封装为 `FFmpeg.xcframework`（或 4 个独立动态 `.framework`），在 Xcode 中设为 *Embed & Sign*，满足动态链接 LGPL-2.1 合规要求。
- **不改动** `runtime/hle/movie.c` 核心解码逻辑，仅保留 `renderer_upload_rgba` 回调到 Metal 纹理。

### 6.3 原生壳层功能对照（替换 Android Java 11 个类）

| 功能项 | Android（保留不变） | macOS 原生实现 | iOS 原生实现 |
|---|---|---|---|
| **游戏文件 / DLC / Mod 选择** | SAF `ACTION_OPEN_DOCUMENT_TREE` | `SDL_ShowOpenFolderDialog` / `NSOpenPanel`（`launcher.mm` 已有桌面路径） | `UIDocumentPickerViewController` + **Security-Scoped Bookmarks**（持久化至 `UserDefaults`，启动时 `startAccessingSecurityScopedResource`），**支持免复制就地读取本机或外接 USB-C SSD 的 16 GB `romfs`** |
| **存档导入/导出与 3 份自动备份** | Java `ZipInputStream` + SAF | 通用 C/ObjC 存档管理器（`miniz` 或 Apple `libcompression`）+ `NSOpenPanel`/`NSSavePanel` + Finder 跳转 | 同一 C/ObjC 存档管理器 + `UIDocumentPickerViewController` + iOS“文件”App 直接访问 `~/Documents/saves/` |
| **触控与手势** | `touch_controls.mm` | 关闭（键盘+鼠标/手柄） | **直接启用 `touch_controls.mm`**（零 JNI，接入 `gfx_imgui_texture_rgba`）+ `safeAreaInsets` 避让灵动岛 |
| **手柄与陀螺仪** | SDL3 + Android `WindowManager` JNI | SDL3（`GameController` + `IOHIDManager`，仅前台读手柄避免输入监控弹窗） | SDL3（`GameController` + `CoreMotion`；复用 `motion.c:394-399` 已有 SDL 方向回调） |
| **震动反馈** | 手柄 + `VibratorManager` JNI | `SDL_RumbleGamepad`（`GCController.haptics`） | 手柄走 `SDL_RumbleGamepad`，机身震动接入 **`CoreHaptics` (`CHHapticEngine`)** |
| **音频会话与中断** | SDL3 AAudio + `sdl-aaudio-resume.patch` | SDL3 CoreAudio（无需补丁） | SDL3 CoreAudio + **`AVAudioSession`**（`CategoryPlayback`，响应来电/耳机拔插中断恢复） |
| **刷新率与帧节奏** | `ANativeWindow_setFrameRate` + `VK_GOOGLE_DISPLAY_TIMING` | `NSScreen.maximumFramesPerSecond` + `CVDisplayLink` / `CAMetalDisplayLink` | `UIScreen.maximumFramesPerSecond` + `CADisplayLink`（ProMotion 120 Hz + `CADisableMinimumFrameDurationOnPhone`） |
| **系统字体与 CJK 菜单** | `/system/fonts/*` | `pl.c` Hiragino + CoreText 发现系统 CJK/拉丁字体 | 打包 `DejaVuSans.ttf` / `Baloo2` + CoreText 查找 iOS 系统 `PingFang` / `Hiragino` 字体 |
| **防休眠与后台** | `BuildService` + `GameKeepAlive` 前台服务 | `NSProcessInfo.beginActivityWithOptions` 禁 App Nap | `isIdleTimerDisabled = YES`；进后台自动暂停游戏、等待存档落盘并释放临时纹理缓存 |
| **Banner / 网络下载** | `HttpURLConnection` | `NSURLSession`（或已有 `/usr/bin/curl`） | `NSURLSession` |

---

## 7. 分阶段详细实施计划（M0 → M1 → M2）

```mermaid
flowchart LR
    M0["M0: 三端解耦与公共缺陷修复\n(1-1.5 周)"] --> M1A["M1a: Apple 平台层 + MSL 升级\n(2 周)"]
    M1A --> M1B["M1b: 原生 Metal + MetalFX 后端\n(3-4 周)"]
    M1B --> M1C["M1c: macOS 集成联调与验收\n(1-2 周)"]
    M1C --> M2A["M2a: iOS 零 JIT AOT 构建与动态 VA\n(1.5 周)"]
    M2A --> M2B["M2b: iOS BC->ASTC / 内存优化 / UIKit 壳\n(2-2.5 周)"]
    M2B --> M2C["M2c: 8GB & 6GB 真机压测与 Co-op 验收\n(1 周)"]
```

### 阶段 M0：三端解耦与公共缺陷修复（预计 1–1.5 周）

**目标**：建立干净的三端特性宏与 `backend.h` 接口，消除 Android 耦合与 Mach-O/Darwin 公共缺陷，同时保证 Android 零回归。

1. **特性宏重构**：在 `runtime/platform.h` 定义第 3.1 节全部 `BOTW_*` 宏，将 `rt.h`、`kernel.h`、`kernel.c`、`dispatch.c`、`gamelib.c`、`settings.c`、`mods.c`、`codemods.c`、`main.c`、`runtime/ui/*.mm` 中的非 Android 专属 `#ifdef __ANDROID__` 替换为对应特性宏。
2. **渲染后端中立化**：
   - 新增 `runtime/nvn/backend.h`，定义全部 `backend_*`、`renderer_*`、`gfx_*` 符号。
   - 在 `runtime/nvn/vulkan/` 中补充极薄的 `gfx_*` 转发函数（直接映射到现有 `vk_*`），修改 `objects.c`、`coop_world.inc`、`touch_controls.mm`、`ui_theme.mm`、`menu.mm`、`launcher.mm`、`perf_overlay.mm` 调用 `gfx_*`。
3. **跨平台内核与内存缺陷修复**：
   - `runtime/kernel.c`：Apple 端条件变量改用 `pthread_cond_timedwait_relative_np`；对所有 ARM64 开放 `BOTW_CORE_TURNS` 与锁/仲裁器修复；线程宿主栈大小按平台宏配置；Watchdog `SIGUSR2` 分离 Linux/Darwin `ucontext_t` 与线程 ID 获取。
   - `runtime/hle/heaps.c`：UnitHeap 改为在 Guest 窗口内分配（保留 `LARECOMP_UNIT_HEAP_SCALE` 覆盖），彻底消除 macOS 47-bit 指针越界。
   - `runtime/hle/setjmp.c`、`tools/gen.py`、`runtime/kernel.c`：Apple 端切换 `_setjmp`/`_longjmp`。
   - `tools/gamelib_entry.c` 与 `tools/analyze.py`：支持按模块列表生成入口文件（消除 Mach-O 弱 `extern` 链接失败）；延迟导入 `capstone`。
   - 清理 Linux-ism：`bc_parallel.h`（Darwin 使用 `pthread_setname_np("vk-bc")` 并移除 `prctl`/亲和性）、`objects.c`（抽象 `plat_tid()` 替代 `gettid()`）、`menu.mm:817`、`coop_menu.mm:35`（`defined(__APPLE__)` + `en0`）、`coop_stun.inc`（过滤 `awdl0`/`llw0`）、`fopen(..., "re")` 清理。
4. **验收标准**：
   - Android `./gradlew assembleDebug`、现有主机与设备单元测试全部通过，运行日志与帧率无回退。
   - 公共核心 C/C++ 文件（不含 `platform/` 与 `vulkan/`）在 Apple Clang `arm64-apple-macos` 下零错误通过编译检查。

---

### 阶段 M1：macOS (Apple Silicon) 原生 Metal + MetalFX 完整可玩版（预计 6–8 周）

> **说明**：由于跳过了 MoltenVK 过渡，原生 Metal + MetalFX 渲染后端与 MSL 升级工作全部集中在 M1 完成；一旦 M1 在 macOS 上完全稳定，**M2 的 iPhone 端将直接复用 95% 以上的 Metal 渲染代码**。

#### M1a：Darwin 平台层、依赖脚本与 MSL 翻译器补齐（约 2 周）
1. 实现 `runtime/platform/apple.m`（macOS 分支）：`mach_vm_allocate`、`mach_wait_until`、`THREAD_TIME_CONSTRAINT_POLICY`、`SIGSEGV|SIGBUS` + Darwin `mcontext64` + `null_read`、`posix_spawn`、`MADV_FREE_REUSABLE`、日志与回溯、系统内存/热状态监控。
2. 编写 `apple/deps/build_deps_macos.sh` 与 `apple/deps/build_ffmpeg_apple.sh`：编译 Apple Silicon `SDL3`（3.4.16）、动态 `FFmpeg`（LGPL-2.1）、`liblz4`。
3. 升级 `runtime/nvn/maxwell/translate.c` MSL 路径，完成第 4.2 节全部 8 项对等修复，并扩充 `tools/test_translate.c` 验证 BOTW 典型着色器（VS/FS/CS、地形、草地、阴影、`TMML`、>16 纹理槽）生成的 MSL 均能通过 Apple `xcrun metal` 编译器校验！

#### M1b：原生 Metal + MetalFX 渲染后端实现（约 3–4 周）
1. 创建 `runtime/nvn/metal/` 7 个核心文件（第 4.1 节）：
   - `mtl_device.m` + `mtl_imgui.mm`：先点亮 SDL3 窗口、Metal `CAMetalLayer` 与 ImGui 启动器界面。
   - `mtl_textures.m`：实现纹理池、Swizzle 视图、采样器去重、macOS 16-bit 打包格式 CPU 展开、`D24/D24S8 → D32F/D32FS8`、`renderer_upload_rgba`（过场动画）。
   - `mtl_shaders.m`：实现 MSL 编译、`MTLBinaryArchive` 管线磁盘缓存与异步管线编译队列。
   - `mtl_exec.m`：完整实现 61 个 NVN 命令码、统一内存 `g_guest_buffer` 零拷贝绑定、Argument Buffers Tier 2（>16 采样器）、Render-Target 反馈循环快照、首清合并 `MTLLoadActionClear`、`CMD_BIND_TEXTURES_DEFERRED` 与 GPU 计时器。
   - `mtl_metalfx.m`：集成 `MTLFXSpatialScaler` 上采样（参考历史 `4bd6f94~1:metal.m`）并衔接 `output_scale.c` / SMAA / FXAA。
2. 编写 `apple/macos/CMakeLists.txt`、`apple/macos/build_gamelib.sh`（使用本机 Apple Clang 并行生成 `botwgame.dylib`）与 `.app` 打包脚本。

#### M1c：macOS 全量集成测试与画面/性能验收（约 1–2 周）
1. 恢复 `launcher.mm` 桌面启动器流程（游戏目录选取、DLC/Mod/存档管理、设置持久化、热重启 `RT_REBOOT_TITLE`/`RT_REBOOT_GAME`）。
2. 在 Apple Silicon Mac（M1/M2/M3/M4）上验证 **1.0.0 / 1.6.0 / 1.8.2 / 1.9.0**（重点 1.9.0）启动、标题界面、复苏神庙、初始台地与海拉鲁主世界。
3. 核对关键视觉回归项：地形接缝（1/256 舍入）、草地阴影（Gather 偏移）、小地图/菜单文字（Swizzle 与 `gmem`）、希卡之石相机/磁力、水面倒影、过场视频（动态 FFmpeg）、MetalFX 画质与 60 fps 稳定性。
4. 验证 macOS ↔ Android / PC（SavageWind Co-op 0.3.5）局域网与互联网 Co-op 游戏同步。
5. **验收标准**：Apple Silicon Mac 上 1080p+/MetalFX 稳定 60 fps、无已知视觉回归、过场/音频/手柄/陀螺仪/存档/Mod/Co-op 同步全部正常，且 Android 构建零回归。

---

### 阶段 M2：iPhone (iOS) 免 JIT 原生 Metal + MetalFX 首发可玩版（预计 5 周）

**目标**：复用 M1 已成熟的原生 Metal + MetalFX 渲染器与 Darwin 平台层，落地 iOS 零 JIT AOT 构建、动态 Guest 地址、BC→ASTC 纹理转码、8 GB/6 GB Jetsam 内存控制与 iOS 原生触控体验。

#### M2a：iOS 零 JIT AOT 构建流水线与动态地址窗口（约 1.5 周）
1. 在 `runtime/platform/apple.m`（iOS 分支）实现 `mach_vm_region_recurse()` + `mach_vm_allocate(VM_FLAGS_FIXED)` 动态 12.5 GB Guest 窗口保留，配合 `BOTW_DYN_BASE=1`。
2. `runtime/gamelib.c` 增加 `BOTW_STATIC_GAMELIB` 静态直连模式（直接调用链接进主程序的 `botwgame_tables()` 与 `botwgame_set_guest_base(GUEST_LO)`）。
3. 编写 `apple/deps/build_deps_ios.sh`（SDL3、动态 `FFmpeg.xcframework`、`liblz4`）与 `apple/ios/build_ios.sh`（Mac 宿主生成 `--simd asm --dyn-base` C 代码 → 编译归档 `libbotwgame.a`），创建 Xcode 工程模板并配置 Entitlements（`extended-virtual-addressing`、`increased-memory-limit`、`multicast`）与 `-force_load`。
4. 编写 `runtime/main.c` iOS 入口（`#include <SDL3/SDL_main.h>`）。

#### M2b：iOS Metal BC→ASTC、低内存控制与 UIKit 原生壳（约 2–2.5 周）
1. **iOS 纹理与统一内存适配（`runtime/nvn/metal/`）**：
   - 开启 `BOTW_BC_TRANSCODE=1`，在 `mtl_textures.m` 复用 `bc1_astc.c`（BC1/BC3/BC5 → `MTLPixelFormatASTC_4x4_LDR`/`sRGB`）、`bcdec.h` 并行解码（`bc_parallel.h`）与 `BcShadow` GPU 写 BC4 回读；启用原生 16-bit 打包格式。
   - 当 `dev.maxBufferLength < HEAP_MAX` 时启用分块 `newBufferWithBytesNoCopy:`。
   - 接入 `os_proc_available_memory()`，对 ≤ 6 GB iPhone 自动启用低内存配置（720p 内部分辨率 + MetalFX 上采样、`unit_scale=1`、积极 16 KB `MADV_FREE_REUSABLE` 驱逐与空闲管线回收）。
2. **iOS 原生 App 壳层（`apple/ios/ios_bridge.mm`）**：
   - `UIDocumentPickerViewController` + Security-Scoped Bookmarks + iOS“文件”App（`~/Documents`），实现 16 GB `romfs` 免复制就地读取及 Mod/DLC/存档 ZIP 导入导出与 3 份自动备份。
   - 解锁 `runtime/ui/touch_controls.mm`，接入 `safeAreaInsets` 避让灵动岛/Home Indicator；接入 `CoreHaptics`、`AVAudioSession`、`CADisplayLink`（ProMotion 120 Hz + 30/40/60 fps 帧节奏）、`NSProcessInfo.thermalState` 热节流、`NSURLSession` 与 CoreText CJK 字体。
   - 实现 `applicationDidEnterBackground` / `didReceiveMemoryWarning` 钩子：自动暂停游戏、等待存档写完并主动清理瞬态 Metal 纹理/缓存。

#### M2c：iPhone 真机压测与 Co-op 联机验收（约 1 周）
1. 在 **8 GB RAM iPhone（如 iPhone 15 Pro / 16 系列）** 上验证：免 JIT 个人证书签名安装、外置/本机 16 GB `romfs` 免复制启动、MetalFX 缩放、触控+手柄+陀螺仪、BC→ASTC 画面质量、连续游玩 30+ 分钟内存曲线与温控节流。
2. 在 **6 GB RAM iPhone（如 iPhone 13 Pro / 14 / 15）** 上验证低内存模式自动触发与 Jetsam 峰值控制（目标峰值 < 2.9 GB）。
3. 验证 **iPhone ↔ macOS ↔ Android ↔ PC（SavageWind Co-op 0.3.5）** 跨端游戏联机同步（确认无语音模块干扰，局域网多播与互联网邀请码均正常）。
4. **验收标准**：8 GB 机型稳定流畅可玩、6 GB 低内存模式可正常进世界游玩、三端 Co-op 同步互通、Android 原有测试全绿。

---

## 8. 规划中的新增目录结构

保持根仓库结构整洁，与现有 `android/` 平行新增 `apple/` 与 `runtime/nvn/metal/`：

```text
BOTWRecompMobile/
├── android/                        # 原有 Android 工程与脚本（保持不变）
├── apple/                          # [新增] Apple 平台构建与原生工程
│   ├── deps/
│   │   ├── build_deps_macos.sh     # SDL3, lz4 (macOS arm64)
│   │   ├── build_deps_ios.sh       # SDL3, lz4 (iOS arm64)
│   │   └── build_ffmpeg_apple.sh   # 动态 LGPL FFmpeg (.dylib / .xcframework)
│   ├── macos/
│   │   ├── CMakeLists.txt
│   │   ├── build_gamelib.sh        # Mac 本机 Apple Clang 编译 botwgame.dylib
│   │   ├── bundle_macos.sh         # 打包 .app + @rpath 动态 FFmpeg + 签名
│   │   └── Info.plist / entitlements
│   └── ios/
│       ├── BOTWRecomp.xcodeproj/   # Xcode 模板工程（静态链接 libbotwgame.a + 动态 FFmpeg）
│       ├── build_ios.sh            # Mac 宿主端 AOT 生成 C + 编译 libbotwgame.a
│       ├── ios_bridge.mm           # UIDocumentPicker / Bookmarks / CoreHaptics / AVAudioSession / DisplayLink
│       ├── Info.plist
│       └── BOTWRecomp.entitlements # extended-virtual-addressing + increased-memory-limit + multicast
├── docs/
│   └── APPLE-PORT-PLAN.md          # 本文档
└── runtime/
    ├── nvn/
    │   ├── backend.h               # [新增] 统一渲染后端中立接口契约
    │   ├── vulkan/                 # 原有 Android Vulkan 后端（仅补薄 gfx_* 适配）
    │   └── metal/                  # [新增] macOS & iOS 原生 Metal + MetalFX 后端
    │       ├── mtl_internal.h
    │       ├── mtl_device.m
    │       ├── mtl_textures.m
    │       ├── mtl_shaders.m
    │       ├── mtl_exec.m
    │       ├── mtl_metalfx.m
    │       └── mtl_imgui.mm
    └── platform/
        ├── android.c               # 原有 Android 平台层（保持不变）
        └── apple.m                 # [新增] macOS & iOS 共享 Darwin 平台层
```

---

## 9. 关键风险与合规备忘

1. **跳过 MoltenVK 的首要技术风险 — Metal 渲染器一次性工作量**：M1b 阶段需要把 `0.6.4-beta` 积累的 BOTW 图形修复（61 个命令码、延迟纹理绑定、RT 反馈快照、Swizzle 视图、1/256 舍入、`TMML`、`rscale`）一次性在原生 Metal 与 MSL 中对齐。应对策略：在 M1a 先用 `xcrun metal` 对真实 BOTW 着色器批跑编译测试，在 M1b 利用内置调试帧（`g_debug_frame` / `renderer_save_texture`）逐 Pass 对比 Android 渲染基准图。
2. **6 GB iPhone Jetsam 边界风险**：即使开启 `increased-memory-limit` 与零拷贝统一内存，6 GB iPhone 在复杂城镇/切换场景仍可能逼近 Jetsam 阈值。应对策略：实测监控 `os_proc_available_memory()`，当可用内存低于安全水位（如 300 MB）时主动触发非活跃纹理/Shader 缓存驱逐。
3. **LLDB 调试信号拦截**：在 Xcode 调试运行触发 `null_read` 时，LLDB 会先截获 `EXC_BAD_ACCESS`；需在 Xcode Scheme 启动参数/断点脚本中配置 `process handle -p true -s false SIGSEGV SIGBUS`。
4. **版权与开源合规**：
   - 本仓库只维护开源运行时、工具链与 Xcode 工程模板，**绝不提交或公开发布包含 Nintendo 游戏代码重编译产物的 `botwgame.dylib` / `libbotwgame.a` / `.ipa`**；由用户使用自己合法提取的游戏 Dump 在 Mac 上本地构建签名。
   - Apple 构建强制关闭 LSFG（GPL-3.0）且不链接 Unicorn（GPLv2，仅作为 Mac 离线代码生成工具独立运行）；FFmpeg 严格采用 LGPL-2.1 配置并以动态库 / 动态 `.framework` 形式分发，保留 `NOTICE.md` 与对应开源许可声明。
