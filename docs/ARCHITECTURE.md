# MiniHarness 系统架构设计文档

- **项目名称**：MiniHarness
- **目标平台**：iOS（核心库基于平台中立 Swift 6 Package 构建，支持本地无模拟器单测与 Apple 生态后续扩展）
- **开源协议**：GPLv3
- **核心定位**：具备独立轻量级纯对话（Pure Chat）、隔离式本地 Linux 执行引擎（`RuntimeMicroterm` / `microterm-wasm` · Linux 7.4 ARM64 + Debian 13 Trixie + 1 GiB 客户机内存 + 纯 C99 零补丁 lwIP 2.2.1）与原生远程 SSH 工作区（`RuntimeSSH` / `apple/swift-nio-ssh`）的 iOS AI Chat & Agent 工作台；在**环境后端**（Local Microterm Engine + N Remote SSH Hosts）与**代理驱动**（Built-in Agent / 标准 Direct ACP）两条正交轴上统一通过 `MiniRuntimeSPI` 与 `AgentSessionDriver` 保持纯 Swift 6 边界清晰可测。

---

## 1. 设计目标与核心架构原则

### 1.1 核心目标
1. **Pure Chat 与 Agent 工作台彻底解耦**：提供独立的轻量级纯对话垂直切片（`Chats` Tab + `PureChatEngine` / `PureChatStore`），零工具、零 Shell/Linux 运行时耦合、独立 SQLite 存储（`pure_chats.sqlite`）；从 `Chats` Tab 启动时延迟拉起 Linux 内核直至访问 `Workspaces`，兼顾日常秒开纯对话与深度本地 Agent 工程体验。
2. **环境后端与代理驱动正交解耦**：
   - **轴 1 — 环境后端（`ExecutionRuntime`）**：采用 **Local Microterm Engine + N Remote SSH Hosts** 拓扑，由 `RuntimeRegistry` 唯一强持有并管理：
     - 本地槽位（`LocalSlot`）：固定承载 `MicrotermRuntimeAdapter`（`RuntimeID.localMicroterm` / `RuntimeID.defaultLocal`，Linux 7.4 ARM64 + Debian 13 Trixie Slim + 1 GiB 客户机内存 + 宿主 32 GiB 稀疏 `data.ext4` + WASI 9P2000.L + 零 Go 纯 C99 lwIP 2.2.1 L2 NAT，支持 iOS 26+）；历史持久化数据中的旧 `"ish-arm64"` 标识在边界层静默迁移至 `.localMicroterm`。
     - 远程池（`RuntimeSSH`）：`SSHRuntimeAdapter`（`RuntimeID.ssh(hostID:)`，基于 `apple/swift-nio-ssh` + `NIOTransportServices`，单连接多路复用 `spawn` / SFTP v3 / PTY / `direct-tcpip` 端口转发 / 远程内容检索）。
   - **轴 2 — 代理驱动（`AgentSessionDriver`）**：内置 `AgentOrchestrator`（`BuiltInAgentDriver`，在本地 Linux 与任意裸 SSH 服务器上零远端安装即开即用，且支持 `RuntimeInstanceLifecycleReporting` 感知本地内核意外 OOM/WebContent 进程终止后的一键自动恢复与一次性上下文提示注入）与纯 Swift 6 零依赖标准 ACP 客户端 `DirectACPAgentDriver`（通过 `RunningExecution` stdio 驱动 `opencode acp`、`claude-agent-acp`、`codex-acp`、`gemini --experimental-acp` 等任意标准 ACP CLI，自动批准工具权限并映射到统一时间线与 `SessionStore`）。
3. **工作区与系统环境彻底解耦**：工作区 `/workspaces/<name>`（`Work` 模式共享项目目录）与会话产物 `/var/harness` 由宿主统一持久化并通过 WASI 9P2000.L + `openat`/`O_NOFOLLOW` 宿主处理层挂载至本地 Microterm 容器；Linux 系统环境隔离在 `microterm/data.ext4`（32 GiB APFS 稀疏 ext4 镜像）。删除共享工作区对话或重置系统磁盘绝不删除 `/workspaces/*` 文件。
4. **高稳定性的 Agent 执行内核**：采用事件溯源、KV-Cache 友好的上下文治理、工具并发分类、三级熔断、乐观文件锁与全局去重内容寻址快照，保证多轮复杂任务的确定性、可控性与低延迟。
5. **原生级 iOS 系统适应性**：在 iOS 的内存 Jetsam、后台挂起与容器沙箱约束下，实现 `WKWebView` 进程级 OOM 隔离与自愈、步骤边界检查点恢复、纯 UIKit 根壳（iOS 26 原生 `UITabBarController` + Liquid Glass 动效）、高性能 UIKit 消息流、流畅原生 CoreText 终端渲染与多语言（英文 / 简体中文）体验。

### 1.2 核心架构不变量（Invariants）
- **严格六边形依赖倒置**：`MiniRuntimeSPI`、`MiniAgentCore`、`MiniTerminalUI` 为纯 Swift 6 实现，零 C/Objective-C/WebKit/具体后端头文件依赖；`MiniRuntimeTesting` 仅限测试 Target 依赖，严禁渗入正式 App 二进制（由 `./Scripts/check-package-boundaries.sh` 门禁强制保障）。
- **能力分层（Capability-Based SPI）**：必选运行时接口保持最小完备集，高级特性通过可选协议组合动态探测与优雅降级。
- **9P 宿主挂载 + Guest VFS 桥接的双轨一致性**：
  - 宿主 `<AppSupport>/MiniHarness/workspaces/` ↔ Guest `/workspaces`、`<AppSupport>/MiniHarness/harness/` ↔ Guest `/var/harness` 通过 `MicrotermWasiFSHandler`（WASI 9P2000.L + `openat`/`O_NOFOLLOW`）直接映射至宿主目录，宿主 Swift 读写与 Guest Linux 进程 100% 同步。
  - 非挂载的 Linux 系统路径（`/tmp`、`/etc`、`/root`、`/usr` 等）通过 `GuestVFSDelegate`（`MicrotermGuestVFSBridge` → `guestd` MHRC v1 RPC）读写容器内真实文件系统，保证 `fs_*` 工具与 `shell_exec` 视图完全一致。
- **宿主容器与回环安全边界**：
  - `GuestPathResolver` 与 `HostPathSecurityPolicy` 对所有宿主挂载路径执行 `lstat` + `readlink` + `realpath` / `O_NOFOLLOW` 逐段校验，防止工作区内部符号链接逃逸到 iOS 宿主系统路径。
  - `LoopbackSSRFGuard` 对容器出站与外部 Web 工具统一阻断回环地址（`127.0.0.0/8`、`::1`）、私有网段、云元数据地址、`10.7.0.0/24` 及 `lockdownd`（端口 `62078`）；内部 `MicrotermAssetServer` 与 `MicrotermDualChannelTransport` 的短生命周期随机回环端口仅用于宿主与隔离 `WKWebView` 间的能力令牌通信，且不暴露给外部工具或 Guest 出站流量。
