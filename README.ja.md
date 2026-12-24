<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/app-icon-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/app-icon-light.png">
  <img src="docs/assets/app-icon-light.png" alt="MiniHarness App Icon" width="128" height="128">
</picture>

# MiniHarness

AI チャット、ローカル Linux、リモート SSH エージェントを 1 つにまとめたオープンソースの iOS アプリです。

<br>

[![TestFlight ベータに参加](https://img.shields.io/badge/TestFlight-パブリックベータに参加-0A84FF?style=for-the-badge&logo=apple&logoColor=white)](https://testflight.apple.com/join/W7WUxaxh)
&nbsp;
[![Web サイト](https://img.shields.io/badge/Website-miniharness.online-1D1D1F?style=for-the-badge&logo=safari&logoColor=white)](https://miniharness.online)
&nbsp;
[![Telegram コミュニティ](https://img.shields.io/badge/Telegram-コミュニティに参加-26A5E4?style=for-the-badge&logo=telegram&logoColor=white)](https://t.me/miniharness)

<br>

[English](README.md) · [简体中文](README.zh-CN.md) · **日本語**

[![Platform](https://img.shields.io/badge/Platform-iOS%2026%2B-0A84FF?style=flat-square&logo=apple&logoColor=white)](#ローカルとリモートのランタイム)
[![Swift](https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white)](MiniHarnessKit/Package.swift)
[![License](https://img.shields.io/badge/License-GPLv3-2EA043?style=flat-square)](LICENSE)

[TestFlight で試す](#testflight-で試す) · [できること](#できること) · [ランタイム](#ローカルとリモートのランタイム) · [アーキテクチャ](#アーキテクチャ) · [ソースからビルド](#ソースからビルド) · [ライセンス](#ライセンスと謝辞)

</div>

---

## TestFlight で試す

Xcode なしでそのまま iPhone にインストールできます。

- **インストール**: [TestFlight ベータに参加](https://testflight.apple.com/join/W7WUxaxh)（**iOS 26+** 対応 iPhone が必要です）。
- **自分の API キーを使う**: **設定 → AI プロバイダ** に OpenAI / Anthropic / Gemini 互換のエンドポイントとキーを入力します。キーは端末の iOS キーチェーンにのみ保存されます。
- **コミュニティ**: 質問や不具合報告は [Telegram グループ (`t.me/miniharness`)](https://t.me/miniharness) へどうぞ。

---

## できること

普段の AI チャットと、ローカル Linux やリモート SSH サーバー上の開発作業を 1 つのアプリで切り替えられます。チャットだけ使う間は Linux ランタイムを起動しないため軽く動き、コマンド実行やコード編集が必要になったら「Workspaces」タブを使います。

### チャット（`Chats` タブ）
- ローカル Linux から独立した専用 SQLite ストレージで素早く起動します。
- 会話の分岐（編集・再生成・巻き戻し・フォーク）、画像やファイルの添付、会話ごとの未送信下書き保存に対応しています。
- **OpenAI Chat Completions**、**OpenAI Responses API**、**Anthropic Messages**、**Google Gemini** に直接対応し、推論ストリーム、Prompt Cache、モデル自動取得が使えます。

### ローカル＆リモート開発ワークベンチ（`Workspaces` タブ）
- **2 つの使い方**:
  - **Sessions**: セッションごとに独立したフォルダ（`/var/harness/chats/<id>`）で気軽に開始でき、後から共有ワークスペースに昇格できます。
  - **Workspaces**: 継続的に使うローカルプロジェクト（`/workspaces/<name>`）やリモート SSH ディレクトリを管理します。
- **内蔵エージェント & 外部 ACP CLI**:
  - 内蔵エージェントはローカル Linux でも素の SSH サーバーでもリモート側への追加インストールなしで動きます。
  - `opencode acp`、`claude-agent-acp`、`codex-acp`、`gemini --experimental-acp` などの外部 ACP CLI にも stdio JSON-RPC で直接接続できます。
- **安全対策と巻き戻し**: 破壊的コマンドやセッション間越境を防ぐ決定論的ハードガードレール、シークレットの自動マスク、ツールループ防止、チェックポイントによる複数ターンの巻き戻し・フォークを備えています。
- **グローバルローカル環境変数**: **設定 → 環境変数** で一度設定すれば（秘密情報はキーチェーン保存）、ローカル Linux コンテナ全体に反映されます。

### アプリ内蔵 Tailscale / Headscale（システム VPN 不要）
- アプリ内で独立したユーザー空間 Tailscale ノード（`tsnet`）を動かすため、iOS のシステム Tailscale アプリをオンにする必要がありません。Clash / Surge / Shadowrocket / Stash など他の VPN・プロキシアプリとそのまま共存します。
- 公式 Tailscale のブラウザ SSO と自前 **Headscale**（Control URL・Pre-Auth Key）、Exit Node に対応しています。
- アプリ全体で透過的に使えます（設定からいつでも直結に切り替え可能）:
  - **SSH / ACP**: ホストごとに `Auto / Direct / Tailscale` を選択でき、鍵不要の **Tailscale SSH** や Tailnet デバイスからのワンタップ追加に対応。
  - **AI プロバイダ・MCP・Web 取得**: Tailnet 内のホスト（自宅の Ollama / vLLM やプライベート MCP など）だけ Tailscale 経由にし、一般の通信は直結のまま保ちます。
  - **ローカル Linux コンテナ**: Microterm 内で環境変数ハックなしで `100.x.x.x` や `*.ts.net` に直接アクセスできます。

### MCP・Web ツール・iOS 体験
- **MCP**: Streamable HTTP、Legacy SSE、ローカルコンテナ内 `stdio` サーバー、OAuth 2.1 + PKCE に対応。
- **内蔵 Web・ブラウザ**: ループバック・プライベート IP・クラウドメタデータへの SSRF 遮断を備えた Web 検索、ページ取得、エージェントが操作できる内蔵 `WKWebView` ブラウザを搭載。
- **ネイティブ UI**: iOS 26 Liquid Glass 対応の UIKit シェル、高速な `UICollectionView` トランスクリプト（Markdown・コードハイライト・[`swiftui-math`](https://github.com/gonzalezreal/swiftui-math) 数式表示）、推論・ツール実行のまとめ表示、iOS 26 `BGContinuedProcessingTask` によるバックグラウンド継続、コンテナ DNS 同期、ミラー速度計測、英語・簡体字中国語 UI。

---

## ローカルとリモートのランタイム

ローカル Debian 13 コンテナは独立した隔離プロセス（ゲスト RAM 1 GiB）で動作するため、ゲスト側 OOM でアプリ本体や実行中のエージェントが落ちることなく必要に応じて自動コールドブート復旧します。`/workspaces` と `/var/harness` をホストと共有するため、システムディスクを初期化しても作業ファイルは消えません。

| | `RuntimeMicroterm`（ローカル） | `RuntimeSSH`（リモート） |
| :--- | :--- | :--- |
| **OS 要件** | iOS 26+ | iOS 26+ |
| **バックエンド** | [`microterm.dev`](https://microterm.dev/)（隔離 `WKWebView` 内の Linux 7.4、ゲスト RAM 1 GiB、OOM 自動復旧） | [`swift-nio-ssh`](https://github.com/apple/swift-nio-ssh) + `NIOTransportServices` |
| **環境** | Debian 13 Trixie Slim（読み取り専用イメージ + 32 GiB スパース `data.ext4`） | 任意の Linux / Unix SSH ホスト |
| **ファイル共有** | WASI 9P2000.L（シンボリックリンク越境防止付き） | バイナリ SFTP v3 |
| **ネットワーク** | 純 C99 `LibLwIPNet`（lwIP 2.2.1 L2 NAT・ICMP・複数 DNS 切替・Tailscale ルーティング・SSRF/ループバック保護） | 多重化 SSH、`direct-tcpip` 転送、Tailscale SOCKS5 / Tailscale SSH |
| **ミラー設定** | Debian `trixie`（DEB822）/ `pip` / `npm` | — |

---

## アーキテクチャ

コアロジックは UIKit や WebKit に依存しない純粋な Swift 6 パッケージ `MiniHarnessKit` にまとめており、シミュレータなしで macOS 上で直接テストできます。iOS アプリ側で各ランタイム、Tailscale ブリッジ、プラットフォーム機能、UI を接続しています。

```mermaid
flowchart TB
    subgraph UI["iOS UI (UIKit シェル + SwiftUI / Liquid Glass)"]
        Shell["Chats · Workspaces · Settings · Search"]
    end

    subgraph Core["MiniHarnessKit (Pure Swift 6)"]
        Pure["PureChatEngine & PureChatStore"]
        Agent["AgentOrchestrator · DirectACPAgentDriver"]
        Tools["MCPManager · PolicyEngine · Checkpoints · LLM Providers"]
        SPI["MiniRuntimeSPI"]
    end

    subgraph App["iOS アプリ ランタイム＆ネットワーク"]
        Reg["RuntimeRegistry (ローカル Microterm + N SSH)"]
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

詳しい設計と不変条件は [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) を参照してください。

---

## ソースからビルド

### 前提ツール

- **macOS** + **Xcode 26+**（iOS 26+ SDK）
- **Go**（1.24+、`LibTailscale.xcframework` のビルドに必要）

```bash
# 1. リポジトリをクローン
git clone https://github.com/xekleey/MiniHarness.git
cd MiniHarness

# 2. Microterm ネットワークスタックと Debian 13 アセットを準備
./Scripts/build-lwip-net-xcframework.sh
./Scripts/prepare-microterm-assets.sh

# 3. 内蔵 Tailscale 静的フレームワークをビルド
./Scripts/build-tailscale-xcframework.sh
```

`App/MiniHarness.xcodeproj` を Xcode で開き、`MiniHarness` ターゲットの **Signing & Capabilities** で開発者チームを選択して実行します。

---

## テスト

```bash
./Scripts/check-package-boundaries.sh
./Scripts/check-localization.sh
swift test --package-path MiniHarnessKit --no-parallel
```

---

## コントリビューション

日々の開発はプライベートリポジトリで行い、リリース時にこちらへ同期しています。バグ報告や要望は **GitHub Issues** または **[Telegram グループ (`t.me/miniharness`)](https://t.me/miniharness)** でお待ちしています。

---

## ライセンスと謝辞

MiniHarness は **[GPLv3](LICENSE)**（**[App Store 配布例外条項](LICENSE.IOS)** 付き）で公開しています。依存関係の一覧は [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) を参照してください。

主な利用コンポーネント:
- [Microterm / TinyARM](https://microterm.dev/)（ランタイム Apache-2.0 / Linux 7.4 カーネル GPL-2.0-only）・[lwIP](https://savannah.nongnu.org/projects/lwip/)（BSD-3-Clause）— ローカル Debian 13 隔離コンテナランタイムと純 C99 L2 ネットワーク。
- [Tailscale (`tsnet`)](https://github.com/tailscale/tailscale)（BSD-3-Clause）— アプリ内蔵ユーザー空間 Tailscale / Headscale クライアント。
- [`apple/swift-nio`](https://github.com/apple/swift-nio)・[`apple/swift-nio-ssh`](https://github.com/apple/swift-nio-ssh)・[`apple/swift-nio-transport-services`](https://github.com/apple/swift-nio-transport-services)（Apache-2.0）— SSH、SFTP v3、ポートフォワーディング。
- [`gonzalezreal/swiftui-math`](https://github.com/gonzalezreal/swiftui-math)（MIT）— 数式レンダリング。
