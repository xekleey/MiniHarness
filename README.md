<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/app-icon-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/app-icon-light.png">
  <img src="docs/assets/app-icon-light.png" alt="MiniHarness App Icon" width="128" height="128">
</picture>

# MiniHarness

An open-source iOS app for AI chat, local Linux environments, and remote SSH coding agents.

<br>

[![Join TestFlight Beta](https://img.shields.io/badge/TestFlight-Join%20Public%20Beta-0A84FF?style=for-the-badge&logo=apple&logoColor=white)](https://testflight.apple.com/join/W7WUxaxh)
&nbsp;
[![Website](https://img.shields.io/badge/Website-miniharness.online-1D1D1F?style=for-the-badge&logo=safari&logoColor=white)](https://miniharness.online)
&nbsp;
[![Telegram Community](https://img.shields.io/badge/Telegram-Join%20Community-26A5E4?style=for-the-badge&logo=telegram&logoColor=white)](https://t.me/miniharness)

<br>

**English** · [简体中文](README.zh-CN.md) · [日本語](README.ja.md)

[![Platform](https://img.shields.io/badge/Platform-iOS%2026%2B-0A84FF?style=flat-square&logo=apple&logoColor=white)](#local-and-remote-runtimes)
[![Swift](https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white)](MiniHarnessKit/Package.swift)
[![License](https://img.shields.io/badge/License-GPLv3-2EA043?style=flat-square)](LICENSE)

[Try on TestFlight](#try-on-testflight) · [What It Does](#what-it-does) · [Runtimes](#local-and-remote-runtimes) · [Architecture](#architecture) · [Build from Source](#build-from-source) · [License](#license--credits)

</div>

---

## Try on TestFlight

If you just want to use the app without Xcode:

- **Install**: [Join the TestFlight Beta](https://testflight.apple.com/join/W7WUxaxh) (requires **iOS 26+** on iPhone).
- **Bring your own API keys**: Add OpenAI, Anthropic, or Gemini-compatible providers under **Settings → AI Providers**. Keys stay in your iOS Keychain and never go through any MiniHarness server.
- **Feedback & updates**: Join the [Telegram group (`t.me/miniharness`)](https://t.me/miniharness).

---

## What It Does

MiniHarness puts regular AI chat and a real Linux / SSH coding workbench in one native iOS app. If you only want to chat, it stays light and never starts a Linux runtime; when you need to run code, edit files, or connect to a server, switch to the Workspaces tab.

### Regular Chat (`Chats` tab)
- Completely separate from the Linux runtimes, with its own SQLite database so it opens fast.
- Supports conversation branching (edit, regenerate, rewind, and fork from any message), image/file attachments, and per-conversation unsent drafts.
- Talks natively to **OpenAI Chat Completions**, **OpenAI Responses API**, **Anthropic Messages**, and **Google Gemini** — including reasoning streams, prompt caching, and model auto-discovery.

### Local & Remote Coding Workbench (`Workspaces` tab)
- **Two ways to organize sessions**:
  - **Sessions**: Quick one-off chats, each in its own isolated folder (`/var/harness/chats/<id>`), which you can promote to a shared workspace later.
  - **Workspaces**: Persistent local project folders (`/workspaces/<name>`) or remote SSH directories.
- **Built-in Agent & External ACP CLIs**:
  - The built-in agent works out of the box on local Linux and any plain SSH server — nothing to install remotely.
  - You can also connect directly to external ACP-compatible CLIs (`opencode acp`, `claude-agent-acp`, `codex-acp`, `gemini --experimental-acp`, etc.) over stdio JSON-RPC.
- **Practical safety & rollback**: Deterministic hard guardrails against destructive commands and cross-session path escapes, secret redaction before text hits the model or logs, tool-loop protection, and file checkpoints so you can rewind or fork multi-turn file edits cleanly.
- **Global local environment variables**: Manage shared environment variables (including Keychain-backed secrets) once in **Settings → Environment Variables**, applied automatically to local Linux sessions.

### Built-in Tailscale & Headscale (No System VPN Needed)
- Runs an embedded userspace Tailscale node (`tsnet`) inside the app, so you don't need to turn on the system Tailscale VPN app — it coexists with Clash, Surge, Shadowrocket, Stash, and other iOS VPN/proxy apps.
- Supports both standard Tailscale (Browser SSO) and self-hosted **Headscale** (Control URL + optional Pre-Auth Key), plus optional Exit Nodes.
- Works across the whole app:
  - **SSH & ACP**: Dial Tailnet IPs / MagicDNS names (`Auto`, `Direct`, or `Tailscale` per host), keyless **Tailscale SSH**, and one-tap import from discovered Tailnet peers.
  - **AI Providers, MCP & Web Fetch**: Automatically routes Tailnet hosts (e.g. a home Ollama/vLLM server or private MCP endpoint) over Tailscale while keeping public internet traffic direct.
  - **Local Linux container**: Microterm can transparently reach Tailnet IPs and MagicDNS names (`curl`, `ssh`, `git`, etc.) without env-var proxy hacks — with a toggle in Settings if you want the container strictly direct.

### MCP, Web Tools & iOS Experience
- **MCP**: Supports Streamable HTTP, Legacy SSE, local `stdio` servers (running inside your local Linux container), and OAuth 2.1 + PKCE.
- **Built-in Web & Browser**: Web search, page fetch, and an embedded `WKWebView` browser the agent can inspect and interact with — with strict loopback, private-IP, and cloud-metadata SSRF blocking.
- **Native UI**: UIKit root shell with iOS 26 Liquid Glass, fast `UICollectionView` chat transcript (Markdown, code highlighting, native math via [`swiftui-math`](https://github.com/gonzalezreal/swiftui-math)), collapsed reasoning/tool-call runs, iOS 26 `BGContinuedProcessingTask` background continuation, container DNS sync, package mirror speed tests, and English / Simplified Chinese UI.

---

## Local and Remote Runtimes

The local Debian 13 container runs in an isolated process (1 GiB guest RAM) so guest OOMs never crash the host app or abort active agent runs, and automatically cold-reboots on demand. It shares `/workspaces` and `/var/harness` with the host, so your project files stay intact if you reset the Linux disk.

| | `RuntimeMicroterm` (Local) | `RuntimeSSH` (Remote) |
| :--- | :--- | :--- |
| **OS Requirement** | iOS 26+ | iOS 26+ |
| **Backend** | [`microterm.dev`](https://microterm.dev/) (Linux 7.4 in isolated `WKWebView`, 1 GiB Guest RAM, automatic OOM recovery) | [`swift-nio-ssh`](https://github.com/apple/swift-nio-ssh) + `NIOTransportServices` |
| **Linux Distro** | Debian 13 Trixie Slim (read-only image + 32 GiB sparse `data.ext4`) | Any Linux / Unix SSH host |
| **Files** | 9P2000.L over WASI with symlink-escape checks | Native binary SFTP v3 |
| **Networking** | Pure C99 `LibLwIPNet` (lwIP 2.2.1 L2 NAT, ICMP, multi-DNS failover, Tailscale hook, SSRF & loopback guard) | Multiplexed SSH, `direct-tcpip` port forwarding, Tailscale SOCKS5 & Tailscale SSH |
| **Mirrors** | Debian `trixie` (DEB822), `pip`, `npm` | — |

---

## Architecture

The core logic lives in `MiniHarnessKit` (pure Swift 6 with zero UIKit, WebKit, or C runtime dependencies) so it can be developed and tested on macOS without a Simulator. The iOS app target plugs in the concrete runtimes, Tailscale bridge, platform services, and UI.

```mermaid
flowchart TB
    subgraph UI["iOS UI (UIKit Shell + SwiftUI / Liquid Glass)"]
        Shell["Chats · Workspaces · Settings · Search"]
    end

    subgraph Core["MiniHarnessKit (Pure Swift 6)"]
        Pure["PureChatEngine & PureChatStore"]
        Agent["AgentOrchestrator · DirectACPAgentDriver"]
        Tools["MCPManager · PolicyEngine · Checkpoints · LLM Providers"]
        SPI["MiniRuntimeSPI"]
    end

    subgraph App["App Target Runtimes & Networking"]
        Reg["RuntimeRegistry (Local Microterm + N SSH)"]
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

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for protocol contracts and internal invariants.

---

## Repository Layout

```text
MiniHarness/
├── MiniHarnessKit/          # Pure Swift 6 package (runs tests directly on macOS)
│   └── Sources/
│       ├── MiniRuntimeSPI/  # Runtime protocols, POSIX paths, VFS
│       ├── MiniAgentCore/   # PureChat, AgentOrchestrator, ACP, MCP, LLM, SQLite, checkpoints
│       ├── MiniTerminalUI/  # CoreText terminal renderer & ANSI parser
│       └── MiniRuntimeTesting/
├── App/
│   ├── MiniHarness/         # iOS app (App / Runtime / RuntimeMicroterm / RuntimeWebKitPolicy / RuntimeSSH / RuntimeTailscale / Platform / Diagnostics / UI)
│   └── MiniHarnessTests/    # iOS integration & UI tests
├── Scripts/                 # Builders for lwIP, Microterm assets, Tailscale, plus lint scripts
└── docs/                    # Website (docs/index.html) & ARCHITECTURE.md
```

---

## Build from Source

### Prerequisites

- **macOS** with **Xcode 26+** (iOS 26+ SDK)
- **Go** (1.24+, needed for `LibTailscale.xcframework`)

### Build Steps

```bash
# 1. Clone the repository
git clone https://github.com/xekleey/MiniHarness.git
cd MiniHarness

# 2. Build Microterm network stack & Debian 13 assets
./Scripts/build-lwip-net-xcframework.sh
./Scripts/prepare-microterm-assets.sh

# 3. Build embedded Tailscale static framework
./Scripts/build-tailscale-xcframework.sh
```

Open `App/MiniHarness.xcodeproj` in Xcode, pick your Apple Developer Team under **Signing & Capabilities** for `MiniHarness`, and run on an iOS 26+ device or Simulator.

---

## Testing

Core tests and boundary/localization checks run directly on macOS:

```bash
./Scripts/check-package-boundaries.sh
./Scripts/check-localization.sh
swift test --package-path MiniHarnessKit --no-parallel
```

Run iOS integration suites on Simulator:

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

## Contributing

Day-to-day development happens in a private repo and is synced here on releases. Bug reports, ideas, and discussions on **GitHub Issues** or in the **[Telegram group (`t.me/miniharness`)](https://t.me/miniharness)** are always welcome.

If you open a PR, please make sure these pass first:

1. `./Scripts/check-package-boundaries.sh`
2. `./Scripts/check-localization.sh` (both `en` and `zh-Hans` strings included)
3. `swift test --package-path MiniHarnessKit --no-parallel` and relevant `MiniHarnessTests`

---

## License & Credits

MiniHarness is licensed under **[GPLv3](LICENSE)** with an **[App Store Distribution Exception](LICENSE.IOS)** (full dependency list in [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)).

Main third-party components:
- [Microterm / TinyARM](https://microterm.dev/) (Apache-2.0 runtime; GPL-2.0-only Linux 7.4 guest kernel) & [lwIP](https://savannah.nongnu.org/projects/lwip/) (BSD-3-Clause) — local Debian 13 isolated container runtime and pure-C99 L2 networking.
- [Tailscale (`tsnet`)](https://github.com/tailscale/tailscale) (BSD-3-Clause) — embedded userspace Tailscale / Headscale client.
- [`apple/swift-nio`](https://github.com/apple/swift-nio), [`apple/swift-nio-ssh`](https://github.com/apple/swift-nio-ssh), [`apple/swift-nio-transport-services`](https://github.com/apple/swift-nio-transport-services) (Apache-2.0) — SSH, SFTP v3, and port forwarding.
- [`gonzalezreal/swiftui-math`](https://github.com/gonzalezreal/swiftui-math) (MIT) — math formula rendering.