- **单向数据流与多播订阅**：所有状态流采用可多订阅的 `StateBroadcaster` 工厂模型，UI 层仅消费节流后的不可变状态投影。
- **诚实连接边界与零静默兜底**：远程 SSH 绝不在失败时静默回退到本地文件系统；主机指纹校验采用 OpenSSH `accept-new` 策略（首次连接自动固定至 `SSHHostProfile.trustedHostKey`，后续主机密钥变化时直接 fail-closed 拦截 `RuntimeError.hostKeyMismatch`）；Direct ACP 显式面向在线会话，不引入私有字节流代理补丁。

---

## 2. 系统总体分层架构

```mermaid
flowchart TB
    subgraph Presentation["1. Presentation Layer (Pure UIKit Root Shell + SwiftUI / Liquid Glass · EN + zh-Hans)"]
        Shell["UIKit Shell (RootTabBarController + AppSessionCoordinator)\n4-Tab 原生架构 (Chats / Workspaces / Settings / UISearchTab) · 延迟草稿物化"]
        PureUI["Chats Tab (PureChatListView / PureChatDetailView)\n按时间分组 · 零工具/零运行时 · 消息级 Rewind/Fork"]
        WSUI["Workspaces Tab (Sessions / Workspaces 分段切换)\nSessions: 单会话隔离目录 + Save as Workspace | Workspaces: 可折叠 /workspaces/* 与 SSH 目录"]
        SearchUI["Search Tab (UISearchTab · 跨 Pure Chat & Workspace 会话全局搜索)"]
        SetUI["Settings Tab (多服务商与模型发现 / 统一 Linux Runtime / SSH Hosts / Remote ACP Agents / 诊断)"]
        Transcript["Shared UIKit Transcript (ChatTranscriptViewController)\nUICollectionView 分块 Markdown / 语法高亮 / 数学公式 / Liquid Glass"]
        TermUI["原生交互终端 (MiniTerminalUI)"]
    end

    subgraph AgentCore["2. Agent & Chat Core (MiniAgentCore · Pure Swift 6)"]
        PureCore["PureChat Slice (PureChatEngine + PureChatStore)\n独立 pure_chats.sqlite WAL · 零 ExecutionRuntime/工具依赖 · 脱敏与启动对账"]
        Orch["AgentSessionDriver (4-Flag Capabilities + ExternalAgentSessionDriver)\nBuiltInAgentDriver (AgentOrchestrator) | DirectACPAgentDriver (完整 ACP JSON-RPC 2.0 控制面)"]
        Plan["WorkingMemory & PlanStore\n任务计划状态（跨压缩持久保留）"]
        LLM["LLMProvider SPI\nOpenAI (Chat/Responses) & Anthropic SSE 流式 / Reasoning / Prompt Cache 断点"]
        Ctx["ContextEngine\n静态前缀稳定 / Epoch Compaction / 尾部动态注入"]
        ToolExec["ToolExecutionEngine & Hook Pipeline\nDeterministic Guardrails (PolicyEngine) -> LoopGuard -> Execute -> Redact/Offload (runtimeID 隔离锁)"]
        Tools["ToolRegistry & Plugin Slots\nCore (fs_* / shell_* / process_* / plan_update / subagent) | Plugins"]
        Checkpt["WorkspaceCheckpointStore\n全局去重内容寻址快照 / 乐观锁 / 跨目录原子 Rewind / Fork"]
        Store["SessionStore\nSQLite WAL (session_events + session_projections: workspace_id / agent_driver_id / external_session_id)"]
    end

    subgraph RuntimeSPI["3. Runtime Abstraction Layer (MiniRuntimeSPI · Pure Swift 6)"]
        ExecPort["ExecutionRuntime\n生命周期 / 无状态流式执行 / sessionStoragePaths / 进程句柄管理"]
        FSPort["SessionFileSystem & WorkspaceStorageLayout\n本地静态 MountTable + GuestVFSDelegate | 远程 SFTP v3 (resolveHostURL = nil)"]
        PTYPort["InteractiveTerminalRuntime (PTYSession)"]
        OptCaps["Optional Capabilities\nMountable / NativeOffload / Snapshot / PortForward / ContentSearchable"]
    end

    subgraph Backends["4. Execution Runtime Backends (iOS App 工程集成)"]
        SharedRT["Runtime/ + RuntimeWebKitPolicy/\nRuntimeRegistry (Local Microterm + Lazy SSH Pool) / RuntimeFactory / Mirrors (Debian DEB822) / Pure WebKit Policies"]
        Microterm["RuntimeMicroterm (本地内核 · iOS 26+ WKWebView)\nLinux 7.4 ARM64 / Debian 13 Trixie Slim (glibc, bash, 1 GiB RAM) / 单 Bridge WS + MHRC v1 / 稀疏 data.ext4 / 零 Go 纯 C99 lwIP 2.2.1 L2 NAT"]
        SSH["RuntimeSSH (原生远程后端 · apple/swift-nio-ssh)\nSSHRuntimeAdapter / 多路复用 SSHConnectionManager / 纯二进制 SFTP v3 / PTY / direct-tcpip / SSHConfigStore"]
    end

    subgraph Platform["5. iOS Platform & Diagnostics (App 工程目录分层)"]
        Resource["Memory Warning & Host Activity Bridge\n(被动内存回收 / BackgroundExecutionCapabilityReporting 解耦宿主生命周期)"]
        Audio["AudioSessionCoordinator & BackgroundAudioSpeechService\n(串行音频会话 / 真实 TTS 朗读 / 按需静音保活)"]
        Activity["ExecutionActivityTracker & AgentLiveActivityManager\n(Agent + PureChat 活跃真源 / 灵动岛 Extension / iOS 26 Continued)"]
        Lifecycle["BackgroundLifecycleManager & IdleTimerLease\n(互斥后台保护状态机 / 检查点落盘 / 前台防熄屏)"]
        Net["NetworkObserver\n(NWPathMonitor / 动态 DNS 同步)"]
        Diag["Diagnostics\n(Debug JSON-RPC / PerfTrace / HangDetector / CrashBreadcrumbs)"]
    end

    Shell --> PureUI & WSUI & SearchUI & SetUI
    PureUI & WSUI --> Transcript
    PureUI --> PureCore
    PureCore --> LLM
    WSUI --> Orch
    WSUI --> FSPort
    TermUI --> PTYPort
    Orch --> LLM & Ctx & Plan & ToolExec & Checkpt & Store
    ToolExec --> Tools
    AgentCore --> RuntimeSPI
    AgentCore --> Platform
    RuntimeSPI --> SharedRT
    SharedRT --> Microterm & SSH
    Microterm --> Platform
    SSH --> Platform
```

