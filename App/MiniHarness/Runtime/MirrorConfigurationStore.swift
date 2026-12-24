import Foundation
import os

// MARK: - Mirror Catalog Models

enum MirrorCategory: String, CaseIterable, Identifiable, Sendable, Codable {
    case alpine
    case debian
    case pip
    case npm

    var id: String { rawValue }

    /// Absolute guest POSIX path inside the Linux rootfs for this package manager's config file.
    var guestConfigPath: String {
        switch self {
        case .alpine: return "/etc/apk/repositories"
        case .debian: return "/etc/apt/sources.list.d/debian.sources"
        case .pip: return "/etc/pip.conf"
        case .npm: return "/root/.npmrc"
        }
    }

    var systemImage: String {
        switch self {
        case .alpine: return "mountain.2"
        case .debian: return "cylinder.split.1x2"
        case .pip: return "shippingbox"
        case .npm: return "cube"
        }
    }
}

struct MirrorEntry: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let baseURL: String
    let testURL: String
    let category: MirrorCategory
    let region: String
    let isOfficial: Bool
}

struct MirrorSpeedTestResult: Identifiable, Sendable, Equatable {
    let mirror: MirrorEntry
    let latencyMs: Int?
    let error: String?

    var id: String { mirror.id }
    var isSuccess: Bool { latencyMs != nil }
}

/// Describes the desired file state for a mirror config file inside the guest Linux VFS.
enum MirrorConfigFileAction: Sendable, Equatable {
    /// Write UTF-8 content to `guestPath` (creating parent directories if needed).
    case write(guestPath: String, content: String)
    /// Remove `guestPath` if it exists to restore factory/official defaults.
    case removeIfExists(guestPath: String)
}

// MARK: - Curated Mirror Catalog

enum MirrorCatalog {
    static let defaultAlpineBranch = "v3.21"
    static let alpineBranch = defaultAlpineBranch
    static let alpineOfficialBaseURL = "https://dl-cdn.alpinelinux.org/alpine/"
    static let debianSuite = "trixie"
    static let debianOfficialBaseURL = "https://deb.debian.org/debian/"
    static let debianSecurityOfficialBaseURL = "https://deb.debian.org/debian-security/"

    static let allMirrors: [MirrorEntry] = allMirrors(alpineBranch: defaultAlpineBranch)

    static let alpineMirrors: [MirrorEntry] = alpineMirrors(branch: defaultAlpineBranch)

    static let debianMirrors: [MirrorEntry] = {
        let probeSuffix = "dists/\(debianSuite)/Release"
        func make(_ key: String, _ name: String, _ url: String, _ region: String, official: Bool = false) -> MirrorEntry {
            MirrorEntry(
                id: "debian.\(key)",
                name: name,
                baseURL: url,
                testURL: url + probeSuffix,
                category: .debian,
                region: region,
                isOfficial: official
            )
        }
        return [
            make("official", "Official Debian CDN", debianOfficialBaseURL, "Global", official: true),
            make("tuna", "Tsinghua TUNA", "https://mirrors.tuna.tsinghua.edu.cn/debian/", "China"),
            make("aliyun", "Alibaba Cloud", "https://mirrors.aliyun.com/debian/", "China"),
            make("ustc", "USTC", "https://mirrors.ustc.edu.cn/debian/", "China"),
            make("huawei", "Huawei Cloud", "https://repo.huaweicloud.com/debian/", "China"),
            make("tencent", "Tencent Cloud", "https://mirrors.cloud.tencent.com/debian/", "China"),
            make("jaist", "JAIST Japan", "https://ftp.jaist.ac.jp/pub/Linux/debian/", "Asia"),
            make("kakao", "Kakao Korea", "https://mirror.kakao.com/debian/", "Asia"),
        ]
    }()

