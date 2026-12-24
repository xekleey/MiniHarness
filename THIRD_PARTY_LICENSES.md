# Third-Party Licenses

MiniHarness bundles, links, or depends on the following third-party open-source components. Versions reflect the current pinned source tree and scripts.

## Native & Runtime Components

| Component | Version / Source | License | Notes |
| :--- | :--- | :--- | :--- |
| [TinyARM & Microterm](https://microterm.dev/) (`RuntimeMicroterm`) | `v1.7.5-microterm-2.0.8` (fetched with SHA-256 verification by `Scripts/prepare-microterm-assets.sh`) | TinyARM / Microterm runtime & JIT: **Apache-2.0**; Linux 7.4 guest kernel: **GPL-2.0-only** | Never linked into the native app binary; packaged into standalone read-only `MicrotermAssets.bundle` and executed inside an isolated iOS 26+ `WKWebView` WebContent process |
| [Debian 13 (Trixie Slim)](https://www.debian.org/) rootfs (for `RuntimeMicroterm`) | `trixie` (`arm64`, built/bundled via `Scripts/prepare-microterm-assets.sh`) | Aggregate of DFSG-compliant licenses (glibc **LGPL-2.1+**, GNU Bash **GPL-3.0+**, coreutils **GPL-3.0+**, APT **GPL-2.0+**) | Read-only Debian 13 Slim image (`distro/debian-trixie.img`) paired with host-backed sparse `data.ext4` overlay |
| [lwIP](https://savannah.nongnu.org/projects/lwip/) (`LibLwIPNet.xcframework`) | `STABLE-2_2_1_RELEASE` (`2.2.1`, built unmodified by `Scripts/build-lwip-net-xcframework.sh`) | **BSD-3-Clause** | Zero-patch pure C99 user-mode TCP/IP stack powering `RuntimeMicroterm`'s local offline L2 NAT/DHCP/DNS engine (zero Go runtime) |
| [Tailscale `tsnet`](https://tailscale.com/) (`LibTailscale.xcframework`) | Built via `Scripts/build-tailscale-xcframework.sh` | **BSD-3-Clause** | Userspace Tailscale/Headscale networking engine for reaching tailnet SSH hosts, MCP servers, and endpoints without VPN extensions |

## iOS — Swift Package Manager Dependencies

Pinned in `App/MiniHarness.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`:

| Package | Version | Repository | License |
| :--- | :--- | :--- | :--- |
| `swift-nio` | `2.106.1` | https://github.com/apple/swift-nio | **Apache-2.0** |
| `swift-nio-ssh` | `0.15.5` | https://github.com/apple/swift-nio-ssh | **Apache-2.0** |
| `swift-nio-transport-services` | `1.28.1` | https://github.com/apple/swift-nio-transport-services | **Apache-2.0** |
| `swift-crypto` | `3.15.1` | https://github.com/apple/swift-crypto | **Apache-2.0** |
| `swift-asn1` | `1.8.1` | https://github.com/apple/swift-asn1 | **Apache-2.0** |
| `swift-atomics` | `1.3.1` | https://github.com/apple/swift-atomics | **Apache-2.0** |
| `swift-collections` | `1.7.8` | https://github.com/apple/swift-collections | **Apache-2.0** |
| `swift-system` | `1.9.1` | https://github.com/apple/swift-system | **Apache-2.0** |
| `swiftui-math` | `0.1.0` | https://github.com/gonzalezreal/swiftui-math | **MIT** |
