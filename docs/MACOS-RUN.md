# macOS 运行指南（BOTW Recomp）

本机**已经准备好**游戏素材和编译产物，可以直接运行；这份文档同时说明换一台 Mac / 重新克隆仓库时怎么准备。

> 游戏文件只来自玩家自己的 dump，仓库不包含、也不提交任何 `main`/`sdk`/`romfs` 数据。
> `.gitignore` 已忽略 `extracted/`、`v160/`、`v182/`、`v190/` 和 `game_version.txt`。

## 1. 本机现状（已就绪）

游戏版本是 **v1.9.0**（update ExeFS 的 build id `cd57b23fa4bbad65`，RomFS `System/Version.txt` 也是 `1.9.0`）。

| 路径 | 内容 | 大小 |
|---|---|---|
| `build/mac15/botwrecomp` | 开发版可执行文件 | — |
| `build/BOTW Recomp.app` | 打包后的 `.app` | — |
| `v190/extracted/exefs/` | `main`、`sdk`、`main.npdm`、`rtld`、`subsdk0` | ~27 MB |
| `v190/extracted/romfs/` | 已解密的完整 RomFS（base + update 补丁） | ~14 GB |
| `v190/extracted/romfs.link` | 一行文本，内容是上面 romfs 的绝对路径 | — |
| `v190/extracted/botwgame.dylib` | 由玩家 exefs 生成的游戏代码 | 110 MB |
| `v190/extracted/botwgame.dylib.id` | 与 app 的 `GAMELIB_ID` 匹配 | — |
| `game_version.txt` | `190` | — |

日志：`v190/botwrecomp.log`（运行目录是 `v190/`）；启动器/游戏状态也会打印到终端。

### 1.1 素材路径速查

| 用途 | 本机路径 |
|---|---|
| 原始安装 / XCI 素材（只读，不复制进仓库） | `/Volumes/MacOS_External_SSD/Downloads/BOTW/publish` |
| 解出的 ExeFS | `v190/extracted/exefs/`（`main`、`sdk`、`main.npdm`、`rtld`、`subsdk0`） |
| 解出的 RomFS（base + update 合并） | `v190/extracted/romfs/`（~14 GB） |
| RomFS 链接（绝对路径） | `v190/extracted/romfs.link` |
| 生成的游戏代码 | `v190/extracted/botwgame.dylib` + `botwgame.dylib.id` |
| 版本选择 | 仓库根 `game_version.txt`（`190`） |
| 存档 | `v190/save/save_0/`（可用 `LARECOMP_SAVE_DIR` 指向副本） |

`tools/run_macos_game.sh --check` 会打印以上解析后的实际路径。

## 2. 直接运行

```sh
cd /Volumes/MacOS_External_SSD/BOTWRecompMobile

# 启动器（PLAY / SETTINGS / QUIT）
tools/run_macos_game.sh

# 跳过启动器，直接进游戏（v1.9.0）
tools/run_macos_game.sh --play

# 无窗口跑，到第 1800 个已呈现帧保存截图后退出（测试用）
tools/run_macos_game.sh --play --shot 1800

# 脚本化输入：第 3000 帧按 A 2 帧，第 9000 帧截图
tools/run_macos_game.sh --input "3000:A:2,6000:A:2,9000:shot:world"

# 只检查游戏文件是否齐全，不启动
tools/run_macos_game.sh --check
```

等价的原始命令：

```sh
cd /Volumes/MacOS_External_SSD/BOTWRecompMobile
LARECOMP_LAUNCHER_AUTOPLAY=1 ./build/mac15/botwrecomp
```

## 2.1 画质与帧率（Apple M4 实测，2026-12-10）

从标题画面进游戏要点三次 A：`继续游戏` → 选存档（默认第一条）→ 确认`开始`。
测试跑可以用脚本一次进主世界，例如第 4 条（大高原）存档：

```sh
tools/run_macos_game.sh --input "300:A:4,700:DOWN:2,750:DOWN:2,800:DOWN:2,950:A:4,1400:A:4" \
  --shot 2400 --timeout 240 --log build/bench.log
```

`--play` 只跳过本 App 的启动器，停在游戏标题画面；上面这条才直接进到主世界。
（菜单按设计锁 30 fps，标题/存档界面测到的 30 fps 不是主世界帧率。）