### 职责边界与依赖铁律
1. **Pure Chat 零运行时侵入不变量**：`PureChatEngine` 与 `PureChatStore` 仅依赖 `LLMProvider`、`Redactor` 与独立 `pure_chats.sqlite`，严禁引用 `ExecutionRuntime`、`ToolExecutionEngine`、`PolicyEngine`、`PlanStore` 或 `WorkspaceCheckpointStore`。
2. **治理管线全量收敛在 `MiniAgentCore.ToolExecutionEngine`**：确定性硬护栏（`PolicyEngine`）、循环熔断、密钥脱敏、输出卸载、Hook 拦截统一作用于所有 Built-in Agent 工具，低层 `MiniRuntimeSPI` 不反向感知 UI 或 LLM 语义。
3. **`MiniRuntimeSPI` 保持纯执行与文件系统抽象**：只定义进程执行、POSIX 路径映射、宿主/Guest VFS 双轨读写、PTY、会话存储路径（`sessionStoragePaths(for:)`）与运行时生命周期契约，禁止静默退化默认实现。
4. **装配根与单飞注册表**：`AppContainer` 组装存储、运行时与 `PlatformCoordinator`；`SessionDriverRegistry` 作为会话驱动单飞缓存与生命周期真源；`RuntimeRegistry` 作为 `SSHRuntimeAdapter` 唯一强持有真源（`PlatformCoordinator` / `BackgroundLifecycleManager` / `NetworkObserver` 均通过弱引用观察，消除四重强持有循环）。

---

## 3. 可替换终端运行时与统一文件系统架构（`MiniRuntimeSPI`）

### 3.1 零泄漏的核心协议簇

```swift
/// 纯业务语义的会话上下文：绑定会话 ID 与当前默认工作目录（POSIX 路径）
public struct RuntimeSessionContext: Sendable, Hashable {
    public let sessionID: SessionID
    public let workingDirectory: String // 默认 "/workspaces"
}

/// 不透明的跨运行时进程句柄（解决 POSIX PID 复用及无 PID 沙箱差异）
public struct ExecutionHandle: Sendable, Hashable, Codable {
    public let id: UUID
    public let runtimeID: RuntimeID
    public let sessionID: SessionID
}

public protocol ExecutionRuntime: Sendable {
    var descriptor: RuntimeDescriptor { get }
    var currentState: RuntimeState { get async }
    func subscribeState() -> AsyncStream<RuntimeState>

    func prepare() async throws
    func boot() async throws
    func suspend() async
    func resume() async throws
    func shutdown() async
    func reclaimMemory(urgency: MemoryUrgency) async

    func spawn(_ request: ExecRequest, in context: RuntimeSessionContext) async throws -> any RunningExecution
    func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem
    func releaseSession(_ sessionID: SessionID) async
}
```

#### 可选能力协议矩阵

| 协议层 | 可选协议 | 职责定义 | `RuntimeMicroterm`（`microterm-wasm`） | `RuntimeSSH`（`swift-nio-ssh`） |
| :--- | :--- | :--- | :---: | :---: |
| `MiniRuntimeSPI` | **`InteractiveTerminalRuntime`** | 分配独立 PTY 会话 | `guestd` MHRC `pty.open` + `hvc1` 逐流 credit 背压 | NIOSSH `pty-req` + Login Shell + `WindowChangeRequest` |
| `MiniRuntimeSPI` | **`MountableRuntime`** | 挂载宿主目录到 Guest 指定路径 | WASI 9P2000.L (`openat` + `O_NOFOLLOW`) | ✗（纯远端 SFTP v3） |
| `MiniRuntimeSPI` | **`SnapshotableRuntime`** | 保留用户数据的系统环境重置 / 快照 | 稀疏 `data.ext4` 重建 | ✗ |
| `MiniRuntimeSPI` | **`PortForwardCapable`** | 将运行时监听端口映射给宿主预览 | ✗ | `127.0.0.1:0` ↔ SSH `direct-tcpip` 隧道 |
| `MiniRuntimeSPI` | **`ContentSearchableRuntime`** | 远端原生内容检索加速（`fs_grep`） | ✗（本地直读） | 远端 `rg` / `grep` 直连检索 |
| `MiniRuntimeSPI` | **`RuntimeInstanceLifecycleReporting`** | 暴露启动世代与意外重启（OOM/WebContent 终止）事件 | ✓（供 `AgentOrchestrator` 注入一次性状态重置提示） | ✗ |
| App `Runtime/` | **`RuntimeEnvironmentManageable`** | 系统环境状态、磁盘占用、重置、`/tmp` 清理、`/root` 备份 | Debian 13 Trixie + `microterm/data.ext4` | ✗ |
| App `Runtime/` | **`PackageMirrorConfigurable`** | 包管理器镜像源配置 | Debian `trixie` (DEB822) / `pip` / `npm` | ✗ |
| App `Runtime/` | **`ContainerDNSConfigurable`** | 容器 DNS（Auto 跟随宿主 / Custom 自定义） | `LibLwIPNet` 静态网关 `10.0.2.2` + 运行中同步 `/etc/resolv.conf` | ✗ |
| App `Runtime/` | **`RuntimeStopReasonTrackable`** | 区分用户主动停机 / 后台挂起 / 重置 | ✓（用户停机前台不自动复活） | ✗ |

### 3.2 统一目录布局与双轨路径解析（`WorkspaceStorageLayout` & `GuestPathResolver`）

所有工具、LLM Prompt、检查点与 UI 均使用**标准 Linux POSIX 路径**：

| Guest Linux 路径 | 宿主持久化目录（`<AppSupport>/MiniHarness/`） | 挂载/桥接方式 | 生命周期与用途 |
| :--- | :--- | :--- | :--- |
| `/workspaces` | `workspaces/` | 9P2000.L 静态挂载 | 全部持久化工作区根目录（`Workspaces` 模式）；每个子文件夹即一个工作区 |
| `/workspaces/<name>` | `workspaces/<name>/` | 同上 | 用户创建的共享工作区目录（可重命名/删除；不再默认创建 `default` 目录） |
| `/var/harness/chats/<ownerID>/` | `harness/chats/<ownerID>/` | 9P2000.L（复用 `/var/harness`） | `Workspaces → Sessions` 模式的单会话隔离工作目录（由 `SessionWorkspaceBinding.isolated(ownerSessionID:)` 强类型锚定；删顶层会话自动清理；Fork 自动 APFS CoW 克隆并重写路径；支持双阶段原子升级 `Save as Workspace…` 迁入 `/workspaces/<name>`） |
| `/var/harness/attachments/<sid>/` | `harness/attachments/<sid>/` | 9P2000.L（复用 `/var/harness`） | 会话内导入的附件资源（随删除对话清理） |
| `/var/harness/offloads/<sid>/` | `harness/offloads/<sid>/` | 9P2000.L（复用 `/var/harness`） | 超长工具输出卸载日志（随删除对话清理） |
| *(宿主内部)* | `pure_chats.sqlite` | 宿主直读 | 独立 Pure Chat 数据库（WAL，与 Agent 会话及 Linux 运行时完全隔离） |
| *(宿主内部)* | `checkpoints/blobs/<2char>/<sha256>` | 宿主直读 | 全局内容寻址去重快照 Blob 池 |
| `/tmp`、`/etc`、`/root`、`/usr` 等 | `microterm/data.ext4`（Debian 13 Trixie） | `GuestVFSDelegate`（`MicrotermGuestVFSBridge`） | 完整本地 Linux 系统读写，与 `shell_exec` 100% 同步 |

