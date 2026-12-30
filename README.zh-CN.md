<p align="center">
  <img src="docs/banner.png" alt="Mirrorcord：在 Mac 的窗口里实时显示你的 iPhone" width="100%">
</p>

<p align="center">
  <a href="https://github.com/az-13/mirrorcord/releases/latest"><img alt="下载最新版本" src="https://img.shields.io/github/v/release/az-13/mirrorcord?label=download&color=1DB8C8"></a>
  <img alt="macOS 13+" src="https://img.shields.io/badge/macOS-13%2B-1DB8C8">
  <img alt="支持 Intel 和 Apple 芯片" src="https://img.shields.io/badge/Intel%20%2B%20Apple%20silicon-supported-4B55D6">
  <img alt="不需要 T2 芯片" src="https://img.shields.io/badge/T2%20chip-not%20needed-1DB8C8">
  <img alt="Swift 5.9" src="https://img.shields.io/badge/Swift-5.9-F05138">
  <a href="LICENSE"><img alt="MIT 许可证" src="https://img.shields.io/badge/license-MIT-4B55D6"></a>
  <a href="https://github.com/jaywcjlove/awesome-mac"><img alt="已收录于 Awesome Mac" src="https://awesome.re/mentioned-badge.svg"></a>
</p>

<p align="center"><a href="README.md">English</a> · <b>简体中文</b></p>

# Mirrorcord：免费开源的 Mac 端 iPhone 投屏和控制工具

<p align="center"><b>Apple「iPhone 镜像」（iPhone Mirroring）的开源替代品，给用不了它的 Mac 用。</b><br>
通过 USB 线或 Wi-Fi，在 Mac 上查看并控制你的 iPhone：点击就是轻点，拖动就是滑动，键盘直接打字。<br>
可以把它理解成 iPhone 版的 <a href="https://github.com/Genymobile/scrcpy">scrcpy</a>。免费，不用越狱，不用登录账号。</p>

<p align="center"><a href="https://github.com/az-13/mirrorcord/releases/latest"><b>⬇️ 下载 Mac 版 Mirrorcord</b></a>（通用版，macOS 13 或更高版本）<br>
试用过了？<a href="https://github.com/az-13/mirrorcord/discussions/1">告诉我在你的 iPhone 和 Mac 上效果如何</a>（中文、英文都可以）。<br>
觉得有用？在 GitHub 上点个 ⭐ Star，能帮更多人找到它。</p>

<p align="center"><sub>本文是英文 README 的翻译，如有出入，以<a href="README.md">英文版</a>为准。</sub></p>

<p align="center">
  <img src="docs/hero.png" alt="三个 Mirrorcord 窗口在镜像 iPhone：秒表、计算器，以及 Mirrorcord 网站" width="100%">
</p>

<p align="center"><sub>真实截图：iPhone SE（第二代，iOS 27），由一台 Early 2015 MacBook Pro 控制。
截图里显示的是 iOS 的 9:41 演示状态栏，而不是真实的时间和电量。</sub></p>

<p align="center">
  <img src="docs/demo.gif" alt="Mirrorcord 演示：在 Mac 上点击 iPhone 计算器的按键，算出 355 ÷ 113" width="375">
</p>

<p align="center"><sub>在 Mac 上点击 iPhone 的计算器。鼠标指针移动时，底部的按钮会出现；在 App 里，指针停下 2 秒后它们会隐藏。</sub></p>

## 功能