主世界稳态实测（窗口 2560×1440 drawable、阴影开、MetalFX 上采样；fps 为日志 2 秒窗口）：

| 配置 | 结果 |
|---|---|
| 1x（1600×900）+ SMAA | 58–60 fps |
| 1x + AA 关 | 60.0 fps（fence 等待 ~0） |
| 1.125x + AA 关 | 53–59 fps |
| 1.25x + AA 关 | 45–52 fps |
| Dynamic（修复后）+ SMAA | 大高原 59–60 fps，内部自动落在约 0.55–0.70×Match（≈1408–1792 宽，随场景浮动）；轻场景自动升到 Match（原生场景分辨率） |

结论：这台机器上固定 1.25x 守不住 60；要「画质更高且守 60」用 **Dynamic**：
它在重场景自动降到能守住 60 的分辨率、轻场景升回原生，代价是切换分辨率时有短暂卡顿。
已在 `v190/botwrecompandroid.ini` 把 `resolution` 设为 `dynamic`（保留 `antialias = smaa`）。
不想要自动切换的话，菜单 `Video > Internal resolution` 改回 `1x` 即可（想锁满帧就同时把
`Anti-aliasing` 设为 Off）。

已落地的画质/调度修复（`LARECOMP_ANISO=0` 可关掉各向异性下限）：

- 各向异性过滤下限 16x（`runtime/nvn/metal/renderer.m`）：游戏本身给几乎所有采样器设的是
  1x，地面在斜视角下发糊；Apple GPU 的各向异性几乎免费（16x 与 0x 在同一场景 A/B 均为
  60.0 fps，GPU 时间差在噪声内）。只抬 `maxAnisotropy`，不动游戏的 LOD min/max，比较
  （阴影）采样器除外。`LARECOMP_ANISO=<n>` 改下限，0 = 不抬。
- Dynamic 在 Metal 下的分辨率决策（`runtime/nvn/output_scale.c`）：Metal 后端把每个已完成
  命令缓冲的 GPU 时长相加来估 GPU 时间，饱和时该和值≈帧时间，原来的预测性降档条件会把它
  永远压在最低档（0.5）且不再升回；现在这种窗口改看帧时间本身决定升/降档，静止场景能探测
  回升、帧一滑就降。Android/Vulkan 的判断路径不变。

### 2.1.1 低成本画质四件套（1→3→4→2，2026-12-10 第二轮实测）

先量 GPU 时间：日志新增 `gpuU` = 该 2 秒窗口内已完成命令缓冲（含呈现 CB）GPU 区间的合并
时间（旧的 `gpu` 是各 CB 时长之和、会重复计算重叠提交，约高估 1.5–2 倍）。1x 基线
（窗口 1280×720pt = 2560×1440 drawable、`LARECOMP_SCALE=1`、第 4 存档场景静止机位）：
每帧 GPU 忙时约 11.6 ms（无 AA/锐化/bias）、142 passes、6.5 flushes、fbcopy 11.0 次/帧
（均值 0.46 MP，合计 5.1 MP/帧，主要是快照剪刀矩形 + 复用已省下大头）。

按顺序落地的四项（都可单独开关做 A/B）：