**核心安全与一致性不变量**：
1. **iOS 宿主容器边界防护**：`GuestPathResolver` 在解析命中静态挂载表（`/workspaces`、`/var/harness`）的路径时，逐段执行 `lstat()` + `readlink()` + `realpath()`，允许工作区内部及跨工作区相对软链接，同时彻底阻断指向 iOS 宿主容器外部路径的符号链接逃逸与环路。
2. **共享工作区 vs 隔离会话生命周期**：
   - **共享工作区（`/workspaces/*`）**：删除对话仅清理 `harness/attachments/<sid>/` 与 `harness/offloads/<sid>/`，**绝不删除工作区文件夹**；重命名工作区会同步重映射所有绑定对话的 `workingDirectory`；删除工作区时，已绑定的空闲对话自动回退到 `/workspaces` 并保留对话历史。
   - **单会话隔离目录（`/var/harness/chats/<ownerID>/`）**：归属关系由强类型和类型 `SessionWorkspaceBinding.isolated(ownerSessionID:)` 持久锚定（SQLite Schema v2 `workspace_kind` + `isolated_owner_session_id` 列，解码期 fail-closed 严格校验，会话中途 `cd` 不导致身份漂移）；仅限本地 Linux 运行时 + Built-in Agent（远程 SSH/ACP 创建时 fail-closed 拒绝）；子代理自动继承父会话的 `ownerSessionID` 从而合法读写父目录且删除子代理绝不误删父目录；删除顶层隔离会话时自动清理其隔离目录；Fork 时自动 APFS CoW 克隆隔离目录并重写事件路径（含内联 Markdown 媒体链接）；支持双阶段原子 **`Save as Workspace…`** 升级为 `/workspaces/<name>`（单事务同步迁移主会话与全部子代理行，失败回滚磁盘移动）并关闭旧终端。
3. **原子写入**：宿主侧文件修改统一采用同目录临时文件 + `fsync` + 原子 `rename`（`AtomicFileWriter`）。

### 3.3 三类执行通道解耦
1. **短时命令（`shell_exec`）**：通过 `ExecutionRuntime.spawn()` 显式传入当前对话的 `workingDirectory`、环境变量与 `ExecStdinMode.null`（非交互命令原生绑定 `/dev/null`，ACP/MCP/探针等双向流显式声明 `.pipe`），以真实退出码、有界排空窗口与工具层硬截止预算判定结束，不依赖提示符正则解析。
2. **后台进程（`process_spawn` / `process_poll` / `process_kill`）**：由 `BackgroundProcessRegistry` 管理增量日志拉取、标准输入发送及会话/内存紧急回收。
3. **交互式 PTY 终端（`MiniTerminalUI`）**：通过 `InteractiveTerminalRuntime.openPTY()` 独立分配 PTY，既支持绑定到某个对话（LRU 缓存），也支持直接从工作区菜单以指定目录独立启动。

### 3.4 多运行时装配与路由（`RuntimeRegistry` & `AppContainer`）
- `AppContainer` 通过 `RuntimeRegistry` 统一解析 `RuntimeID`：正白名单路由 `RuntimeRoute` 将内置本地 ID（`.localMicroterm` 以及历史迁移的 `.legacyLocalISH`）映射至本地 `LocalSlot` 实例，将 `.ssh(hostID:)` 惰性映射至每台主机唯一的 `SSHRuntimeAdapter`，畸形或未知 ID 一律 fail-closed 返回 `.unsupported` 而绝不静默回退到本地。
- `LocalSlot` 维护持久化本地槽位、显式不可用降级原因 `fallbackReason`、准入状态 `LocalSlotPhase`（`.idle` / `.unavailable`）与单调递增 `generation` 计数器，通过单一 `localBroadcaster` 向 `WorkspaceStore`、`TerminalSessionManager` 与 `LinuxRuntimeViewModel` 广播状态。
- `PlatformCoordinator.attachLocalRuntime(_:)` 仅替换本地槽位观察引用，绝不卸载任何已挂载的远程 SSH 运行时。
- `SSHConfigStore` 以单文件 `ssh_config.json` 原子管理全局可复用 SSH 密钥库（`SSHKeyProfile`，私钥存储于 Keychain 并同步注册 `Redactor`，支持多主机共享引用与引用保护删除）、SSH 主机配置（`SSHHostProfile`，内嵌主机指纹、`.keyReference(keyID:)` / `.password(secretKey:)` 认证及**主机专属的 `acpAgents: [ACPAgentProfile]`**）及 SSH 工作区绑定；`SSHRemoteCLIProbe` 复用主机多路连接按非交互 SSH `PATH` 语义探测并自动发现远端 ACP CLI（支持 Homebrew / `~/.local/bin` / `~/.nvm` 等常见路径自动解析及 `npx` 伴随 CLI 精准判别）。
- 远程 SSH 会话的附件与 >16KB 工具输出卸载路径通过 `ExecutionRuntime.sessionStoragePaths(for:)` 写入探测得到的远端用户缓存目录（`$XDG_CACHE_HOME/miniharness` → `~/.cache/miniharness` → `/tmp/miniharness-<uid>`），不依赖本地 `/var/harness` 挂载。

---

## 4. 本地终端后端架构（`RuntimeMicroterm` · iOS 26+ 隔离 Linux 容器）

