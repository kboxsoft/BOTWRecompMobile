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
| 帧率只有 7–30 fps | 当前 Metal 后端的 feedback 快照拷贝偏多，仍在优化；不是素材问题 |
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