| 项 | 做法 | 开关 | 实测（1x，同场景同机位） |
|---|---|---|---|
| 1 各向异性 | mipmapped 颜色采样器下限 16x（见上） | `LARECOMP_ANISO` | 60.0 fps，与 0x 无差别 |
| 3 SMAA 前置 | SMAA 从呈现路径（输出尺寸 2560×1440）移到场景 MetalFX 之前（内部分辨率 1600×900）；场景已上采样时呈现路径跳过重复 SMAA | 菜单 Anti-aliasing SMAA；`LARECOMP_AA=off` 关；`LARECOMP_SMAA_SCENE=0` 回旧行为 | 场景 SMAA+CAS+bias 合计 gpuU 12.7 ms/帧，比旧呈现 SMAA（13.5 ms/帧）还低；全关 11.6 ms/帧。三者都锁 60.0 fps、最长帧 18 ms |
| 4 RCAS 锐化 | MetalFX 空间缩放后加 FSR1 RCAS（移植自 Vulkan 的 `rcas.frag`），场景与呈现两条缩放路径都加、同一帧只加一次 | `LARECOMP_NO_CAS=1` 关；`LARECOMP_CAS_STOPS=<f>` 改强度（默认 0.2 stops = exp2(−0.2)，与 Vulkan 一致；0 最强） | 含在 3 的合计里（<0.3 ms 量级） |
| 2 LOD bias | Metal 采样器没有 lodBias（Vulkan 用 `mipLodBias` 传游戏值，这里被丢弃）。改为着色器翻译时给隐式片段 `sample()` 加 `bias(rscale[slot].z)`，渲染器按绘制填：guest bias + 上采样偏移；显式 TEX bias 同样加偏移（`rscale[slot].w`）。上采样偏移只作用于写入场景 RT 的 pass，自动算 `−log2(显示行数/内部行数)`（1x@1440p = −0.68，Match = 0），钳在 [−0.85, 0] | `LARECOMP_NO_LOD_BIAS=1` 全关（翻译期）；`LARECOMP_LOD_BIAS_OFFSET=<f>` 覆盖自动偏移（草地闪烁时往回收，如 −0.3） | 世界阶段 154/177 个 FS、541 处采样带 bias，无编译失败；guest bias 本身只有 3 个采样器非零（−1），主要收益是上采样负偏移。显式 TEX bias 路径本场景未触发（代码与既有显式 bias 同形） |

A/B 截图（同机位）：`build/shot_new2_default.png`（四件套全开）对
`build/shot_new2_legacy.png`（`LARECOMP_SMAA_SCENE=0 LARECOMP_NO_CAS=1 LARECOMP_NO_LOD_BIAS=1`）：
约 12% 像素差 >8/255，栅栏与地毯纹理更锐，未见损坏或闪烁（静止机位；草地闪烁风险需户外
机位另行验证，回调方式见上表）。

Dynamic 已在 Metal 下验证：日志出现 `1.00 -> 0.95 -> 0.85 -> 0.80 -> 0.85 -> 0.80` 的升降档，
稳态约 0.80×Match（内部约 2048×1152）守 60.0 fps，fbcopy 11 次/帧、0.76 MP 均值（8.4 MP/帧）。

反馈拷贝（`LARECOMP_LOG_FEEDBACK=1` 看明细）现状：快照复用 + 剪刀矩形已在省大头
（1x 时 5.1 MP/帧，远低于早期「全屏拷贝」估算）。剩余拷贝的失效原因：compute 全量失效、
barrier 时 flush 工作区脏标记、深度全尺寸（1600×900，vertex 阶段采样深度、约占拷贝数 1/3）。
再进一步的路线（未落地）：片段同像素采样改 Apple framebuffer fetch（tile 内存直读，
省拷贝与 pass 中断）；vertex 采样深度且该 draw 不写深度时，用「无附件 pass」替代拷贝
（需按 RT 配置拆管线）。在那之前，固定分辨率提不上去的主因是像素量本身而非 fbcopy。

### 2.1.2 户外隔离 A/B、Match 实测与 fbcopy 优化（2026-12-10 第二阶段）

户外场景：存档槽 5（大高原斜坡）——脚本输入在原命令基础上把选档的 `DOWN:2` 重复 5 次
（700/750/800/850/900）即进户外。稳态（shot 3200）：180 passes/帧、7.8 flushes/帧、
fbcopy 16.0 次/帧 ×0.77 MP = 12.3 MP/帧、gpuU 约 15.6 ms/帧（仍锁 60.0，但比神庙的
12.7 ms/帧紧得多）；户外帧率噪声（流式加载、fence 等待）约 ±1 ms。

隔离开关（同场景同机位）：

- 各向异性：远景石板路（斜视角地面）在 16x 下砖纹清晰、`LARECOMP_ANISO=0` 时发糊
  （`build/out_crops_far.png` 上下对照）；近景斜坡本身接近正对镜头，差异不明显。