- **严格平台与资产门禁（`MicrotermAvailability`）**：显式要求 `#available(iOS 26.0, *)`、`MicrotermBridge.bundle`（2 层 WebKit 桥接：`host.html` + `host-coordinator.mjs` + `vm-worker.js` + `cpu-worker.js` + `datadisk-32g.mtsparse.gz`）、`MicrotermAssets.bundle`（由 `Scripts/prepare-microterm-assets.sh` 生成并全量校验 `manifest.json` 的 SHA-256），缺失或损坏严格 fail-closed。
- **模块化全本地宿主子系统（`App/MiniHarness/RuntimeMicroterm/` + `RuntimeWebKitPolicy/`）**：
  - `MicrotermAssetServer`：`127.0.0.1:0` 临时端口 + 常数时间 `/<sessionToken>/...` 路径能力令牌 + COOP/COEP/CORP/CSP + 256 KiB 分块流式 `FileHandle` 传输与 `206 Range`。
  - `MicrotermDualChannelTransport`：单一 `Bridge WS`（单监听端口），通过 1 字节外层前缀复用 `hvc0` 控制通道、`hvc1` 流数据通道与 `hostCall`（9P/磁盘/L2 网卡），严格校验 `Origin` + `Sec-WebSocket-Protocol` 与 MHRC v1 帧 CRC32。
  - `MicrotermSparseDiskStore`：面向 `microterm/data.ext4` 的 32 GiB APFS 稀疏块存储，具备世代隔离屏障与原子 `.tmp + fsync + rename` 种子初始化；默认客户机 RAM 统一为 1 GiB（`guestMemoryMiB = 1024`，`maxWasmPages = 20480`）。
  - `MicrotermWasiFSHandler`：WASI 9P2000.L 宿主文件处理器，持目录根 fd 通过 `openat`/`fstatat`/`unlinkat`/`mkdirat`/`renameat` + 逐段 `O_NOFOLLOW` 防符号链接逃逸。
  - `MicrotermL2NetworkProxy` & `LibLwIPNet.xcframework`：零 Go 纯 C99 零补丁 lwIP 2.2.1（通过 `ld -r -exported_symbol _mt_net_*` 隐藏内部符号），提供 L2 以太网 NAT、DHCP、DNS、Tailscale 路由钩子与解析前后双重 SSRF 防护（阻断回环、私有网段、云元数据、`10.7.0.0/24` 及 `lockdownd` 端口 `62078`）。
  - `MicrotermRunningExecution` & `MicrotermPTYSession`：拉模式独立 `stdout`/`stderr` credit 背压与 `guestd`（纯 C11 静态 AArch64 守护进程）MHRC v1 对接；当隔离 WebContent 进程因客户机 OOM 被 Jetsam 终止时，主 App 进程保持存活，`MicrotermRuntimeAdapter` 记录 `RuntimeInstanceLifecycleReporting` 意外重启并在下次工具调用时自动冷启恢复。
  - `WebKitRuntimeHost`：共享无状态 `WKWebView` 托管器，含 `mhDiag` 诊断通道、Scene/Window 激活自动重附着与确定性 5 步停机清理。
- **单一终端会话真源（`TerminalSessionManager`）**：会话终端（LRU 3）、工作区目录临时终端与 `/root` 终端全部收敛至 `TerminalSessionManager` + `InteractiveTerminalViewModel`（单飞 `connectTask` + 显式 `TerminalConnectionPhase`）+ `TerminalSheetContainer`，同步解析绝不出现 `nil` 转圈死锁。

---

## 5. Agent 与 Pure Chat 核心架构（`MiniAgentCore`）

### 5.1 独立纯对话切片（`PureChatEngine` & `PureChatStore`）
为满足日常高频问答、写作、翻译与多模型对比场景，同时避免触发本地 Linux 内核与 Agent 工具链开销，`MiniAgentCore/PureChat/` 实现了完全独立的纯对话引擎：
- **零工具 / 零运行时不变量**：`PureChatEngine`（Actor）仅编排 `LLMProvider`（复用 `LLMRetryingProvider` 重试与 SSE 流式解码）与 `Redactor`，请求固定发送 `tools: []` 与纯净消息历史（附带 KV-Cache 断点），零依赖 `ExecutionRuntime`、`ToolExecutionEngine`、`PolicyEngine`、`PlanStore` 或 `WorkspaceCheckpointStore`。
- **独立存储与中断恢复**：`PureChatStore` 使用独立 SQLite WAL 数据库 `pure_chats.sqlite`（`pure_chats` + `pure_chat_messages` 两张表），与 Agent `SessionStore` 彻底解耦；应用启动时自动对账将上次被系统强杀的 `.running` 轮次恢复为一致态，且支持纯消息级 **Rewind** 与 **Fork**（无文件快照负担）。
- **延迟草稿物化**：新建纯对话时在内存中维护临时草稿（Draft），直到用户发送首条消息时才原子落库，直接返回则自动丢弃，不产生空对话垃圾记录。

### 5.2 编排状态机与统一子代理架构（`AgentOrchestrator` & `SubagentCoordinator`）
- `AgentOrchestrator`（Actor）管理单会话生命周期（`idle` / `running` / `executingTools` / `paused` / `failed` / `cancelled`）、`PromptQueue` FIFO 排队、步骤边界暂停/恢复、硬取消以及 `workingDirectory` 实时同步（`setWorkingDirectory(_:)`）。
- `AgentSessionDriver` 暴露 3 项粗粒度语义能力 `AgentDriverCapabilities`（`managesLocalLLMConfig`、`supportsConversationBranching`、`supportsStepPauseResume`），UI 与 ViewModel 严格按能力多态门禁，彻底消除对 `AgentOrchestrator` 的具体类型强转。
- `DirectACPAgentDriver`（遵循 `ExternalAgentSessionDriver`）通过 `ACPStdioClient`（FIFO 顺序派发队列 + 请求超时/取消 + 16 MiB 单行保护 + 空闲断链通知）与 `ACPUpdateProjector`（分段式多步时间线保序 + 全缓冲区跨 chunk 脱敏 + 合法事件序）驱动标准 ACP CLI；支持单飞会话预热（已持久化与草稿 ACP 会话进入即连接、发送首条消息无缝复用）、线协议边界统一归一的 `configOptions`（`model` / `mode` / `thought_level` / 布尔开关 + `session/set_config_option` 动态切换）、真实 `usage_update` 上下文占用与 `session/prompt` Token 用量统计、`available_commands_update` 斜杠命令及标准 `resource_link` 附件块；`session/load` 期间隔离历史消息重放但保留会话元数据更新，失败时不静默清空 `external_session_id`，并支持显式 `reconnectSession()` / `resetRemoteSession()`。
- **一等子会话子代理（`MiniAgentCore/Subagent/`）**：
  - 子代理与主代理**共用同一套 `AgentOrchestrator` + `ContextEngine` 内核**，在 `SessionStore` 中作为带有 `parent_session_id` 外键（`ON DELETE CASCADE`）与 `subagent_role` 的一等子会话持久化，天然获得 KV-Cache、Epoch 自动压缩、重试、流式状态与 `resume_id` 多轮续跑能力。
  - 内置三类角色 Profile（`SubagentProfileCatalog`）：`explore`（严格只读代码检索）、`general`（完整读写 + `shell_exec` + MCP 执行者）、`plan`（严格只读架构规划）；全角色严格禁止递归嵌套（`maxDepth = 1`，排除 `subagent` 与 `plan_update`）。
  - 主代理通过单工具 `subagent` 同步委派，单轮并发发出多个 `subagent` 调用即在 `SubagentCoordinator` 并发限流（默认 3，Settings 可调 1–6）内并行 Fan-out；通过 `SharedPathLockCoordinator` 实现跨代理规范化文件路径公平读写锁（数学无死锁），并以舱壁隔离（Bulkhead）收敛子代理级步数耗尽/循环熔断/模型错误。
  - 支持 `SubagentModelResolver` 按角色绑定独立模型（默认继承父会话模型）；UI 层通过独立的 `SubagentProgressChannel` 零 `reloadData()` 原地刷新双行子代理卡片，点击卡片可下钻只读 `SubagentTranscriptView`（100% 复用 `ChatTranscriptCollectionView`，支持运行中实时观看与重启后回看历史）。