- 📱 **实时画面**：通过 USB 或 Wi-Fi，最高每秒 60 帧，画面到达 Mac 后约 12 毫秒就显示出来
- 📶 **用线还是用 Wi-Fi，由你选**：每次打开 Mirrorcord 都会问你。Wi-Fi 需要 iOS 27 或更高版本，还要先插一次线，
  让 Mac 和 iPhone 互相认识（[详情](#wi-fi)）
- 🖱️ **完整控制**：点击 = 轻点，拖动 = 滑动，支持触控板双指滑动、双指捏合缩放，右键或按住 = 长按
- ⌨️ **直接打字**到 iPhone，包括带重音的字母和表情；⌘V 可以把 Mac 剪贴板里的文字直接粘贴过去
- 🔘 **按键**：主屏幕和 App 切换器在窗口里；音量、锁屏、聚焦搜索和控制中心在菜单栏里，也可以用快捷键
- 🕘 **真实的时间和电量**：iOS 在每次 USB 采集时都显示 9:41 和满格电量。Mirrorcord 用 iOS 自己的样式
  把手机真实的时间和电量画回去
- 🔊 **iPhone 的声音在 Mac 上播放**（用线连接时），可以一键静音
- ⚡ **两种控制引擎**：内置的 Native 引擎（快，什么都不用装）或 Python 引擎（pymobiledevice3）。
  在欢迎界面或 Device > Control Engine 菜单里选择
- 📸 **其他**：截图保存到桌面、窗口置顶、跟随手机旋转、内置延迟测量
- 📲 **iPad 也能用**：触控、App 切换器，以及真实的时间和电量，已在 iPad Pro 11 英寸上用线测试过。
  Wi-Fi（需要 iPadOS 27 或更高版本）还没有在真正的 iPad 上确认
- 💻 **在「iPhone 镜像」用不了的地方也能用**：macOS 13 Ventura 或更高版本，没有 T2 芯片的 Intel Mac，
  OpenCore Legacy Patcher 机器
- 🔓 **不用越狱，没有破解任何东西**：画面来自 iPhone 自带的屏幕采集信号（QuickTime 用的那个），
  控制用的是 Xcode 也在用的开发者输入服务

## 为什么做这个

Apple 的「iPhone 镜像」需要 [macOS Sequoia 15 或更高版本，**而且**是 Apple 芯片的 Mac 或带 Apple T2
安全芯片的 Mac](https://support.apple.com/zh-cn/120421)。T2 负责让 Mac 和 iPhone 互相信任的安全验证，
没有 T2 的 Mac 不可能靠软件加一块上去。

这就把所有没有 T2 的 Intel Mac 排除在外了，包括很多靠
[OpenCore Legacy Patcher](https://github.com/dortania/OpenCore-Legacy-Patcher)（OCLP）升级系统的老款 Mac。
OCLP 能给它们装上新版 macOS，但它自己的文档也写着：打过补丁的 Mac 没有 T2，所以用不了「iPhone 镜像」。
我在一台装了补丁版 macOS 的 Early 2015 MacBook Pro 上正好碰到了这堵墙，于是自己做了一个。

| | Apple「iPhone 镜像」 | Mirrorcord |
|---|---|---|
| Mac | Apple 芯片，或带 T2 芯片的 Intel Mac | 任何能运行 macOS 13 或更高版本的 Mac，Intel 或 Apple 芯片都可以，包括 OCLP 机器 |
| macOS | Sequoia 15 或更高版本 | 13 Ventura 或更高版本 |
| iPhone | iOS 18 或更高版本，同一个 Apple 账户 | 控制需要 iOS 17.4 或更高版本，Wi-Fi 需要 iOS 27 或更高版本（更早的版本不会这样发送屏幕画面）。用线看画面时，用的是和 QuickTime Player 相同的信号。 |
| 连接方式 | 无线 | USB 线或 Wi-Fi（Wi-Fi 需要先插一次线） |
| iPhone 设置 | 登录同一个 Apple 账户 | 信任这台 Mac。控制和 Wi-Fi 需要打开开发者模式 |
| 声音在 Mac 上播放 | 可以 | 用线连接时可以 |

公平地说，Apple 的版本做得很精致，不用任何设置，也完全不用线。Mirrorcord 是个小小的独立项目，
Wi-Fi 要先插一次线才能用，但它能在 Apple 放弃的那些 Mac 上运行。

Mirrorcord 在 1.1 版之前叫 Pocketpane。

Mirrorcord 与 Apple 没有任何关联，也未获得 Apple 认可。iPhone、Mac 和 iPhone Mirroring（iPhone 镜像）是
Apple Inc. 的商标。Mirrorcord 不包含任何 Apple 的代码，也不需要越狱。

目标平台：Intel 或 Apple 芯片上的 macOS 13 Ventura 或更高版本，使用 Xcode 15.2 / Swift 5.9 构建。

## 状态（Early 2015 MacBook Pro，Intel i5，通过 OpenCore Legacy Patcher 运行 macOS 13.7.8，Xcode 15.2，iPhone SE 第二代，iOS 27.0，2026 年 12 月 29 日按 2.0.2 更新）

| 功能 | 状态 |
|---|---|
| 在窗口中显示 iPhone 实时画面（USB） | **可用。** 选择用线后 4–9 秒出画面，750×1334，约每秒 60 帧。 |
| 通过 Wi-Fi 显示 iPhone 实时画面（2.0） | **可用**（2026 年 12 月 15 日）。选择 Wi-Fi 后 2–3 秒出画面，750×1334，每秒 55–60 帧，没有丢帧，硬件解码，窗口在前台时约占 9% 的 CPU。 |
| 点击 / 拖动 / 触控板 / 按键 -> iPhone | 两种引擎都**可用**（见“控制是怎么实现的”）。在 App 里，Native（默认）在出画面后 0.3 秒就绪，Python 要 6 秒。Native 不用任何设置。通过 Wi-Fi 也能控制，始终使用 Native。 |
| 欢迎界面：用线还是 Wi-Fi、选择引擎 | **可用。** 第一次启动时显示。每次打开 Mirrorcord 都会重新问用线还是 Wi-Fi；引擎随时可以在 Device > Control Engine 里切换。 |
| Wi-Fi 首次设置（先插一次线，再点 Turn On Wi-Fi） | 已实现。从 2.0.2 起，插着线时窗口会一步步带你完成：信任、开发者模式、**Turn On Wi-Fi**。如果 iPhone 的 iOS 版本太旧，也会告诉你。用模拟的 iPhone 测试过，还没有用从没插到这台 Mac 上过的 iPhone 测试过。 |
| 触控板双指捏合缩放 | 已实现，Native 引擎。 |
| 打字 | 英文字母、数字和符号可以直接打。从 2.0.2 起，在 Mac 上打的带重音的字母（先按 ⌥E 再按 E 得到 é）、Mac 的大写锁定，以及从 Edit > Emoji & Symbols 选的表情也都正确；⌘V 会把任何文字直接粘贴到文本框里。中文：先在 Mac 上拷贝，再按 ⌘V。Python 引擎也恢复了打字（2.0.0 和 2.0.1 里有 bug）。2.0.2 的这些改动目前只用模拟的 iPhone 测试过。 |
| 把 Apple 的开发者工具加载到 iPhone（第一次，或 iOS 更新后） | 已内置在 App 里。每一步都有时间限制，失败时 Mirrorcord 会自动再试一次。从 2.0.2 起，用线并使用 Native 引擎时，它会告诉你还在加载，失败时也会说明原因。在手机上测试到了 Apple 签名这一步；最后的加载目前只用 Python 引擎和模拟的 iPhone 测试过。 |
| iPhone 的声音在 Mac 上播放、静音 | 可用 |
| 旋转、窗口置顶、截图到桌面 | 已实现。**横屏**下的触控在 iPad Pro 11 英寸上可用（两个方向都测试过），还没有在 iPhone 上测试过。 |
| iPad | 触控、窗口形状、App 切换器，以及真实的时间、日期和电量，在 iPad Pro 11 英寸（iPadOS 26.7.5）上用线时**可用**。从 2.0.2 起，旋转 iPad 和从顶部边缘滑动也**可用**。Wi-Fi（需要 iPadOS 27 或更高版本）还没有在 iPad 上测试过。 |
| 签名 | 使用自己的自签名证书（不含任何个人姓名），没有经过 Apple 公证。从 1.2.2 起，更新后 macOS 会保留摄像头和麦克风权限。第一次怎么打开见“安装”。 |

我自己只用上面那部 iPhone 和那台 Mac 测试。其他人反馈能用的有：iPhone 15 Pro Max（用线、Wi-Fi 和控制）、
iPhone 14 Pro Max（画面和控制）、iPhone 15（画面和声音）以及 iPad Pro 11 英寸。他们的 Mac 运行 macOS 14 或 26，
其中有些是黑苹果。如果你试用了，请[告诉我效果如何](https://github.com/az-13/mirrorcord/discussions/1)，不管能不能用。

## 安装

1. 从[最新版本](https://github.com/az-13/mirrorcord/releases/latest)下载 **Mirrorcord .dmg** 文件，
   打开它，把 **Mirrorcord** 拖进 **“应用程序”**。
2. 这个 App 没有经过 Apple 公证，所以 macOS 会拦住第一次打开。无论哪个版本（13、14、15 或更高），先打开一次
   Mirrorcord。macOS 提示无法打开时，关掉这个提示（不要选“移到废纸篓”）。然后打开
   “系统设置” > “隐私与安全性”，往下滚动，点 **“仍要打开”** 并确认。只需要做一次。
   - 在 macOS 13 和 14 上有时可以走捷径：在“应用程序”里右键点 Mirrorcord，选 **“打开”**。
3. 用线时，画面马上就能用：它是 iPhone 自带的录屏信号，手机上不需要任何额外设置。Wi-Fi 见 [Wi-Fi](#wi-fi)。
4. 第一次启动时，一个简短的欢迎界面会问你用线还是用 Wi-Fi 连接，并让你选控制引擎。
   两种方式都要先插线；如果选 Wi-Fi，Mirrorcord 会一步步带你设置。保持
   **Native**（推荐）就好：什么都不用装，不用终端，不用 Python。控制需要打开 iPhone 的
   **开发者模式**，因为它用到的输入服务属于 Apple 的开发者磁盘镜像，而 iPhone 只有在开发者模式打开时
   才会加载这个镜像。如果没打开，Mirrorcord 会让这个开关显示出来，并告诉你在哪里打开。控制需要 iOS 17.4 或更高版本。

想自己编译？见“编译”。

## 使用

每次打开时，Mirrorcord 都会问你用线还是用 Wi-Fi（**Cable or Wi-Fi?**），并预先选好你上次的选择，按 Return 键
就行。随时可以在 Device > Connect With Cable / Connect Over Wi-Fi 里切换。

**用线连接：**

1. 第一次打开时，欢迎界面会显示这些步骤，macOS 也会请求 **摄像头** 和 **麦克风** 权限，点“好”。
   macOS 把通过 USB 连接的 iPhone 的屏幕当作摄像头，把它的声音当作麦克风。不会录制任何东西，也不会发送到任何地方。
2. 用 USB 线连接 iPhone，解锁，如果提示就点 **“信任”**。
3. 几秒后就会出现画面。只看画面不需要任何设置。

**通过 Wi-Fi：** 完成 [Wi-Fi](#wi-fi) 里的一次性设置后，让 iPhone 保持解锁，并和 Mac 连在同一个 Wi-Fi 网络上。
2–3 秒后就会出现画面。

**控制：** 默认就是打开的。Mirrorcord 显示 **Control ready** 后，就可以点击、滑动和打字了。
Device > Control iPhone（⌘K）可以关闭或重新打开控制。第一次使用时、iOS 更新后，以及在 iOS 17–26 上
每次重启 iPhone 后，Mirrorcord 需要把 Apple 的开发者工具加载到手机上，会多等几秒（下载 17 MB，通常只有第一次需要）。

<img src="docs/window.png" alt="Mirrorcord 窗口：iPhone 计算器和底部的按钮条，有主屏幕、App 切换器和 iPhone Size" width="300" align="right">

操作方式：

- **点击** = 轻点。**按住**鼠标 = 长按。**右键** = 长按。
- **拖动** = 滑动，跟随鼠标实时移动。
- **触控板双指** = 滑动，实时，方向和手指移动方向一致。比如在主屏幕上双指往下滑会打开搜索。
  这不受 Mac“自然滚动”设置的影响。鼠标滚轮则和其他 Mac App 一样，遵循这个设置。
- 触控板上**双指捏合** = 在 iPhone 上捏合，以鼠标指针为中心，照片和地图都能缩放。两个手指连按两下 =
  在 iPhone 上连按两下。（Native 引擎。）
- **打字**：先在 iPhone 上点一下文本框，再打字。⌘V 会把 Mac 剪贴板里的文字直接粘贴过去，任何语言都可以。
  中文请先在 Mac 上拷贝，再按 ⌘V。文字会经过 iPhone 的剪贴板，替换里面原来的内容；带重音的字母、表情和用
  Option 键打的符号也一样。打字时，iPhone 会显示屏幕正在被共享，
  它的摄像头和麦克风会暂停（iOS 的键盘需要一个屏幕流）。最后一次按键 20 秒后，或者退出时，Mirrorcord 会结束它。
- **移动窗口**：拖动窗口的顶部边缘。用 iPad 时，顶部边缘属于 iPad 的画面（用来拉出通知中心和控制中心），
  所以请拖动红黄绿按钮周围，或者底部的按钮条。
- **Window > Show Clicks** 会在你点击的位置画一个圆圈。默认关闭。
- **Device > Show Latency…** 显示测量到的延迟。

把鼠标指针移到画面上，底部会出现按钮条：主屏幕、App 切换器和 iPhone Size（让画面和你手里的手机一样大）。
指针停下 2 秒后它会隐藏；View > Always Show Toolbar 可以让它一直显示。其他功能都在菜单栏里：音量、锁屏、声音、
用线还是 Wi-Fi 在 **Device** 菜单，截图在 **File** 菜单，窗口置顶在 **Window** 菜单。

只有控制还不能用的时候，按钮条里才会多出一个手形按钮。把指针停在上面可以看到原因：

- 灰色：控制已关闭，点这只手可以打开
- 橙色：正在等待手机，或者出了问题、Mirrorcord 正在重试
- 黄色：正在连接
- 红色：无法控制，比如 iPhone 的 iOS 低于 17.4

<br clear="right">

快捷键：主屏幕 ⌘1 · App 切换器 ⌘2 · 聚焦搜索 ⌘3 · 控制中心 ⌘4 · 缩放 ⌘+ / ⌘- · 实际大小 ⌘0 ·
iPhone Size ⌘9 · 音量 ⌘↑ / ⌘↓ · 锁屏 ⌘L · 截图 ⌘S · 粘贴到 iPhone ⌘V · 控制开关 ⌘K ·
重新连接 ⌘R · 置顶 ⌥⌘T。

**更新和反馈。** Mirrorcord 每天去 GitHub 检查一次有没有新版本，下载任何东西之前都会先问你
（Mirrorcord > Check for Updates… 可以立刻检查）。它只读取公开的版本列表：GitHub 能看到 Mirrorcord 的版本号，
以及和任何网页请求一样能看到你的 IP 地址，看不到你的 Mac 或 iPhone 的任何信息。关闭每日检查：
`defaults write io.github.az-13.Mirrorcord checkForUpdates -bool NO`。**Help > Send Feedback…** 会打开
[“效果如何？”](https://github.com/az-13/mirrorcord/discussions/1)讨论帖，**Help > Report a Problem…** 会打开
问题反馈表单。

**时间和电量。** 只要屏幕通过 USB 被采集（QuickTime Player 也一样），iOS 就会显示一个整洁的“演示”状态栏：
9:41、满格电量。Mac 上没有办法关掉它，所以 Mirrorcord 把它盖掉：通过 USB 读取手机真实的时钟和电量
（和访达用的是同一个配对连接，不需要开发者模式），在每一帧显示之前重新画上去，字重和电池形状都照着
它替换掉的那个 9:41 来。大约占用一个 CPU 核心的 5%，不增加延迟。信号和 Wi-Fi 仍然是满格：iPhone 不会通过
USB 提供这些信息。锁定屏幕和通知中心的大时钟通过 USB 时仍然显示 iOS 的 9:41 和 1 月 9 日：它直接叠在墙纸上，
字体和颜色由你选择，所以没办法干净地重画。Window > Show Real Time and Battery 可以把状态栏切换回 iOS 的 9:41。有些 iPhone 不会告诉 Mac
自己用的是不是 24 小时制；电池百分比有没有打开，则所有 iPhone 都不会告诉 Mac。这两项可以在
Window > iPhone Status Bar 里设置。
在 iPad 上，Mirrorcord 还会把日期画回去；如果时间或日期不对，可以在 Window > iPad Status Bar 里设置。通过 Wi-Fi 时，iPhone 自己
就会发送真实的状态栏，包括信号，所以时间和电量不需要重画。在带主屏幕按钮的 iPhone 上，Mirrorcord 只会去掉
iOS 在共享屏幕时显示的蓝紫色横条。

限制：

- iPhone 必须保持**解锁**。Mirrorcord 可以锁屏，但永远不会输入你的密码。
- 安全界面（输入密码、Apple Pay、部分银行或密码输入框）可能会忽略远程的触控或输入。这是 iOS 在保护你。
- 控制需要一直开着开发者模式（“设置” > “隐私与安全性” > “开发者模式”）。用线时只看画面不需要它；
  Wi-Fi 连画面也需要它。控制需要 iOS 17.4 或更高版本，Wi-Fi 需要 iOS 27 或更高版本。
- 通过 Wi-Fi 时，iPhone 和 Mac 必须在同一个网络上，iPhone 也会显示屏幕正在被共享。iPhone 的声音只能走线。

## 延迟（2026 年 12 月 6 日在上面的设备上测量）

| 环节 | 时间 |
|---|---|
| 你的点击到达 iPhone | 2–8 毫秒 |
| 松开点击 -> iPhone 变化后的画面到达 Mirrorcord | 中位数约 125 毫秒（12 次点击；85–200 毫秒，偶尔达到 450 毫秒） |
| Mirrorcord 收到一帧 -> 显示在 Mac 屏幕上 | 中位数约 12 毫秒，一次屏幕刷新（通过观察屏幕测量） |
| 每帧到达 Mac 时的“年龄”，按信号自带的时间戳 | 10–60 毫秒，每秒 30–60 帧 |

所以几乎所有延迟都在 iPhone 那一侧：App 响应轻点并开始动画，然后是 iOS 自己的录屏信号
（和 QuickTime Player 用的是同一个）。Mac 只增加大约一次屏幕刷新的时间。检查过的项目：

- **绘制：** Mirrorcord 每收到一帧就立刻自己画出来（`AVSampleBufferDisplayLayer`，“立即显示”），
  从收到到上屏约 12 毫秒。旧的预览层方式仍然保留，CPU 占用差不多（这台 Mac 上 13–15%）：
  `defaults write io.github.az-13.Mirrorcord directDisplay -bool NO` 可以实时切换过去，
  `defaults delete io.github.az-13.Mirrorcord directDisplay` 切换回来。
- **帧率：** 这个信号没有帧率设置。屏幕有变化时最高约每秒 60 帧。
- **声音：** 开不开 iPhone 声音，画面延迟都一样。静音会把整条声音通路关掉。
- **计时方式：** 从你**松开**点击开始计时，因为大多数 iPhone 按钮在松开时才响应。只有画面中明显的一块发生变化
  才算，视频压缩带来的轻微闪动不算。Device > Show Latency… 可以看到数字。
- 之前有一次从按下按钮开始计时、用更简单的变化检测，中位数约 165 毫秒。

**通过 Wi-Fi**（2026 年 12 月，同一台 Mac 和同一部 iPhone），画面是另一个串流，也就是 Xcode 用的那个：
松开点击 -> Mac 上的画面发生变化，在测量的几次轻点里是 30–70 毫秒。暂停 Mac 的 AirDrop 无线接口后
（见 [Wi-Fi](#wi-fi)），每帧在 iPhone 采集后约 42 毫秒到达 Mac（中位数；最慢的 5% 是 50 毫秒），没有卡顿。
不暂停的话，中位数约 53 毫秒，但大约每秒有两次某一帧会迟到：最慢的 5% 要 250–300 毫秒，最长约 575 毫秒。

## Wi-Fi

2.0 版新增，iPhone 需要 **iOS 27 或更高版本**。Mirrorcord 问你的时候选 **Wi-Fi**，它就会通过你的网络显示并控制 iPhone，不用线。

**一次性设置：**

1. 选 **Wi-Fi**，或者选择 Device > Connect Over Wi-Fi。用 USB 线把 iPhone 连到 Mac，解锁，如果提示就点
   **“信任”**。这和访达用的是同一个配对；之后 Mirrorcord 要靠它通过 Wi-Fi 认出这部 iPhone。
2. 在 iPhone 上打开**开发者模式**。如果没打开，Mirrorcord 会告诉你怎么做。iPhone 会重启；重启后解锁，点 **“打开”**。
3. 线先别拔。如果 Mirrorcord 显示 **Turn On Wi-Fi**，点它。这会打开
   iPhone 的“接入 Wi-Fi 时显示此 iPhone”（Show this iPhone when on Wi-Fi）设置，和访达里的是同一个开关。
   只有你点了，Mirrorcord 才会改它。
4. 拔掉线。之后只要 iPhone 解锁，并且和 Mac 在同一个 Wi-Fi 网络上，它就会出现。插上线充电也没关系：
   在你选择用线之前，Mirrorcord 会一直用 Wi-Fi。

<p align="center">
  <img src="docs/setup.gif" alt="两段并排的 Mirrorcord 录屏：在 iPhone 计算器上点出同一道算式，左边用 USB 线，右边用 Wi-Fi" width="740">
</p>

<p align="center"><sub>同一道算式，左边用线，右边用 Wi-Fi：两段录屏并排放在一起，不是速度对比。
用 Wi-Fi 时本来会显示 iPhone 真实的状态栏，这里为了保护隐私，用 iOS 的 9:41 状态栏盖住了。</sub></p>

Wi-Fi 需要 iPhone 打开**开发者模式**，画面和控制都需要，因为 Wi-Fi 画面来自 Xcode 用的开发者服务。
手机上没有 Apple 的开发者磁盘镜像时，Mirrorcord 会通过 Wi-Fi 加载它。在 macOS 15 或更高版本上，如果 macOS
问是否允许 Mirrorcord 查找本地网络上的设备，点“允许”。数据不会离开你的网络。用 Wi-Fi 不需要摄像头权限，设置时也不需要；用线看画面才需要。

**更流畅的画面：AirDrop 无线接口。** Mac 的 AirDrop（隔空投送）无线接口（`awdl0`）大约每秒两次短暂借用
Wi-Fi 网卡，表现为画面卡顿（实测：开着时每秒卡顿 2.3 次，关掉时没有）。第一次通过 Wi-Fi 镜像时，Mirrorcord
会提出在镜像期间暂停它。如果你同意，macOS 会问一次你的密码，Mirrorcord 会添加一条规则
`/etc/sudoers.d/mirrorcord-airdrop-radio`，让你的账户不用密码就能运行 `ifconfig awdl0 down` 和
`ifconfig awdl0 up`，仅限这两条命令。之后它会一直关着，直到你退出 Mirrorcord，切换到用线也一样
（如果 Mirrorcord 崩溃了，会在下次启动或重启后打开）。它关着的时候，隔空投送和接力（Handoff）会暂停。
Device > Pause AirDrop Radio on Wi-Fi 可以打开或关闭这个功能，`sudo rm /etc/sudoers.d/mirrorcord-airdrop-radio`
可以删除这条规则。

**工作原理。** Mirrorcord 用 Bonjour（`_apple-mobdev2._tcp`）找到 iPhone，打开和 USB 时一样的已配对加密
lockdown 连接，回应 iPhone 在 Wi-Fi 下要求的心跳，然后启动开发者隧道。iPhone 的显示服务通过这条隧道以
**H.264** 发送屏幕画面。Mirrorcord 是特意要 H.264 的：所有 Mac 都能硬件解码它，而较老的 Intel Mac 不能硬件解码
HEVC。解码由 VideoToolbox 完成。触控、键盘输入和按键走的是同一条隧道，始终使用 Native 引擎。声音不会通过
Wi-Fi 发送。背后的原型和测量数据在 `tools/wifi-test` 里。

## 控制是怎么实现的

从 1.1 版起，默认的 Native 引擎是用 Swift 写的，内置在 App 里。它和 Xcode 一样与 iPhone 通信：

1. 通过 macOS 自带的 iPhone 服务（`usbmuxd`），用你点“信任”时建立的配对，和 iPhone 建立加密连接；
2. 在 App 内部通过 USB（或 Wi-Fi）启动 iPhone 的开发者隧道：不用 `sudo`，不改网络设置，没有额外的进程；
3. 连接 iPhone 自己的开发者输入服务，也就是 Xcode 用的那些，来自 Apple 的开发者磁盘镜像：
   - `com.apple.coredevice.hid.indigo` 负责触控和按键
   - 一个虚拟键盘负责打字
   - 剪贴板服务负责 ⌘V

除了 **Apple 的开发者磁盘镜像**（和 Xcode 加载的是同一个），手机上不会安装任何东西。在 iOS 27 上，
它会一直留在手机上，重启也不会消失，直到下一次 iOS 更新；在 iOS 17–26 上，每次重启 iOS 都会把它移除。
只要它不在，Mirrorcord 连接时就会自动重新加载。镜像只下载一次（约 17 MB），来源是公开镜像站
github.com/doronz88/DeveloperDiskImage，每个文件都会按该镜像站的 SHA-384 列表校验，保存在
`~/Library/Application Support/Mirrorcord/DeveloperDiskImage`，然后像 Xcode 一样请 Apple 的签名服务器
为你的手机做个性化签名。

如果其他工具（比如爱思助手、3uTools）之前给 iPhone 加载了一个缺少触控服务的开发者镜像，从 1.2.2 起，
Mirrorcord 会先把它卸载，再加载 Apple 当前的版本；如果 iPhone 拒绝卸载，才会提示你重启手机。

**两种引擎。** Device > Control Engine 或欢迎界面可以选择由哪部分代码和 iPhone 通信：

- **Native**（默认）：上面说的 Swift 代码，在 App 内部。通过 Wi-Fi 时，控制始终使用 Native。
- **Python**：`helper/mirrorcord_helper.py`，一个基于
  [pymobiledevice3](https://github.com/doronz88/pymobiledevice3) 的小程序，Mirrorcord 1.0 用的就是它。第一次选择时
  会提供一次性设置：Mirrorcord 运行自带的 `scripts/install-helper.sh`，如果 Mac 上有 Python 3.9 或更高版本就用它，
  否则下载自己的 Python 3.13（约 25 MB，来自
  [python-build-standalone](https://github.com/astral-sh/python-build-standalone)，按固定的 SHA-256 校验），
  然后从 PyPI 安装 `pymobiledevice3==11.70.0`（约 200 MB）到
  `~/Library/Application Support/Mirrorcord/helper`。删除这个文件夹即可卸载。

两种引擎用的是同样的 iPhone 服务和同样的开发者磁盘镜像，轻点、滑动和按键的感觉一样。双指捏合缩放只有 Native 支持。
2026 年 12 月 8 日用第 1 版在上面的设备上测量，同一部手机，同一根线：

| | Native | Python |
|---|---|---|
| 打开控制后就绪 | 0.20–0.22 秒 | 1.5–1.6 秒 |
| 打第一个字（会打开键盘） | 0.25–0.35 秒 | 1.3–1.4 秒 |
| 之后每个字 | 约 50 毫秒 | 约 50 毫秒 |
| 内存 | 约 5 MB | 约 74 MB |
| 设置 | 不需要 | 一次性，约 200 MB |

**开发者模式。** 在开发者工具和手机通信过之前，iOS 会隐藏“开发者模式”开关。用线连接时，
如果它是关着的，Mirrorcord 会让这个开关显示出来，并告诉你怎么打开：“设置” > “隐私与安全性” > “开发者模式”，然后重启手机。
之后它会自动连接。

从源码编译时，如果项目文件夹里有 `helper/.venv`，Python 引擎会使用它：
`MIRRORCORD_HELPER_DIR="$PWD/helper" bash scripts/install-helper.sh` 可以创建它。

**可选：改用 WebDriverAgent。** 如果你自己在手机上装了 Appium 的 WebDriverAgent，Mirrorcord 也可以驱动它：
`defaults write io.github.az-13.Mirrorcord wdaURL usb`，或者填你自己转发的 `http://` 地址。要改回来，运行
`defaults delete io.github.az-13.Mirrorcord wdaURL`。用这台 Mac 上的 Xcode 15.2 无法在 iOS 27 上安装
WebDriverAgent。

## 编译

```bash
scripts/build.sh
```

它会用 XcodeGen 从 `project.yml` 重新生成 Xcode 项目，编译 Release 版并签名，结果是
`build/Mirrorcord.app`。你也可以用 Xcode 15.2 打开 `Mirrorcord.xcodeproj`。

**签名：** macOS 按签名记住摄像头和麦克风权限。运行一次 `scripts/make-signing-cert.sh`：
它会在一个单独的钥匙串里创建名为“Mirrorcord”的自签名证书，之后 `scripts/build.sh` 都会用它签名，
重新编译的 App 就能保留权限。证书里没有任何个人信息，Apple 也看不到它。
不运行的话，脚本会用 ad-hoc 签名，每次重新编译后 macOS 都会重新询问。`SIGN_IDENTITY="-"` 强制 ad-hoc；
`SIGN_IDENTITY="<证书名称>"` 使用你登录钥匙串里的证书。脚本永远不会自动选用你自己的
Apple 证书，因为那些证书会把你的名字带进 App 里。

```bash
scripts/make-dmg.sh
```

它会把 `build/Mirrorcord.app` 打包成安装用的磁盘镜像 `build/Mirrorcord-<版本号>.dmg`，带有
`scripts/dmg_background.swift` 画的“拖到应用程序”背景。窗口由访达来排列，所以第一次运行时
macOS 会问你是否允许终端控制访达。

```bash
tools/selftest.sh
```

它会在没有 iPhone 的情况下对控制代码做 16 项检查：手势计算、发出的具体请求、会话过期后的恢复、
到 macOS iPhone 服务的 USB 连接，以及端口转发。原生代码有自己的检查：
`tools/nativetouch`（见 `tools/nativetouch/main.swift` 开头）。

## 工作原理

- **视频：** `Mirrorcord/ScreenCapture.swift` 打开 CoreMediaIO 的“允许屏幕采集设备”设置，
  iPhone 就会作为一个 `AVCaptureDevice`（型号“iOS Device”）出现。`AVCaptureSession` 把每一帧交给
  `Mirrorcord/DirectVideo.swift`，它用 `AVSampleBufferDisplayLayer` 立刻显示出来（`AVCaptureVideoPreviewLayer`
  作为备选保留）。声音通过 `AVCaptureAudioPreviewOutput` 播放。帧格式请求的是 `420v`：iPhone 的“原生”格式是
  音视频混合流（`muxx`），请求它的话收不到任何帧。日志每 10 秒记录一次帧率、帧年龄和丢帧数。
- **欢迎界面：** `Mirrorcord/Onboarding.swift`。**用线还是 Wi-Fi：** `Mirrorcord/ConnectionChoice.swift`
  （这个选择和它的选择卡片）；`Mirrorcord/MirrorWindowController.swift` 启动选中的那一种。
- **Wi-Fi：** `Mirrorcord/Wireless/`
  - `WiFiFinder.swift` 用 Bonjour 找到 iPhone，并通过网络打开 lockdown 连接。
  - `Heartbeat.swift` 用“Polo”回应 iPhone 的“Marco”；没有它，iPhone 会关掉隧道。
  - `WirelessSession.swift` 负责连接、监视连接状态并自动重连。
  - `WiFiVideo.swift` 接收 H.264 串流（隧道里的 RTP over UDP），用 VideoToolbox 解码。
  - `AirDropRadio.swift` 和 `OfferSheet.swift`：可选的 AirDrop 无线接口暂停功能，以及询问你是否开启它的提示。
- **控制：** `Mirrorcord/Control/`
  - `NativeControl.swift` 连接手机，发送触控、按键、键盘输入和剪贴板。
  - `RemoteControl.swift` 把鼠标、触控板和键盘操作转换成触控、按键和打字，并跟踪状态。
  - `TouchHelper.swift` 运行 Python 引擎及其一次性设置。
  - `Latency.swift` 保存计时统计，它的探针会在点击后观察收到的帧，找出第一个变化。
  - `USBMux.swift`、`PortForwarder.swift` 和 `WDAClient.swift` 用于可选的 WebDriverAgent 方式。
- **和手机的连接：** `Mirrorcord/Native/`
  - `Lockdown.swift` 和 `TLSStream.swift`：通过 `usbmuxd` 建立的已配对加密连接。
  - `UserTunnel.swift`：开发者隧道，自带一个小型 TCP 协议栈。
  - `RemoteXPC.swift` 和 `XPC.swift`：基于 HTTP/2 的 Apple RemoteXPC 消息。
  - `NativeTouch.swift`、`Keyboard.swift`：触控、按键、剪贴板和虚拟键盘。
  - `DeveloperImage.swift`：下载、签名并加载 Apple 的开发者磁盘镜像。
- 触控位置按显示出来的画面换算成 0–1 的坐标发送，再根据当前旋转方向转换成手机竖屏面板的坐标。

日志：`~/Library/Logs/Mirrorcord.log`（也可以在“控制台”App 里查看，子系统 `io.github.az-13.mirrorcord`）。

## 致谢

由 [az-13](https://github.com/az-13) 制作。原生控制代码参照了
[pymobiledevice3](https://github.com/doronz88/pymobiledevice3)（doronz88 及贡献者）公开的协议研究，
1.0 版直接使用了它。

## 许可证

MIT。App 里不包含 pymobiledevice3 的代码。可选的 Python 引擎（`helper/`）使用 pymobiledevice3
（GPL-3.0-or-later），由它的设置程序单独下载；需要下载 Python 时也一样
（CPython，PSF 许可证，由 python-build-standalone 构建）。如果你自己安装 WebDriverAgent，它属于 Appium，
采用 BSD 许可证。