- CAS：斜坡 crop 梯度能量 base 13.36 vs `LARECOMP_NO_CAS=1` 10.70（+25% 锐度能量）。
- LOD bias 偏移：`LARECOMP_LOD_BIAS_OFFSET=0/-0.3/-0.68` 各跑一轮带 RSTICK 运镜的连续帧
  （每 4 帧存一张，`LARECOMP_SCREENSHOT_EVERY`；注意它与 `--shot` 的退出钩子冲突，
  要用脚本内 `shot:` 标记 + `--timeout` 收尾）。运镜期间的帧间差/梯度归一化：0 档 3.26、
  −0.3 档 3.13、−0.68 档 3.09——该代理指标下看不出 −0.68 的额外闪烁（运镜期流式加载卡顿
  让绝对差不可比）。静态锐度三档接近（梯度能量 13.1/12.7/13.1，远景另有云影漂移噪声）。
  结论：保持自动偏移（1x@1440p ≈ −0.68），户外静态机位未见闪烁代价；草地近景闪烁仍需
  户外长时间运镜另行确认。

Match（1.6x，户外，`LARECOMP_SCALE=1.6`）实测（不是外推）：约 35.7 fps、gpuU 28.0 ms/帧
（饱和、完全 GPU bound）、fbcopy 15.8 次/帧 ×1.97 MP = 31.1 MP/帧、180 passes/帧。
拷贝构成（`LARECOMP_LOG_FEEDBACK=1` 抽样）：320×180 guest 小图约 38%、1600×900 guest 的
MRT 颜色（rt-change/barrier 失效）约 37%、深度（stage0、compute 失效）约 13%、800×450 约 12%。

已落地的两项 fbcopy 优化：

1. **深度绕行 pass**（`LARECOMP_FB_DEPTH_DETOUR=0` 关）：vertex 采样深度、depth test/write
   关闭、无 stencil、FS 不写深度、非 soft-depth 的 draw（地形高度取样那类，fs 12830618），
   不再拷贝深度快照，而是结束当前 pass（深度落盘可采样）后以「无深度附件」的 pass 直接
   采样活深度纹理，draw 结束恢复 `st.rt`（含全部退出点）。日志新增 `fbdet` 计数。
   户外 1x 隔离 A/B：fbcopy 12.3 → 9.3 MP/帧（−25%，深度拷贝归零，约 1.9 次/帧改走绕行），
   passes 数不变（绕行的 pass 中断与拷贝的中断相同），gpuU 在户外噪声内（14.9–15.5 → 16.0–16.6）。
2. **compute 快照失效收窄**（`LARECOMP_COMPUTE_SNAP_NARROW=0` 关）：翻译器没有纹理图像写，
   compute 只能经 STG 改 guest 内存；原实现无条件全量失效。现改为：无 STG 的 dispatch
   不失效；有 STG 时只失效 guest 范围与本次 ssbo/ubuf 绑定范围交叠的快照，深度序数同步条件化。
   户外稳态下深度拷贝随后改由 guest 的 clear-depth 触发，稳态计数无变化（收益主要在运镜流式期）。

两项合计在 Match：35.7 → 38.3 fps（+7%），gpuU 28.0 → 26.1 ms/帧，fbcopy 31.1 → 24.1 MP/帧，
截图无地形/贴图损坏。剩余大头（MRT 颜色拷贝）需要 framebuffer fetch 或无附件 pass 拆分
（片段同像素读在格式/坐标上成立才行），按 pass 中断的 tile 存取成本估算，优先级低于时域上采样。

**MetalFX 时域上采样：GO（立项做 spike）/ NO-GO（直接上生产）**。本机探针（MetalFX 框架、
Apple M4）：`supportsDevice=1`，缩放器以 RGBA8/RGBA16Float 输入 + Depth32Float 深度 +
RG16Float 运动纹理可成功创建，支持放大倍数 1.0–3.0（含 0.75x 渲染时所需的 1.33 倍）。
我们手里已有的：场景深度每帧可用（0x34 → Depth32Float，含 R32Float 快照先例）、
UBO 逐 draw 快照进 ring 的补丁点（`bind_cbufs`/`up_patch_buf` 先例）、场景缩放输入点
（`renderer_metalfx_scene`）。缺的、也是主要风险：
(1) 运动矢量要自合成——guest 着色器不输出 MV、翻译器无 MV 路径，需用深度 + 前/后帧 VP
矩阵在 compute 里反投影生成；
(2) VP 矩阵在各场景 VS 的 guest UBO 中的偏移尚未定位（现有代码只按值模式找分辨率常量，
没有任何矩阵定位逻辑）——这是整条链上唯一未验证的硬骨头，抖动注入（改投影矩阵）也依赖它；
(3) reactive mask（API 支持，macOS 14.4+；需为草、水、粒子生成，近似做法是在 MV compute 里
用重投影色差阈值合成）；
(4) 历史失效管理（切场景/分辨率变化/传送时重置，缩放器内部历史需配合帧号判断）。
预估：spike（UBO dump + VP 关联定位、MV compute、环境开关后在 0.75x 接入）约 1–2 周，
做到画质可用并调参另需 2–3 周。建议第一步先做 VP 定位：用已知运镜（脚本 RSTICK）dump
主场景 VS 的 UBO，找与深度重投影误差最小的 16 浮点矩阵候选。