### 5.3 KV-Cache 友好的上下文治理（`ContextEngine`）
1. **不可变静态前缀（Static Prefix）**：`System Prompt`（含 POSIX 路径与当前环境摘要）+ `RuntimeDescriptor` + 稳定排序 `Tool Schemas` 在整个 Epoch 内字节级恒定，并自动放置滚动 Prompt Cache 断点。
2. **易变状态尾部注入**：当前 `workingDirectory`、活跃后台进程摘要、最新 `PlanStore` 清单、内存水位提示统一追加在最新 Turn 尾部，绝不污染静态前缀。
3. **超长输出卸载**：超过 16KB 的工具输出先经 `Redactor` 脱敏再写入 `/var/harness/offloads/<sessionID>/<callID>.log`，历史中仅保留头尾摘要与路径引用。
4. **离散水位 Epoch Compaction**：到达上下文高水位（78%）时执行一次性结构化压缩，保留 `PlanStore` 与产物路径，开启全新缓存周期。

### 5.4 统一工具执行引擎与检查点（`ToolExecutionEngine` & `WorkspaceCheckpointStore`）
- **并发特征分级**：`readOnly` 受内存水位上限并发、`workspaceMutating` 按规范化路径（含符号链接目标宿主路径）串行、`exclusive` 会话内串行。
- **Read-Before-Edit 乐观锁**：以规范化宿主路径/Guest 路径为锁键记录 `(sha256, mtime)`，外部变更触发 `staleFileConflict` 引导模型重读自愈。
- **全局去重快照、跨目录 Rewind 与 Fork**：
  - 文件变更前后的内容以 SHA-256 存入全局 `checkpoints/blobs/<2char>/<sha256>`，事件记录标准 POSIX `path`。
  - 原子 **Rewind** 通过 `SessionFileSystem` 同时回滚 SQLite 事件与受影响文件（覆盖跨工作区、隔离目录及 `/tmp` 等 Linux 路径），校验失败时完整回滚磁盘变更。
  - **Fork** 针对共享工作区零目录拷贝、仅复制事件日志并复用全局内容寻址 Blob；针对单会话隔离目录（`/var/harness/chats/<sid>/`）则克隆隔离目录并自动重映射事件与检查点中的路径引用。

### 5.5 自治执行、确定性硬护栏与脱敏体系（`PolicyEngine` & `Redactor`）
MiniHarness 全面废除低效的交互式人工弹窗审批（移除 `ApprovalBroker` 与所有审批 UI），在本地 Microterm、远程 SSH 内置代理与外部 ACP CLI 间收敛为统一的 **「自治执行 + 确定性硬护栏」** 模型：
- **确定性二元决策（`.allow` / `.deny`）**：`PolicyEngine` 仅评估是否触发不可逆灾难边界，永不挂起等待人工点击。
  - **复合命令全量解析**：词法拆解 `|`、`&&`、`||`、`;`、`$(...)`、重定向等子句，解析 `~` 依赖运行时真实 `homeDirectory`。
  - **灾难性自毁硬拒绝**：根目录递归销毁（`rm -rf /`、`rm -rf /*`）、裸块设备写入（`/dev/*`，放行 `/dev/null|stdout|stderr`）、Fork 炸弹。
  - **跨会话隔离目录硬边界**：基于 `SessionWorkspaceBinding` 强类型判定：仅 `.isolated(ownerSessionID:)` 主会话及其继承同一 `ownerSessionID` 的一等子代理放行访问 `/var/harness/chats/<ownerID>`；共享会话、其他隔离会话对任意隔离目录的读写，以及任何会话对 `/var/harness/chats` 容器根目录本身的读写/枚举（防 UUID 泄漏）一律硬拒绝。
- **密钥隔离与双轨脱敏**：凭据（LLM API Key、SSH 密码/私钥、MCP 凭据、ACP `secretEnvKeys`）全部存于 iOS Keychain；`Redactor` 支持注册与反注册（`unregisterSecret`），以精确值 + 正则双轨覆盖工具输出、ACP 全量流缓冲区、事件库、Pure Chat 库与崩溃面包屑。

### 5.6 事件溯源存储（`SessionStore` · SQLite WAL）
- `session_events`（10 类不可变事件，含 `.workspaceChanged`、`.runtimeSwitched`、`.compactionEpoch` 等，`ToolResultRecord` 附带脱敏可选 `metadata` 持久化子代理调用归属与用量统计）+ `session_projections`（SQLite Schema v2 物化摘要表，包含 `parent_session_id`、`subagent_role`、`workspace_kind`、`workspace_id`、`isolated_owner_session_id`、`agent_driver_id`、`external_session_id` 列，并按 `runtimeID` 隔离 `remapWorkingDirectory`（自动跳过 `.isolated` 会话）与 `FileEditGuard`/`SharedPathLockCoordinator` 锁键，防止本地与远程同路径碰撞）。
- 支持 `childSessions(for:)`, `listSessions(includeSubagents:)`, `updateWorkingDirectory(_:for:appendEvent:)`, `updateExternalSessionID(_:for:)`, 原子升级 `promoteIsolatedSession(_:toWorkspaceID:toRootDirectory:)` 与工作区重命名/删除时的按运行时隔离 `remapWorkingDirectory(from:to:runtimeID:newWorkspaceID:collapseSubpaths:)`。

---

## 6. 原生交互终端与表现层架构

### 6.1 运行时无关的原生终端（`MiniTerminalUI`）
- `ANSIParser`（VT100 / xterm-256 / TrueColor / 跨块 UTF-8 增量解码）→ `TerminalBuffer`（有界环形回滚 + 脏行位图 + 文本选区）→ CoreText 增量绘制视图 + 移动端快捷辅助键盘栏。

