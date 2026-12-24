<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/app-icon-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/app-icon-light.png">
  <img src="docs/assets/app-icon-light.png" alt="MiniHarness App Icon" width="128" height="128">
</picture>

# MiniHarness

开源的 iOS AI 对话、本地 Linux 容器与远程 SSH 编程 Agent 工具。

<br>

[![加入 TestFlight 公测](https://img.shields.io/badge/TestFlight-立即体验公测版-0A84FF?style=for-the-badge&logo=apple&logoColor=white)](https://testflight.apple.com/join/W7WUxaxh)
&nbsp;
[![项目官网](https://img.shields.io/badge/Website-miniharness.online-1D1D1F?style=for-the-badge&logo=safari&logoColor=white)](https://miniharness.online)
&nbsp;
[![Telegram 交流群](https://img.shields.io/badge/Telegram-加入交流群-26A5E4?style=for-the-badge&logo=telegram&logoColor=white)](https://t.me/miniharness)

<br>

[English](README.md) · **简体中文** · [日本語](README.ja.md)

[![Platform](https://img.shields.io/badge/Platform-iOS%2026%2B-0A84FF?style=flat-square&logo=apple&logoColor=white)](#本地与远程运行时)
[![Swift](https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white)](MiniHarnessKit/Package.swift)
[![License](https://img.shields.io/badge/License-GPLv3-2EA043?style=flat-square)](LICENSE)

[TestFlight 安装](#testflight-安装) · [功能说明](#能用来做什么) · [运行时对比](#本地与远程运行时) · [架构简览](#架构简览) · [自己编译](#自己编译) · [协议与致谢](#协议与致谢)

</div>

---

## TestFlight 安装

不想装 Xcode 的话，可以直接用 TestFlight 安装体验：

- **下载**：[加入 MiniHarness TestFlight 公测](https://testflight.apple.com/join/W7WUxaxh)（需要 **iOS 26+** 的 iPhone）。
- **自带 API Key**：在 **设置 → AI 服务商** 里填自己的 OpenAI / Anthropic / Gemini 兼容地址和 Key。密钥只存在本机 iOS 钥匙串里，不经过任何中转服务器。
- **反馈交流**：欢迎进 [Telegram 群 (`t.me/miniharness`)](https://t.me/miniharness) 聊问题或提建议。

---

## 能用来做什么

MiniHarness 把日常 AI 聊天和真正的 Linux / SSH 开发环境放在同一个 iOS App 里。平时只是聊聊天，它不会启动任何 Linux 内核，打开很快；需要让 AI 跑命令、改代码、连服务器时，切到「工作区」标签就行。

### 纯对话（`对话` 标签）
- 和本地 Linux 完全隔离，单独走本地 SQLite，日常聊天没有任何额外负担。
- 支持分支对话（任意消息编辑、重生成、回溯、分叉）、图片和文件附件，每个对话未发送的草稿也会分别记住。
- 原生支持 **OpenAI Chat Completions**、**OpenAI Responses API**、**Anthropic Messages**、**Google Gemini** 四种协议，带思考过程流、Prompt Cache 和模型自动拉取。

### 本地与远程 Agent 工作台（`工作区` 标签）
- **两种组织方式**：
  - **会话（Sessions）**：随手开一个独立对话，每个会话自带隔离目录（`/var/harness/chats/<id>`），后面觉得有用了可以一键“保存为工作区”。
  - **工作区（Workspaces）**：长期维护的本地项目文件夹（`/workspaces/<name>`）或者远程 SSH 目录。
- **内置 Agent + 外部 ACP 工具**：
  - 内置 Agent 在本地 Linux 和任何普通 SSH 服务器上都能直接跑，服务器那边不需要额外装东西。
  - 也支持直连标准 ACP 协议的外部 CLI（比如 `opencode acp`、`claude-agent-acp`、`codex-acp`、`gemini --experimental-acp`）。
- **安全与回滚**：确定性硬护栏（阻断破坏性自毁与跨会话越界访问）、密钥自动脱敏、防工具死循环，以及文件级快照检查点——改坏了可以直接回滚到前几轮，或者从中间分叉继续试。
- **全局本地环境变量**：在 **设置 → 环境变量** 里统一配一次（敏感值加密存钥匙串），本地 Microterm 容器和所有本地会话自动生效。

### 内置独立 Tailscale / Headscale（不用开系统 VPN）
- 应用内自带用户态 Tailscale 节点（`tsnet`），**不需要安装或开启系统 Tailscale App**，可以和 Clash、Surge、Shadowrocket、Stash 等系统代理 App 正常共存。
- 支持官方 Tailscale 浏览器登录，也支持自建 **Headscale**（自定义 Control URL 和 Pre-Auth Key），可选 Exit Node。
- 全链路都能直接走 Tailnet，而且随时可以关掉或切回直连：
  - **SSH 与 ACP**：支持 `自动 / 直连 / Tailscale` 路由模式、免密 **Tailscale SSH**，还能直接从 Tailnet 设备列表一键导入成 SSH 主机。
  - **大模型、MCP 与网页抓取**：访问家里或内网的 Ollama / vLLM、私有 MCP 服务、Tailnet 节点网页时自动走内网通道，公网流量默认直连。
  - **本地 Linux 容器**：Microterm 容器里直接 `curl`、`ssh`、`git` 访问 `100.x.x.x` 和 `*.ts.net`，不靠注代理环境变量；设置里也提供开关，随时可以让本地容器强制直连。

### MCP、联网工具与 iOS 细节
- **MCP**：支持 Streamable HTTP、Legacy SSE、本地容器内 `stdio` 服务，以及 OAuth 2.1 + PKCE 登录。
- **内置联网与浏览器**：支持网页搜索、网页抓取，以及 Agent 可直接查看和操作的内置 `WKWebView` 浏览器，并严格拦截回环地址、私有网段与云元数据 SSRF 访问。
- **原生体验**：UIKit 主框架配 iOS 26 Liquid Glass、`UICollectionView` 长对话流（Markdown、代码高亮、[`swiftui-math`](https://github.com/gonzalezreal/swiftui-math) 数学公式渲染）、思考过程和工具调用折叠归组、iOS 26 原生 `BGContinuedProcessingTask` 后台续跑、容器 DNS 自动同步、软件源测速，支持中英文界面。

---

## 本地与远程运行时

本地 Debian 13 容器运行在独立隔离进程内（1 GiB 客户机内存），容器超限 OOM 不会带崩主 App 或中断正在执行的 Agent 编排，并会在后续调用时自动冷启恢复；与宿主共享 `/workspaces` 和 `/var/harness`，重置系统盘不会删掉你的项目文件。

| | `RuntimeMicroterm`（本地） | `RuntimeSSH`（远程主机） |
| :--- | :--- | :--- |
| **系统要求** | iOS 26+ | iOS 26+ |
| **底层** | [`microterm.dev`](https://microterm.dev/)（隔离 `WKWebView` 内的 Linux 7.4，1 GiB 客户机内存，OOM 自动恢复） | [`swift-nio-ssh`](https://github.com/apple/swift-nio-ssh) + `NIOTransportServices` |
| **系统** | Debian 13 Trixie Slim（只读镜像 + 32 GiB 稀疏 `data.ext4`） | 任意 Linux / Unix SSH 主机 |
| **文件共享** | WASI 9P2000.L（带符号链接越界检查） | 原生二进制 SFTP v3 |
| **网络** | 纯 C99 `LibLwIPNet`（lwIP 2.2.1 二层 NAT、ICMP、多 DNS 故障切换、Tailscale 路由与回环/SSRF 防护） | 多路复用 SSH、`direct-tcpip` 端口转发、Tailscale SOCKS5 与 Tailscale SSH |
| **镜像源** | Debian `trixie`（DEB822）、`pip`、`npm` | — |

---

## 架构简览

核心逻辑都放在纯 Swift 6 包 `MiniHarnessKit` 里，不依赖 UIKit、WebKit 或底层 C 头文件，直接在 macOS 上就能编译和跑单测。iOS 主工程负责接入各运行时、Tailscale 桥接、系统平台能力和界面。

```mermaid
flowchart TB
    subgraph UI["iOS 界面层 (UIKit 主壳 + SwiftUI / Liquid Glass)"]
        Shell["对话 · 工作区 · 设置 · 搜索"]
    end

    subgraph Core["MiniHarnessKit (纯 Swift 6)"]
        Pure["PureChatEngine & PureChatStore"]
        Agent["AgentOrchestrator · DirectACPAgentDriver"]
        Tools["MCPManager · PolicyEngine · Checkpoints · LLM Providers"]
        SPI["MiniRuntimeSPI"]
    end

    subgraph App["iOS App 运行时与网络层"]
        Reg["RuntimeRegistry (本地 Microterm + N 台 SSH)"]
        MT["RuntimeMicroterm (Debian 13 + LibLwIPNet)"]
        SSH["RuntimeSSH (swift-nio-ssh + SFTP)"]
        TS["RuntimeTailscale (LibTailscale / tsnet)"]
    end

    Shell --> Pure & Agent
    Pure --> Tools
    Agent --> Tools --> SPI --> Reg
    Reg --> MT & SSH
    TS -.-> Tools & MT & SSH
```

更细的协议定义和并发约束看 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

---

## 仓库目录

```text
MiniHarness/
├── MiniHarnessKit/          # 纯 Swift 6 核心包（macOS 可直接跑单测）
│   └── Sources/
│       ├── MiniRuntimeSPI/  # 运行时接口、POSIX 路径解析与 VFS
│       ├── MiniAgentCore/   # PureChat、AgentOrchestrator、ACP、MCP、大模型协议、SQLite 与快照
│       ├── MiniTerminalUI/  # CoreText 终端视图与 ANSI 解析器
│       └── MiniRuntimeTesting/
├── App/
│   ├── MiniHarness/         # iOS 主工程（App / Runtime / RuntimeMicroterm / RuntimeWebKitPolicy / RuntimeSSH / RuntimeTailscale / Platform / Diagnostics / UI）
│   └── MiniHarnessTests/    # iOS 集成与 UI 测试
├── Scripts/                 # lwIP、Microterm 资产、Tailscale 构建与检查脚本
└── docs/                    # 官网页面（docs/index.html）与 ARCHITECTURE.md
```

---

## 自己编译

### 准备环境

- **macOS** + **Xcode 26+**（iOS 26+ SDK）
- **Go**（1.24+，用于编译 `LibTailscale.xcframework`）

### 构建步骤

```bash
# 1. 拉取代码
git clone https://github.com/xekleey/MiniHarness.git
cd MiniHarness

# 2. 构建 Microterm 网络栈与 Debian 13 镜像资源
./Scripts/build-lwip-net-xcframework.sh
./Scripts/prepare-microterm-assets.sh

# 3. 构建内置 Tailscale 静态库
./Scripts/build-tailscale-xcframework.sh
```

用 Xcode 打开 `App/MiniHarness.xcodeproj`，在 `MiniHarness` 的 **Signing & Capabilities** 里选上自己的开发者账号，即可连 iOS 26+ 真机或模拟器运行。

---

## 测试与检查

核心包单测和边界/本地化检查直接在 macOS 上跑就行：

```bash
./Scripts/check-package-boundaries.sh
./Scripts/check-localization.sh
swift test --package-path MiniHarnessKit --no-parallel
```

模拟器上跑 App 集成测试：

```bash
xcodebuild test \
  -project App/MiniHarness.xcodeproj \
  -scheme MiniHarness \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -only-testing:MiniHarnessTests/TailscaleIntegrationTests \
  -only-testing:MiniHarnessTests/RuntimeRegistryLocalSwitchingTests \
  -only-testing:MiniHarnessTests/MicrotermRuntimeTests \
  -only-testing:MiniHarnessTests/PresentationLayerTests
```

---

## 参与贡献

日常开发在私有仓库进行，发版时会同步到这个公开仓库。有问题、想法或者 Bug 欢迎直接提 **GitHub Issue**，或者进 **[Telegram 群 (`t.me/miniharness`)](https://t.me/miniharness)** 聊。

提 PR 前请顺手跑一下下面三项：

1. `./Scripts/check-package-boundaries.sh`
2. `./Scripts/check-localization.sh`（新增文案同时补齐中英文）
3. `swift test --package-path MiniHarnessKit --no-parallel` 和受影响的 `MiniHarnessTests`

---

## 协议与致谢

MiniHarness 使用 **[GPLv3](LICENSE)** 协议开源，附带 **[App Store 分发例外声明](LICENSE.IOS)**（完整第三方依赖见 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)）。

主要用到的开源项目：
- [Microterm / TinyARM](https://microterm.dev/)（运行时 Apache-2.0，Linux 7.4 内核 GPL-2.0-only）与 [lwIP](https://savannah.nongnu.org/projects/lwip/)（BSD-3-Clause）— 本地 Debian 13 隔离容器运行时与纯 C99 二层网络栈。
- [Tailscale (`tsnet`)](https://github.com/tailscale/tailscale)（BSD-3-Clause）— 应用内独立用户态 Tailscale / Headscale 节点。
- [`apple/swift-nio`](https://github.com/apple/swift-nio)、[`apple/swift-nio-ssh`](https://github.com/apple/swift-nio-ssh)、[`apple/swift-nio-transport-services`](https://github.com/apple/swift-nio-transport-services)（Apache-2.0）— SSH、SFTP v3 与端口转发。
- [`gonzalezreal/swiftui-math`](https://github.com/gonzalezreal/swiftui-math)（MIT）— 数学公式渲染。