脚本选项：

| 选项 | 作用 |
|---|---|
| `--play` | 设置 `LARECOMP_LAUNCHER_AUTOPLAY=1`，启动器自动 PLAY |
| `--shot N` | 第 N 个已呈现帧保存 `build/macos-shot-N.png`，然后退出；默认隐藏窗口 |
| `--out PATH` | 截图路径 |
| `--input SPEC` | 设置 `LARECOMP_INPUT`，并跳过启动器；格式 `帧:按键:持续帧`，按键有 `A/B/X/Y/L/R/PLUS/MINUS/方向/STICK_*`，`shot` 为截图 |
| `--hidden` / `--visible` | 隐藏 / 显示窗口 |
| `--log PATH` | 把 stdout/stderr 写到文件 |
| `--timeout N` | N 秒后强制结束游戏（防止卡死；测试必用） |
| `--check` | 只检查文件 |

## 3. 换一台 Mac / 重新准备素材

需要：Apple Silicon Mac、macOS 15+、Xcode Command Line Tools、CMake/Ninja（`brew install cmake ninja`）、Python 3。

### 3.1 构建依赖和 app

```sh
python3 -m venv tools/venv
tools/venv/bin/pip install unicorn capstone lz4

make deps-macos        # SDL3 3.4.18 + 动态 LGPL FFmpeg 9.0.2 -> build/deps-macos
make app               # build/mac15/botwrecomp + build/BOTW Recomp.app
```

### 3.2 准备玩家自己的游戏文件

最低需要两样东西：

- **ExeFS**：`main`（NSO）、`sdk`（NSO）、`main.npdm`、`rtld`、`subsdk0`
- **RomFS**：完整的 `romfs/` 目录，`romfs/System/Version.txt` 必须与版本匹配

来源可以是自己的 Switch dump（`Dump/<title id>/exefs` + `romfs`），也可以从自己的 XCI 解密提取。**本机的 XCI 在
`/Volumes/MacOS_External_SSD/Downloads/BOTW/publish/`**（只读素材，不要复制进仓库）。XCI 示例（`nstool` /
`hactool` 均可；下面用 `nstool`），最终产物固定放到 `v190/extracted/`：

```sh
# 看 XCI 里的 Secure 分区
nstool -k prod.keys --fstree game.xci

# 取出 Program NCA（内容类型 Program；v1.9.0 的 update NCA 里有 ExeFS）
nstool -k prod.keys -x /secure/<program>.nca program.nca game.xci

# ExeFS（partition 0）
nstool -k prod.keys -x /0 v190/extracted/exefs program.nca

# RomFS：base 直接取；update 的补丁 RomFS 需要 --basenca 指向 base NCA
nstool -k prod.keys --part1 v190/extracted/romfs base.nca
nstool -k prod.keys --basenca base.nca --part1 v190/extracted/romfs update.nca

# 用链接而不是再生成 14 GB romfs.bin（路径写绝对路径）
printf '%s\n' "$PWD/v190/extracted/romfs" > v190/extracted/romfs.link
```

判断版本：`runtime/loader.c` 的 `game_version_of_build()` 认识 1.0.0 / 1.6.0 / 1.8.2 / 1.9.0 的 `main` build id；`romfs/System/Version.txt` 也要一致。版本目录规则：

```text
v1.0.0: <数据根>/extracted/
v1.6.0: <数据根>/v160/extracted/
v1.8.2: <数据根>/v182/extracted/
v1.9.0: <数据根>/v190/extracted/
```

写 `game_version.txt` 选择版本（本机是 `190`）：