### 6.2 纯 UIKit 根壳与共享 Liquid Glass 消息流
- **纯 UIKit 应用入口与导航真源（`App/MiniHarness/UI/Shell/`）**：
  - `MiniHarnessAppDelegate` / `MiniHarnessSceneDelegate` 直接在 `UIWindow` 上挂载 `RootTabBarController`（基于 iOS 26 原生 `UITab` 与 `UISearchTab` + 每 Tab 独立 `UINavigationController`），彻底移除 SwiftUI 根壳包裹与双向路径镜像。
  - `AppSessionCoordinator`（`@MainActor @Observable`）统一编排 `PureChatViewModel`、`WorkspaceStore`、`SettingsAndDiagnosticsViewModel` 与 `TerminalSessionManager`（LRU 最多 3 个活跃终端，并单向订阅 `RuntimeRegistry` 在 SSH 主机断开/删除时自动驱逐死终端）；SSH 主机指纹校验采用 OpenSSH `accept-new` 策略（首次连接自动固定，后续指纹变化硬拦截 `hostKeyMismatch`）。
  - **状态真源解耦**：`AppGlobalStatusProjection` 仅承载本地 Linux Runtime 状态（供 `Settings > Linux Runtime` 独占）与 Built-In LLM 状态；`SessionDetailProjection` 独立承载当前会话的 `sessionRuntimeState`、`sessionRuntimeDescriptor`、`driverCapabilities` 与 `externalSessionState`（ACP 模型/模式/思考深度/上下文占用/斜杠命令），切到 SSH 会话绝不污染全局设置页，外部 ACP 会话无需配置 Built-In LLM Key 即可直发，并通过 `ACPSessionConfigSheet`、`ACPSessionInspectorSheet` 与 `ACPSlashCommandSuggestionStrip` 提供原生交互控制。
  - `PureChatDetailViewController` 与 `WorkspaceDetailViewController` 在 `pushViewController` 前同步配置 `hidesBottomBarWhenPushed = true`、双行 `ChatNavigationTitleView` 与原生 `UIBarButtonItem`/`UIMenu`，实现进入会话零闪烁、右滑返回同步恢复底栏（含 iOS 26 首次侧滑返回 `tabBar` 透明度预热）。
- **四 Tab 原生架构**：
  1. **`Chats` Tab（独立 Pure Chat 主入口）**：按时间分段（`Today` / `Yesterday` / `Previous 7 Days` / `Previous 30 Days` / `Earlier`）展示纯对话列表，支持新建草稿延迟落库、流式 Markdown / 思考过程、顶部一键切模型与消息级 Timeline Rewind/Fork；停留在 `Chats` Tab 时不启动任何本地 Linux 内核。
  2. **`Workspaces` Tab（Agent 工作台 · 顶部 `.principal` 原生 `Sessions` / `Workspaces` 分段切换）**：
     - **`Sessions` 模式（默认）**：OpenMinis 风格单会话隔离 Agent 对话（`/var/harness/chats/<ownerID>`），按 `ConversationTimeBucket` 时间分组、一键新建（首消息延迟落库，文件浏览器与终端按需物化目录并锁定根目录边界与零 UUID 面包屑）、支持直接浏览文件/打开终端，以及双阶段原子 **`Save as Workspace…`** 升级为持久化共享工作区。
     - **`Workspaces` 模式**：Codex 风格按本地 `/workspaces/*` 与远程 SSH 目录分组（`WorkspaceSessionGroup`，严格过滤隔离会话），每个工作区为独立可折叠 `Section`（折叠状态持久化），按「正在执行 → 最近活跃 → 空工作区」排序；组头提供一键 `+` 与 `···` 菜单（`New Chat Here`、`Browse Files`、`Open Terminal`、非默认目录重命名/删除）；空工作区始终可见。
  3. **`Settings` Tab**：多服务商实例与 `/v1/models` 模型发现、Keychain 密钥管理、统一的 **Linux Runtime**（本地 Debian 13 生命周期、系统环境存储与重置、包镜像源、容器 DNS，以及 Root Shell 与 `/` 文件浏览器）、**SSH Hosts**（原生详情页、保存前直测连接、菜单式心跳保活、端口转发、**主机专属 ACP CLI 一键扫描/校验/编辑**与主机指纹重置）、**SSH Keys**（全局可复用 Ed25519 密钥生成/导入、公钥与 `authorized_keys` 一键复制）、多语言（English / 简体中文，String Catalog 全量覆盖）、资源水位与诊断日志。
  4. **`Search` Tab（`UISearchTab` + 原生 `UISearchController`）**：统一跨库搜索 **Pure Chats** 与 **Workspaces / SSH / ACP 会话**（匹配标题、消息摘要、本地/远程工作区名、SSH 主机名与 ACP 代理名），结果按类别分区并附带 SSH/ACP 徽章展示。
- **共享 UIKit Liquid Glass 消息流（`App/MiniHarness/UI/Transcript/`）**：
  - Pure Chat 与 Agent Workspace 共用基于 `UICollectionView` 的 `ChatTranscriptViewController`、`MarkdownBlockCompiler`、`CodeSyntaxHighlighter` 与 `MathFormulaRasterizer`（`swiftui-math`）。
  - 采用 Apple HIG Liquid Glass 视觉语言：消息流向上延伸至顶部导航栏下方并注册 `contentScrollView(for: .top)`，原生呈现 iOS 26 顶部 Liquid Glass 滚动边缘模糊与折射；配合悬浮 Liquid Glass Composer、可折叠思考块、单行工具执行胶囊（仅 Agent 模式）、Files & Diff 审查、Timeline Rewind/Fork 与交互式终端。

---

## 7. iOS 平台基础设施与可靠性架构

- **WebContent OOM 进程隔离与被动缓存回收**：`RuntimeMicroterm` 运行在独立 `WKWebView` WebContent 进程中（1 GiB 客户机内存上限），客户机超限 OOM 仅终止 WebContent 而不带崩主 App 或中断 Agent 编排；`PlatformCoordinator` 收到 `UIApplication.didReceiveMemoryWarningNotification` 时通知活跃运行时执行被动内存回收，绝不中断终端或 Agent 执行。
- **正交后台保活、真实 TTS 朗读与自定义灵动岛**：
  - `IdleTimerLease` 作为 `UIApplication.shared.isIdleTimerDisabled` 的唯一写入者，通过多 Owner 租约防止前台长任务与朗读期间锁屏中断；
  - `AudioSessionCoordinator` 在独立串行队列按优先级仲裁 `AVAudioSession`（`.replyTTS` > `.backgroundKeepAlive`），驱动 `BackgroundAudioSpeechService` 的真实 `AVSpeechSynthesizer` 朗读与按需静音音频通道（60s 空闲宽限 + 打断/路由自愈）；
  - `ContinuedProcessingCoordinator` 在 iOS 26+ 独立维护 `BGContinuedProcessingTask`（通配符唯一 ID + 滚动进度心跳），零定位权限解决后台灵动岛刷新与音频打断续命；
  - `ExecutionActivityTracker` 统一聚合 `AgentOrchestrator`、`DirectACPAgentDriver` 与 `PureChatEngine` 活跃态，驱动 `AgentLiveActivityManager`（`MiniHarnessLiveActivityExtension` 锁屏/灵动岛）与完成/失败/暂停本地通知；
  - `BackgroundLifecycleManager` 保持长时后台断言与有限 `beginBackgroundTask` 严格互斥，宽限期完整纳入活跃外部 ACP 驱动，并记录进后台前处于 `.ready` 的本地/SSH 运行时以便回前台时统一触发 `runtime.resume()`（含 SSH 主动探活）。