    static func alpineMirrors(branch: String = defaultAlpineBranch) -> [MirrorEntry] {
        let probeSuffix = "\(branch)/main/aarch64/APKINDEX.tar.gz"
        func make(_ key: String, _ name: String, _ url: String, _ region: String, official: Bool = false) -> MirrorEntry {
            MirrorEntry(
                id: "alpine.\(key)",
                name: name,
                baseURL: url,
                testURL: url + probeSuffix,
                category: .alpine,
                region: region,
                isOfficial: official
            )
        }
        return [
            make("official", "Official CDN", alpineOfficialBaseURL, "Global", official: true),
            make("tuna", "Tsinghua TUNA", "https://mirrors.tuna.tsinghua.edu.cn/alpine/", "China"),
            make("aliyun", "Alibaba Cloud", "https://mirrors.aliyun.com/alpine/", "China"),
            make("ustc", "USTC", "https://mirrors.ustc.edu.cn/alpine/", "China"),
            make("huawei", "Huawei Cloud", "https://repo.huaweicloud.com/alpine/", "China"),
            make("tencent", "Tencent Cloud", "https://mirrors.cloud.tencent.com/alpine/", "China"),
            make("jaist", "JAIST Japan", "https://ftp.jaist.ac.jp/pub/Linux/alpine/", "Asia"),
            make("kakao", "Kakao Korea", "https://mirror.kakao.com/alpine/", "Asia"),
            make("leaseweb", "Leaseweb UK", "https://mirror.leaseweb.com/alpine/", "Europe"),
            make("rwth", "RWTH Germany", "https://ftp.halifax.rwth-aachen.de/alpine/", "Europe"),
        ]
    }

    static func allMirrors(alpineBranch: String = defaultAlpineBranch) -> [MirrorEntry] {
        alpineMirrors(branch: alpineBranch) + debianMirrors + pipMirrors + npmMirrors
    }

    static let pipMirrors: [MirrorEntry] = {
        func make(_ key: String, _ name: String, _ url: String, _ region: String, official: Bool = false) -> MirrorEntry {
            MirrorEntry(
                id: "pip.\(key)",
                name: name,
                baseURL: url,
                testURL: url,
                category: .pip,
                region: region,
                isOfficial: official
            )
        }
        return [
            make("official", "Official PyPI", "https://pypi.org/simple/", "Global", official: true),
            make("tuna", "Tsinghua TUNA", "https://pypi.tuna.tsinghua.edu.cn/simple/", "China"),
            make("aliyun", "Alibaba Cloud", "https://mirrors.aliyun.com/pypi/simple/", "China"),
            make("ustc", "USTC", "https://mirrors.ustc.edu.cn/pypi/web/simple/", "China"),
            make("huawei", "Huawei Cloud", "https://repo.huaweicloud.com/repository/pypi/simple/", "China"),
            make("tencent", "Tencent Cloud", "https://mirrors.cloud.tencent.com/pypi/simple/", "China"),
        ]
    }()

    static let npmMirrors: [MirrorEntry] = {
        func make(_ key: String, _ name: String, _ url: String, _ region: String, official: Bool = false) -> MirrorEntry {
            MirrorEntry(
                id: "npm.\(key)",
                name: name,
                baseURL: url,
                testURL: url,
                category: .npm,
                region: region,
                isOfficial: official
            )
        }
        return [
            make("official", "Official npm", "https://registry.npmjs.org/", "Global", official: true),
            make("npmmirror", "npmmirror", "https://registry.npmmirror.com/", "China"),
            make("huawei", "Huawei Cloud", "https://repo.huaweicloud.com/repository/npm/", "China"),
            make("tencent", "Tencent Cloud", "https://mirrors.cloud.tencent.com/npm/", "China"),
        ]
    }()

    static func mirrors(
        for category: MirrorCategory,
        alpineBranch: String = defaultAlpineBranch
    ) -> [MirrorEntry] {
        switch category {
        case .alpine: return alpineMirrors(branch: alpineBranch)
        case .debian: return debianMirrors
        case .pip: return pipMirrors
        case .npm: return npmMirrors
        }
    }

    static func mirror(id: String, alpineBranch: String = defaultAlpineBranch) -> MirrorEntry? {
        allMirrors(alpineBranch: alpineBranch).first { $0.id == id }
    }

    static func mirror(baseURL: String, category: MirrorCategory) -> MirrorEntry? {
        mirrors(for: category).first { $0.baseURL == baseURL }
    }
}

// MARK: - Pure Config Renderer