```sh
echo 190 > game_version.txt
```

### 3.3 生成并放置游戏代码

```sh
apple/macos/build_gamelib.sh v190/extracted/exefs
cp build/macos/botwgame.dylib build/macos/botwgame.dylib.id v190/extracted/
```

生成约 450 个 main chunk + 160 个 sdk chunk；第一次编译要一段时间。以后只改运行时不需要重新生成游戏代码。

完成后用 `tools/run_macos_game.sh --check` 自检，再运行。

## 4. 打包后的 `.app` 与开发版的数据目录区别

- `build/mac15/botwrecomp`：从仓库根目录运行时，仓库本身就是数据根（有 `extracted/` 或 `v190/`），所以本指南直接用它。
- `build/BOTW Recomp.app`：双击/`open` 时工作目录不是仓库，默认数据根是
  `~/Library/Application Support/com.mamcjr.botwrecompandroid`。要用 `.app` 跑，把 `game_version.txt` 和 `v190/` 复制到那里，或设置：

```sh
LARECOMP_DATA_ROOT="$HOME/Library/Application Support/com.mamcjr.botwrecompandroid" \
  open "build/BOTW Recomp.app"
```

## 5. 常见问题

| 现象 | 原因 / 处理 |
|---|---|
| `Game data missing` | `v190/extracted` 下没有 `romfs.bin`、`romfs.link` 或它们指向的目录；用 `--check` 看 |
| `Wrong game version` | ExeFS 的 `main` 版本与 `game_version.txt` 不一致；1.9.0 用 `190` |
| `was built for another version` | `botwgame.dylib.id` 与 app 的 `GAMELIB_ID` 不一致；重新 `apple/macos/build_gamelib.sh` 并复制 `.id` |
| 启动器显示 `The game code needs building` | `v190/extracted/botwgame.dylib(.id)` 缺失或 id 不匹配 |
| 启动后黑屏几秒 | 开场/着色器编译/加载中；用 `--shot` 抓后段帧，或看 `v190/botwrecomp.log` |
| 帧率低 / 想更高画质 | 见 §2.1 的实测表：固定 1.25x 在 M4 上只有 45–52 fps；用 `resolution = dynamic` 守 60，或 `1x` + 关闭 SMAA 锁满帧 |
| 修改了 `runtime/nvn/metal/*` | 只需 `make app`，不必重新生成游戏代码 |

## 6. 当前验证边界

已验证：v1.9.0 启动、开场/复苏神庙、读档、拿希卡之石、第二台座、走出神庙进入大高原主世界；
主世界渲染与音频；暂停菜单 System → Save 写主世界存档、同局 Load 读回；双实例 Co-op 的基础连接、
`Dm_CoopLinkE`/护甲/希卡之石/碰撞/小地图箭头，以及移动/跳跃 AS 同步（跳跃键是 **X**）。

仍未完成：**阴影块状伪影根因**（当前用 `LARECOMP_NO_SHADOW=1` 绕过，36×20/640×360/64×64 linear 隔离均为负）；
装备切换/受伤/复活（当前存档缺少第二套装备与敌人/可控落差）；**30+ 分钟**双实例稳定性（宿主约 10 分钟会关闭
隐藏窗口，需要更长会话或专用环境）；`smoke_macos_app.py`、全过场/手柄、M2b-2/M2c、Android 回归。

本轮已清理临时调试代码（`LARECOMP_DUMP_ACTORS`、`LARECOMP_AUTO_WALK`、`LARECOMP_LOG_COOPSTATE`、
`LARECOMP_LOG_MEAS`、`LARECOMP_LOG_CAM`、`LARECOMP_LOG_TEX*`、`LARECOMP_LOG_LM` 等）；保留
`LARECOMP_NO_SHADOW=1` 作为阴影绕过开关。

测试时请始终带 `--timeout`：开场/读档/着色器编译可能很慢，卡住时脚本会在指定秒数后结束游戏。`LARECOMP_INPUT`
里的 `frame:shot:name` 写到 **`v190/build/name.png`**（游戏工作目录是 `v190/`）；`LARECOMP_WINDOW_SHOT` + 
`LARECOMP_SHOT_PATH` 可用绝对路径并配合 `LARECOMP_EXIT_AFTER_SHOT=1` 抓一帧后退出。