- **`Diagnostics`**：脱敏 `CrashBreadcrumbs`、`HangDetector` 主线程卡顿看门狗与 `DEBUG` 专用本地鉴权 Debug JSON-RPC。

---

## 8. 代码模块拓扑与依赖规范

项目采用 **“1 个本地 Swift 6 Package + 1 个 iOS App 工程”** 拓扑：

```text
MiniHarness/
├── LICENSE                                  # GPLv3
├── README.md / README.zh-CN.md / README.ja.md
├── docs/
│   └── ARCHITECTURE.md                      # 系统架构设计文档
├── MiniHarnessKit/                          # [本地 Swift 6 Package · 3 个生产 Target + 1 个测试辅助 Target]
│   ├── Package.swift
│   ├── Sources/
│   │   ├── MiniRuntimeSPI/                  # [Target 1 · 零外部依赖] 运行时协议、WorkspaceStorageLayout、GuestPathResolver、MountedRuntimeFileSystem、AtomicFileWriter
│   │   ├── MiniAgentCore/                   # [Target 2 · 仅依赖 SPI] PureChat、Orchestrator (AgentSessionDriver / AgentOrchestrator)、ACP (DirectACPAgentDriver / ACPStdioClient / ACPUpdateProjector)、PlanStore、Subagent、ContextEngine、ToolExecutionEngine、PolicyEngine (确定性硬护栏)、WorkspaceCheckpointStore、SecretVault、SessionStore (SQLite WAL)、LLMProvider
│   │   ├── MiniTerminalUI/                  # [Target 3 · 仅依赖 SPI] ANSIParser、TerminalBuffer、TerminalCanvasView、AccessoryBar
│   │   └── MiniRuntimeTesting/              # [测试辅助 Target · 严禁正式 App 依赖] InMemoryMockRuntime、RuntimeContractTestSuite
│   └── Tests/
│       ├── MiniRuntimeSPITests/             # 协议、静态挂载/符号链接防护、旧会话迁移、UTF-8 与多播流单测
│       ├── MiniAgentCoreTests/              # PureChat、编排、KV-Cache、策略模式、SQLite 迁移、跨目录/隔离目录检查点与子代理单测
│       └── MiniTerminalUITests/             # ANSI 状态机、环形缓冲与终端控制器单测
├── App/
│   ├── MiniHarness.xcodeproj                # iOS App 主工程（引用 MiniHarnessKit + LibLwIPNet.xcframework + LibTailscale.xcframework）
│   ├── MiniHarness/
│   │   ├── App/                             # MiniHarnessAppDelegate/SceneDelegate、AppContainer 装配根、SessionDriverRegistry、WorkspaceModels、WorkspaceDirectoryStore、LLMProfileStore、ModelMetadataCatalogStore
│   │   ├── Runtime/                         # 统一运行时调度与环境管理层：RuntimeRegistry、RuntimeManagementProtocols、RuntimeFactory、MirrorConfigurationStore、ContainerDNSSettings
│   │   ├── RuntimeMicroterm/                # 本地内核（iOS 26+ 隔离 Linux 7.4 容器）：MicrotermAvailability、MicrotermAssetServer、MicrotermDualChannelTransport、MicrotermL2NetworkProxy、MicrotermSparseDiskStore、MicrotermWasiFSHandler、MicrotermRunningExecution、MicrotermPTYSession、MicrotermGuestVFSBridge、MicrotermRuntimeAdapter
│   │   ├── RuntimeWebKitPolicy/             # 纯策略复用层：WebKitRuntimeHost、WebKitHTTPAssetPolicy、LoopbackSSRFGuard、HostPathSecurityPolicy、GenerationGate、BoundedCreditLedger
│   │   ├── RuntimeSSH/                      # 原生远程后端（apple/swift-nio-ssh）：SSHRuntimeAdapter、SSHConnectionManager、SSHCommandExecution、SSHSFTPClient、SSHSessionFileSystem、SSHPTYSession、SSHPortForwarder、SSHRemoteCLIProbe、SSHConfigModels、SSHConfigStore (SSHKeyCodec)
│   │   ├── Platform/                        # PlatformCoordinator、PlatformTelemetry、BackgroundLifecycleManager、NetworkObserver
│   │   ├── Diagnostics/                     # PerfTrace、CrashBreadcrumbs、HangDetector、Debug JSON-RPC
│   │   ├── UI/                              # Shell (纯 UIKit RootTabBarController / AppSessionCoordinator / DetailVCs)、PureChat、Transcript、Theme、Projection、ViewModels (含 TerminalSessionManager)、Views (含 SSH / 主机专属 ACP 视图)
│   │   └── Resources/                       # Localizable.xcstrings (en + zh-Hans)、MicrotermBridge.bundle 与打包资源
│   └── MiniHarnessTests/                    # iOS Simulator & 真机测试（含 RuntimeSSHTests、MicrotermRuntimeTests、MicrotermProtocolModelTests、RuntimeRegistryLocalSwitchingTests、表现层与平台治理）
└── Scripts/                                 # LibLwIPNet.xcframework、LibTailscale.xcframework、MicrotermAssets.bundle (prepare-microterm-assets.sh) 与架构/本地化边界校验脚本
```

### 模块依赖矩阵

| Target / 模块 | `MiniRuntimeSPI` | `MiniAgentCore` | `MiniTerminalUI` | `MiniRuntimeTesting` | Runtime 后端（`RuntimeMicroterm` / `RuntimeSSH`） |
| :--- | :---: | :---: | :---: | :---: | :---: |
| `MiniRuntimeSPI` | — | ✗ | ✗ | ✗ | ✗ |
| `MiniAgentCore` | ✓ | — | ✗ | ✗ | ✗ |
| `MiniTerminalUI` | ✓ | ✗ | — | ✗ | ✗ |
| `MiniHarness` iOS App | ✓ | ✓ | ✓ | ✗（门禁强制） | ✓（由 `RuntimeRegistry` / `AppContainer` 注入） |
| `*Tests` 测试 Target | ✓ | ✓ | ✓ | ✓ | ✓（Simulator / 真机集成测试） |
