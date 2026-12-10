# OverDeck

> 一屏监工多个 AI agent 的 macOS 菜单栏工具。前身 WindowTiler；v2.0 精简为四个核心动作。

macOS 本地自用 + 开源（MIT）。不占 Dock、不联网、只要辅助功能一个权限。
终端 agent 有 tmux，桌面 agent 有 OverDeck。

环境要求：macOS 13+，编译只需 Command Line Tools，无需完整 Xcode。

## 下载安装（DMG）

从 [Releases](../../releases) 下载 `OverDeck-x.x.dmg`，打开后把 OverDeck 拖进 Applications。

> **首次打开**：本地自签证书签名、未经 Apple 公证，直接双击会被 Gatekeeper 拦。
> 请**右键 → 打开**，或执行：
> ```bash
> xattr -dr com.apple.quarantine /Applications/OverDeck.app
> ```

> **注意**：使用私有 API `_AXUIElementGetWindow`，无法上架 Mac App Store；开源分发供学习/自用。

## 四个核心动作

### 1. ⌃G —— 一键网格排列

菜单「管理的应用」勾选你的 agent 客户端（按 bundle id 持久化，勾选顺序 = 格子顺序），
按 **⌃G** 把它们的主窗口排进鼠标所在屏幕的可用区域（避开菜单栏和 Dock）。

- 网格规格随窗口数：1→全屏；2→左右；3-4→2x2；5-6→3x2；7-9→3x3；更多按 4 列扩展。
- 格间距/外边距 8px；只设位置尺寸**不抢焦点**；最小化的先自动恢复。
- **自动补位**：已勾选应用新启动 → 约 1s 后自动排进现有布局。

### 2. ⌃1~9 —— 放大 / 缩回对应格子

按 **⌃N**（Control+数字）→ 前置并放大第 N 格窗口占满屏幕；**再按同一数字缩回格子原位**；
按别的数字 → 旧的缩回、新的放大。

- Carbon 系统级热键，任何时候任何 App 前台都生效。
- 键位避开系统占用：⌘数字归切标签、⌥数字归特殊字符；⌃⌥ 仅 VoiceOver 使用（不开旁白即无冲突）。

### 3. ⌃` —— 全部前置

切去聊天/浏览器干活后格子组被盖住——按 **⌃`**（Control + 数字1左边的反引号键）整组窗口一起抬回最前面。
只抬层级不改布局；放大中的先缩回、最小化的先恢复。

### 4. 双击 ⌥ + 槽号 —— 编号剪切板槽位（固定 10 个）

连续复制多段、稍后逐条粘贴的「搬运」工作流：

- **存**：选中内容后**双击 ⌥**（0.4s 内连按两次）→ 状态栏提示「存入哪个槽？」→
  **0.6s 内按数字 N**（0=10 号槽）→ 自动复制并**覆盖存入 N 号槽**。
  数字被工具拦截不会进输入框；按其他键或超时则取消。同槽再存 = 覆盖。
- **取**：**⌃⌥1~9、⌃⌥0**（0=10 号槽）→ 槽内容直接粘贴到当前光标处。
  存取同一套槽号；取槽不用裸 ⌥数字（那是系统特殊字符输入 ⌥1=¡ ⌥2=™，不抢占）。
- 菜单「剪切板槽位」可查看各槽预览、点击粘贴、一键清空。
- 仅内存存储，重启清空。密码框等拒绝合成事件的位置贴不进属系统限制。

### 5. Touch Bar agent 状态监测

勾选应用后自动持续监测各 agent 的运行状态，在 **Touch Bar** 上每个 agent 一张卡片：
**序号 + 应用图标 + 名称 + 状态文字**，正在跑的卡片黄色描边高亮。序号对应 ⌃1~9 直达键。
系统模态呈现，切到任何 App 都常驻显示。

默认判定方式是 **CPU 启发式**（零新权限）：每 1.5s 采样各进程 CPU 时间增量，
核占用 >12% 判「正在跑」，连续 2 次低采样才判「空闲」（防抖，避免生成中的短暂停顿误报）。
卡片右侧显示暗色单字：**跑** / **闲** / **退出**。
这是启发式——渲染动画/索引也吃 CPU，可能误判；但「停下来等我了」这个信号较可靠。

**OpenCode 原生信号（可选，默认关）**：菜单勾选「OpenCode 原生信号」后，OpenCode 卡片
改用本机后台服务的真实事件判态，右侧显示彩色状态词：
🟡 **跑** / 🟢 **闲** / 🟠 **等授权** / 🔵 **完成**（闪现 5s）/ 🔴 **失败**（闪现 5s）/ ⚪ **未知**（信号断开）/ ⚪ **无服务**。
其余应用不受影响，仍用 CPU 估算——暗色单字 = CPU 估算、彩色词 = 原生信号，来源一眼可分。
实现：从 `~/.local/state/opencode/service.json` 自动发现服务并鉴权（无需配置），
订阅 `/api/event` 事件流 + `/api/session/active` 快照；断线标「未知」，重连重读快照恢复，
挂起的授权请求通过 permission 端点恢复。会话数据不出本机。

菜单「Touch Bar 状态显示」可开关（默认开）。**无 Touch Bar 的机器此功能无效果**，其他功能不受影响。

> Touch Bar 实现说明：macOS 26 上 Control Strip 私有注入已失效，常规 `NSApp.touchBar`
> 只在 App 前台显示；本工具走私有类方法 `presentSystemModalTouchBar:systemTrayItemIdentifier:`
> 系统模态呈现，实现常驻显示（Pock/MTMR 同款路径）。无 Touch Bar 的机器该 selector 不响应，静默跳过。

## 快捷键总表

| 键 | 功能 |
| --- | --- |
| **⌃G** | 一键网格排列 |
| **⌃1~9** | 放大第 N 格 / 再按缩回 |
| **⌃`** | 整组窗口抬到最前 |
| **双击 ⌥ + N** | 选中内容存入 N 号剪切板槽（0=10） |
| **⌃⌥1~9, 0** | 粘贴第 1~10 槽到光标处 |