enum MirrorConfigRenderer {
    static func configAction(
        for category: MirrorCategory,
        activeMirror: MirrorEntry?,
        existingContent: String? = nil,
        alpineBranch: String = MirrorCatalog.alpineBranch
    ) -> MirrorConfigFileAction {
        let path = category.guestConfigPath
        switch category {
        case .alpine:
            let base = activeMirror?.baseURL ?? MirrorCatalog.alpineOfficialBaseURL
            let normalizedBase = base.hasSuffix("/") ? base : "\(base)/"
            let content = """
            \(normalizedBase)\(alpineBranch)/main
            \(normalizedBase)\(alpineBranch)/community
            """ + "\n"
            return .write(guestPath: path, content: content)

        case .debian:
            // Strict trust boundary: only permit verified HTTPS URLs from the Debian catalog
            // (no userinfo, query, fragment, or arbitrary injected hosts).
            let trustedMirror: MirrorEntry?
            if let candidate = activeMirror,
               candidate.category == .debian,
               MirrorCatalog.debianMirrors.contains(where: { $0.id == candidate.id && $0.baseURL == candidate.baseURL }),
               let comps = URLComponents(string: candidate.baseURL),
               comps.scheme == "https",
               let host = comps.host, !host.isEmpty,
               comps.user == nil, comps.password == nil,
               comps.query == nil, comps.fragment == nil {
                trustedMirror = candidate
            } else {
                trustedMirror = nil
            }

            let base = trustedMirror?.baseURL ?? MirrorCatalog.debianOfficialBaseURL
            let normalizedBase = base.hasSuffix("/") ? base : "\(base)/"
            let securityBase: String
            if let trustedMirror, !trustedMirror.isOfficial {
                let trimmed = normalizedBase.hasSuffix("debian/")
                    ? String(normalizedBase.dropLast("debian/".count)) + "debian-security/"
                    : MirrorCatalog.debianSecurityOfficialBaseURL
                securityBase = trimmed
            } else {
                securityBase = MirrorCatalog.debianSecurityOfficialBaseURL
            }
            let suite = MirrorCatalog.debianSuite
            let content = """
            Types: deb
            URIs: \(normalizedBase)
            Suites: \(suite) \(suite)-updates
            Components: main contrib non-free non-free-firmware
            Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

            Types: deb
            URIs: \(securityBase)
            Suites: \(suite)-security
            Components: main contrib non-free non-free-firmware
            Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
            """ + "\n"
            return .write(guestPath: path, content: content)

        case .pip:
            guard let mirror = activeMirror, !mirror.isOfficial else {
                return .removeIfExists(guestPath: path)
            }
            let host = URL(string: mirror.baseURL)?.host ?? ""
            var lines = [
                "[global]",
                "break-system-packages = true",
                "index-url = \(mirror.baseURL)",
            ]
            if !host.isEmpty {
                lines.append("trusted-host = \(host)")
            }
            return .write(guestPath: path, content: lines.joined(separator: "\n") + "\n")

        case .npm:
            let preservedLines = (existingContent ?? "")
                .components(separatedBy: .newlines)
                .filter { rawLine in
                    let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty { return false }
                    if trimmed.hasPrefix("registry=") || trimmed.hasPrefix("registry =") {
                        return false
                    }
                    return true
                }

            if let mirror = activeMirror, !mirror.isOfficial {
                let updated = preservedLines + ["registry=\(mirror.baseURL)"]
                return .write(guestPath: path, content: updated.joined(separator: "\n") + "\n")
            } else if preservedLines.isEmpty {
                return .removeIfExists(guestPath: path)
            } else {
                return .write(guestPath: path, content: preservedLines.joined(separator: "\n") + "\n")
            }
        }
    }
}

// MARK: - Mirror Configuration Store & Concurrent Speed Tester

typealias MirrorProbeHandler = @Sendable (MirrorEntry) async -> MirrorSpeedTestResult

/// Thread-safe persistence and concurrent HTTP `HEAD` speed tester for APK/pip/npm mirrors.
final class MirrorConfigurationStore: @unchecked Sendable {
    private static let selectedKeyPrefix = "dev.miniharness.mirror.selected."
    private static let enabledKeyPrefix = "dev.miniharness.mirror.useCustom."

    private let defaults: UserDefaults
    private let probeHandler: MirrorProbeHandler
    private let lock = OSAllocatedUnfairLock()

    init(
        defaults: UserDefaults = .standard,
        probeHandler: @escaping MirrorProbeHandler = MirrorConfigurationStore.defaultHTTPProbe
    ) {
        self.defaults = defaults
        self.probeHandler = probeHandler
    }

    func selectedMirrorID(for category: MirrorCategory) -> String? {
        lock.withLock {
            if let id = defaults.string(forKey: Self.selectedKeyPrefix + category.rawValue),
               MirrorCatalog.mirror(id: id) != nil {
                return id
            }
            return nil
        }
    }

    func selectedMirror(for category: MirrorCategory) -> MirrorEntry? {
        guard let id = selectedMirrorID(for: category) else { return nil }
        return MirrorCatalog.mirror(id: id)
    }

    func useCustomMirror(for category: MirrorCategory) -> Bool {
        lock.withLock {
            defaults.bool(forKey: Self.enabledKeyPrefix + category.rawValue)
        }
    }

    /// Returns the active custom mirror entry when custom mirror is enabled for `category`;
    /// returns `nil` when official default should be used.
    func activeMirror(for category: MirrorCategory) -> MirrorEntry? {
        guard useCustomMirror(for: category) else { return nil }
        return selectedMirror(for: category)
    }

    /// Persists a user selection cleanly without contradictory toggle states:
    /// - Choosing an official entry disables custom mirror mode.
    /// - Choosing a third-party mirror stores it and enables custom mirror mode.
    func selectMirror(_ mirror: MirrorEntry) {
        lock.withLock {
            if mirror.isOfficial {
                defaults.set(false, forKey: Self.enabledKeyPrefix + mirror.category.rawValue)
            } else {
                defaults.set(mirror.id, forKey: Self.selectedKeyPrefix + mirror.category.rawValue)
                defaults.set(true, forKey: Self.enabledKeyPrefix + mirror.category.rawValue)
            }
        }
    }

    func setSelectedMirror(_ mirror: MirrorEntry) {
        lock.withLock {
            defaults.set(mirror.id, forKey: Self.selectedKeyPrefix + mirror.category.rawValue)
        }
    }

    func setUseCustomMirror(_ enabled: Bool, for category: MirrorCategory) {
        lock.withLock {
            defaults.set(enabled, forKey: Self.enabledKeyPrefix + category.rawValue)
        }
    }

    /// Benchmarks mirrors concurrently and returns results sorted by ascending latency (failures last).
    func benchmark(
        mirrors: [MirrorEntry],
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async -> [MirrorSpeedTestResult] {
        guard !mirrors.isEmpty else {
            onProgress?(1.0)
            return []
        }

        let total = mirrors.count
        let probe = probeHandler
        var results: [MirrorSpeedTestResult] = []
        results.reserveCapacity(total)

        await withTaskGroup(of: MirrorSpeedTestResult.self) { group in
            for mirror in mirrors {
                group.addTask {
                    await probe(mirror)
                }
            }
            var completed = 0
            for await result in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                completed += 1
                results.append(result)
                onProgress?(Double(completed) / Double(total))
            }
        }

        return Self.sortResults(results)
    }

    static func sortResults(_ results: [MirrorSpeedTestResult]) -> [MirrorSpeedTestResult] {
        results.sorted { lhs, rhs in
            switch (lhs.latencyMs, rhs.latencyMs) {
            case let (a?, b?):
                if a != b { return a < b }
                return lhs.mirror.name < rhs.mirror.name
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return lhs.mirror.name < rhs.mirror.name
            }
        }
    }

    /// Default production HTTP `HEAD` latency probe (8s timeout, ephemeral session).
    static func defaultHTTPProbe(_ mirror: MirrorEntry) async -> MirrorSpeedTestResult {
        guard let url = URL(string: mirror.testURL) else {
            return MirrorSpeedTestResult(mirror: mirror, latencyMs: nil, error: "Invalid URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 8
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let startedAt = ContinuousClock.now
        do {
            let (_, response) = try await session.data(for: request)
            let elapsed = startedAt.duration(to: ContinuousClock.now)
            let ms = max(1, Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000))
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            if statusCode >= 400 || statusCode == 0 {
                return MirrorSpeedTestResult(mirror: mirror, latencyMs: nil, error: "HTTP \(statusCode)")
            }
            return MirrorSpeedTestResult(mirror: mirror, latencyMs: ms, error: nil)
        } catch let urlError as URLError {
            let shortReason: String
            switch urlError.code {
            case .timedOut:
                shortReason = "Timeout"
            case .notConnectedToInternet, .networkConnectionLost:
                shortReason = "Offline"
            case .cannotFindHost, .dnsLookupFailed:
                shortReason = "DNS Error"
            case .secureConnectionFailed, .serverCertificateUntrusted:
                shortReason = "TLS Error"
            default:
                shortReason = urlError.localizedDescription
            }
            return MirrorSpeedTestResult(mirror: mirror, latencyMs: nil, error: shortReason)
        } catch {
            return MirrorSpeedTestResult(mirror: mirror, latencyMs: nil, error: error.localizedDescription)
        }
    }
}