按键热键走 Carbon 系统级注册，任何 App 前台都生效；双击 ⌥ + 槽号由可拦截 tap 检测（槽号数字不进输入框）。
避开 ⌘数字（切标签）、⌥数字（特殊字符）、⌃F（光标右移）、⌘⌘（IDE/听写占用）。

菜单：品牌头 → 排列/前置 → 管理的应用/剪切板槽位/Touch Bar 状态显示 → 权限状态 → 退出。

## 权限（仅辅助功能）

1. 首次启动弹系统授权引导；没弹就点菜单「⚠️ 需要辅助功能权限」。
2. 系统设置 → 隐私与安全性 → 辅助功能 里允许 **OverDeck**（没有就 `+` 手动添加）。
3. 授权后无需重启：每 2 秒轮询，拿到权限自动开始工作。

> 签名稳定性：`build.sh` 调用 `scripts/setup-signing.sh` 创建本地自签证书
> （沿用历史身份名 WindowTiler Local Signer，保持 TCC 授权不丢）。重编译不掉授权。
> 授权异常时 `tccutil reset Accessibility com.local.overdeck` 后重新授权。
> 旧 `com.local.windowtiler` 的勾选应用设置首次启动自动迁移。

## 编译与运行

```bash
bash build.sh                 # 编译 + 生成 .app + 签名，产物 build/OverDeck.app
open build/OverDeck.app

bash scripts/make-dmg.sh      # 编译 + 打包 DMG，产物 build/OverDeck-<版本>.dmg
```

- 纯 `swiftc -O` 编译，无 Xcode 工程、无第三方依赖。
- 他人机器没有本地证书时自动回退 ad-hoc 签名；`OVERDECK_SIGN_IDENTITY` 可指定自己的签名身份。
- 退出：菜单 → 退出 OverDeck。

## 开机自启

系统设置 → 通用 → 登录项与扩展 → 登录时打开，`+` 选择 `build/OverDeck.app`。

## 已知限制

- 全屏 Space 窗口不受 AX 控制（系统限制）。
- 部分 Electron/自绘标题栏应用 AX size 不可写，会被跳过。
- 个别 App 有最小窗口尺寸限制，小格子可能贴不到目标尺寸。
- 双击 ⌥ 存槽依赖合成 ⌘C：无选中内容时不存（状态栏提示）；
  个别拒绝合成键盘事件的 App（密码框等）存/贴可能失效。
- agent 状态默认是 CPU 启发式推断，会有误判；OpenCode 可开原生信号（真实事件，需桌面版后台服务在运行）。
- Touch Bar 常驻依赖私有类方法，未来 macOS 版本可能失效；无 Touch Bar 的机型该功能不可用。
- 使用私有 API `_AXUIElementGetWindow` 与 Touch Bar 私有呈现（本地自用，不上架，无沙盒）。

## 代码结构

```
Sources/
  main.swift              入口
  AppDelegate.swift       菜单栏 UI、权限联动、双击⌥+槽号检测（可拦截 tap）
  Permissions.swift       辅助功能权限引导 + 轮询
  WindowAX.swift          AX 封装 + 坐标系换算 + 窗口身份
  GridTiler.swift         网格几何 + 一键排列 + 全部前置 + 数字直达
  ZoomManager.swift       放大/缩回状态（缩回目标 = 格子原位）
  HotKeys.swift           系统级热键（Carbon）：⌃1~9 / ⌃G / ⌃` / ⌃⌥数字
  ClipboardSlots.swift    编号剪切板槽位：固定 10 槽 + 合成 ⌘C/⌘V
  Frontmost.swift         activate + frame 就绪等待时序
  ManagedApps.swift       管理的应用勾选（勾选顺序持久化）
  AgentActivity.swift     agent CPU 采样 → 忙/闲/退出状态判定
  AgentStatusDisplay.swift Touch Bar 状态卡片（系统模态常驻呈现）
  AppState.swift          网格格子映射 + 开关 + 旧设置迁移
  Trace.swift             性能打点（OVERDECK_TRACE=1 开启）
Tests/
  main.swift              单测：网格几何 + 槽位语义 + 放大缩回
build.sh                  一键编译
scripts/
  setup-signing.sh        本地签名证书（幂等）
  make-dmg.sh             DMG 打包
assets/
  AppIcon.png             应用图标源图
  glyph-source.png        图标 glyph 源素材
```

### 跑单测

```bash
SDK=$(xcrun --show-sdk-path)
awk 'FNR==1{print ""} {print}' Tests/main.swift \
  $(ls Sources/*.swift | grep -v 'Sources/main.swift') > /tmp/overdeck-tests.swift
swift -sdk "$SDK" /tmp/overdeck-tests.swift
```

## License

MIT
