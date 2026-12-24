import CryptoKit
import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import os
import Testing
@testable import MiniHarness

private actor MicrotermTestSecretVault: SecretVault {
    private var storage: [String: String] = [:]
    func setSecret(_ value: String, forKey key: String) async throws { storage[key] = value }
    func secret(forKey key: String) async throws -> String? { storage[key] }
    func deleteSecret(forKey key: String) async throws { storage.removeValue(forKey: key) }
    func allKeys() async throws -> [String] { storage.keys.sorted() }
    func allSecretValues() async throws -> [String] { Array(storage.values) }
}

@Suite("RuntimeMicroterm Subsystems, Asset Server, Disk, Streaming & 3-Core Catalog")
struct MicrotermRuntimeTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-\(prefix)-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSyntheticBundles(in dir: URL) throws -> (assetsURL: URL, bridgeURL: URL) {
        let assetsURL = dir.appendingPathComponent("MicrotermAssets.bundle", isDirectory: true)
        let distDir = assetsURL.appendingPathComponent("dist", isDirectory: true)
        let shimDir = distDir.appendingPathComponent("browser_wasi_shim", isDirectory: true)
        let distroDir = assetsURL.appendingPathComponent("distro", isDirectory: true)
        try FileManager.default.createDirectory(at: shimDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: distroDir, withIntermediateDirectories: true)

        // Valid deterministic gzip streams: empty ("") for tinyarm.wasm.gz, "KRNL" for bzImage.gz, "ROOTFS-DEBIAN13" for debian-trixie.img.gz
        let fakeWasmGz = Data([0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        try fakeWasmGz.write(to: distDir.appendingPathComponent("tinyarm.wasm.gz"))
        let jitData = Data("globalThis.TinyArmJitHost = class {}; // padded-for-byte-range-test\n".utf8)
        try jitData.write(to: distDir.appendingPathComponent("tinyarm-jit.js"))
        let shimData = Data("globalThis.WASI = class {};\n".utf8)
        try shimData.write(to: shimDir.appendingPathComponent("index.js"))

        try Data("{ version: 1, consoles: 3 }\n".utf8).write(to: distroDir.appendingPathComponent("config"))
        // gzip("KRNL")
        let fakeKernelGz = Data([0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0xff, 0xf3, 0x0e, 0xf2, 0xf3, 0x01, 0x00, 0xce, 0x95, 0xf9, 0x13, 0x04, 0x00, 0x00, 0x00])
        try fakeKernelGz.write(to: distroDir.appendingPathComponent("bzImage.gz"))
        // gzip("ROOTFS-DEBIAN13")
        let fakeRootfsGz = Data([0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0xff, 0x0b, 0xf2, 0xf7, 0x0f, 0x71, 0x0b, 0xd6, 0x75, 0x71, 0x75, 0xf2, 0x74, 0xf4, 0x33, 0x34, 0x06, 0x00, 0x1d, 0x45, 0xb7, 0xd0, 0x0f, 0x00, 0x00, 0x00])
        try fakeRootfsGz.write(to: distroDir.appendingPathComponent("debian-trixie.img.gz"))
        try Data("Apache-2.0 / GPL-2.0-only".utf8).write(to: assetsURL.appendingPathComponent("LICENSE"))

        func sha(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
        let manifest = MicrotermAssetManifest(
            releaseTag: "v1.7.5-test",
            distroName: "debian-13-trixie-slim",
            debianSuite: "trixie",
            kernelVersion: "7.4",
            wasmGzipSHA256: sha(fakeWasmGz),
            jitJSSHA256: sha(jitData),
            wasiShimSHA256: sha(shimData),
            kernelGzipSHA256: sha(fakeKernelGz),
            rootfsGzipSHA256: sha(fakeRootfsGz),
            rootfsSizeBytes: Int64(fakeRootfsGz.count),
            bridgeProtocolVersion: 1,
            seedFormatVersion: MicrotermSparseDiskMetadata.currentSeedFormatVersion
        )
        try JSONEncoder().encode(manifest).write(to: assetsURL.appendingPathComponent("manifest.json"))

        let bridgeURL = dir.appendingPathComponent("MicrotermBridge.bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bridgeURL, withIntermediateDirectories: true)
        try Data("<!doctype html><html><body>microterm</body></html>".utf8).write(to: bridgeURL.appendingPathComponent("host.html"))
        try Data("export class MicrotermHostCoordinator {}".utf8).write(to: bridgeURL.appendingPathComponent("host-coordinator.mjs"))
        try Data("console.log('vm');".utf8).write(to: bridgeURL.appendingPathComponent("vm-worker.js"))
        try Data("console.log('cpu');".utf8).write(to: bridgeURL.appendingPathComponent("cpu-worker.js"))
        try fakeWasmGz.write(to: bridgeURL.appendingPathComponent(MicrotermBridgeAssets.dataDiskSeedFilename))

        return (assetsURL, bridgeURL)
    }

    // MARK: - 1. Availability Gate

    @Test("MicrotermAvailability enforces iOS 26+ gate and fails closed on missing or invalid bundles")
    func availabilityGate() throws {
        let dir = try makeTempDir("mt-avail")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (assetsURL, bridgeURL) = try makeSyntheticBundles(in: dir)

        let lowOS = MicrotermAvailability.evaluate(
            osSupportedOverride: false,
            assetBundleOverrideURL: assetsURL,
            bridgeBundleOverrideURL: bridgeURL
        )
        #expect(lowOS == .unsupportedOS(minimumVersion: "iOS 26"))
        #expect(!lowOS.isSelectable)

        let missing = MicrotermAvailability.evaluate(
            osSupportedOverride: true,
            assetBundleOverrideURL: dir.appendingPathComponent("Missing.bundle"),
            bridgeBundleOverrideURL: bridgeURL
        )
        if case .assetsMissing = missing {
            #expect(missing.unavailableReason?.contains("Missing.bundle") == true)
        } else {
            Issue.record("Expected .assetsMissing, got \(missing)")
        }

        let eligible = MicrotermAvailability.evaluate(
            osSupportedOverride: true,
            assetBundleOverrideURL: assetsURL,
            bridgeBundleOverrideURL: bridgeURL
        )
        #expect(eligible == .eligible)
        #expect(eligible.isSelectable)

        // Streaming CryptoKit SHA-256 verification passes on valid bundle and fails closed on tampered file
        let validBundle = try MicrotermAssetBundle.load(from: assetsURL)
        try validBundle.verifySHA256Checksums(bypassCache: true)
        try Data("TAMPERED".utf8).write(to: validBundle.jitJSURL)
        #expect(throws: MicrotermAssetError.self) {
            try validBundle.verifySHA256Checksums(bypassCache: true)
        }
    }

    // MARK: - 2. MicrotermAssetServer

    @Test("MicrotermAssetServer enforces capability token, COOP/COEP/CSP, wasm gzip mapping, and 206 byte ranges")
    func assetServerSecurityAndRange() async throws {
        let dir = try makeTempDir("mt-http")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (assetsURL, bridgeURL) = try makeSyntheticBundles(in: dir)

        let bundle = try MicrotermAssetBundle.load(from: assetsURL)
        let bridge = try MicrotermBridgeAssets.load(from: bridgeURL)
        let token = "mt-secret-cap-token"
        let server = MicrotermAssetServer(
            sessionToken: token,
            assetBundle: bundle,
            bridgeAssets: bridge,
            bootstrapProvider: {
                MicrotermAssetServer.BootstrapPayload(
                    generation: 3,
                    bridgeWSURL: "ws://127.0.0.1:4100/b",
                    bridgeSubprotocol: "mh-mt-bridge",
                    networkWSURL: "ws://127.0.0.1:4102/n",
                    networkSubprotocol: "mh-mt-net",
                    smpCores: 2,
                    guestMemoryMiB: 1024,
                    maxMemoryPages: 20480,
                    dataDiskSizeBytes: 32 * 1024 * 1024 * 1024,
                    jitEnabled: true
                )
            }
        )
        let port = try await server.start()
        defer { server.stop() }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // Wrong token -> 403
        let (_, badResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/wrong/host.html")!)
        #expect((badResp as? HTTPURLResponse)?.statusCode == 403)

        // Valid host.html -> 200 with COOP/COEP/CORP/CSP wasm-unsafe-eval
        let (hostData, hostResp) = try await session.data(from: server.hostPageURL)
        let httpHost = try #require(hostResp as? HTTPURLResponse)
        #expect(httpHost.statusCode == 200)
        #expect(httpHost.value(forHTTPHeaderField: "Cross-Origin-Opener-Policy") == "same-origin")
        #expect(httpHost.value(forHTTPHeaderField: "Cross-Origin-Embedder-Policy") == "require-corp")
        #expect(httpHost.value(forHTTPHeaderField: "Content-Security-Policy")?.contains("wasm-unsafe-eval") == true)
        #expect(String(decoding: hostData, as: UTF8.self).contains("microterm"))

        // bootstrap.json returns generation & single bridge subprotocol
        let (bootData, bootResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/\(token)/bootstrap.json")!)
        #expect((bootResp as? HTTPURLResponse)?.statusCode == 200)
        let decodedBoot = try JSONDecoder().decode(MicrotermAssetServer.BootstrapPayload.self, from: bootData)
        #expect(decodedBoot.generation == 3)
        #expect(decodedBoot.bridgeSubprotocol == "mh-mt-bridge")
        #expect(decodedBoot.smpCores == 2)
        #expect(decodedBoot.guestMemoryMiB == 1024)
        #expect(decodedBoot.maxMemoryPages == 20480)

        // host-coordinator.mjs served as ES module with COOP/COEP
        let (coordData, coordResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/\(token)/host-coordinator.mjs")!)
        let httpCoord = try #require(coordResp as? HTTPURLResponse)
        #expect(httpCoord.statusCode == 200)
        #expect(httpCoord.value(forHTTPHeaderField: "Cross-Origin-Embedder-Policy") == "require-corp")
        #expect(String(decoding: coordData, as: UTF8.self).contains("MicrotermHostCoordinator"))

        // Transparent Content-Encoding: gzip on assets/bzImage & assets/rootfs.img
        let (kernelData, kernelResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/\(token)/assets/bzImage")!)
        let httpKernel = try #require(kernelResp as? HTTPURLResponse)
        #expect(httpKernel.statusCode == 200)
        #expect(httpKernel.value(forHTTPHeaderField: "Content-Encoding") == "gzip")
        #expect(String(decoding: kernelData, as: UTF8.self) == "KRNL")

        let (rootfsData, rootfsResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/\(token)/assets/rootfs.img")!)
        let httpRootfs = try #require(rootfsResp as? HTTPURLResponse)
        #expect(httpRootfs.statusCode == 200)
        #expect(httpRootfs.value(forHTTPHeaderField: "Content-Encoding") == "gzip")
        #expect(String(decoding: rootfsData, as: UTF8.self) == "ROOTFS-DEBIAN13")

        // 206 Partial Content Range on uncompressed asset (assets/tinyarm-jit.js)
        var rangeReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/\(token)/assets/tinyarm-jit.js")!)
        rangeReq.setValue("bytes=11-24", forHTTPHeaderField: "Range")
        let (rangeData, rangeResp) = try await session.data(for: rangeReq)
        let httpRange = try #require(rangeResp as? HTTPURLResponse)
        #expect(httpRange.statusCode == 206)
        #expect(String(decoding: rangeData, as: UTF8.self) == "TinyArmJitHost")
    }

    @Test("MicrotermAssetServer streams >1 MiB assets in 256 KiB chunks with exact integrity and HEAD/Range support")
    func assetServerChunkedStreaming() async throws {
        let dir = try makeTempDir("mt-http-stream")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (assetsURL, bridgeURL) = try makeSyntheticBundles(in: dir)

        // Overwrite tinyarm-jit.js with a deterministic 1.25 MiB payload (> 5 x 256 KiB chunks)
        let bigSize = 5 * MicrotermAssetServer.streamChunkSize + 12345
        var bigData = Data(capacity: bigSize)
        for i in 0..<bigSize {
            bigData.append(UInt8((i &* 31 &+ 7) & 0xFF))
        }
        try bigData.write(to: assetsURL.appendingPathComponent("dist/tinyarm-jit.js"))

        let bundle = try MicrotermAssetBundle.load(from: assetsURL)
        let bridge = try MicrotermBridgeAssets.load(from: bridgeURL)
        let token = "mt-stream-token"
        let server = MicrotermAssetServer(
            sessionToken: token,
            assetBundle: bundle,
            bridgeAssets: bridge,
            bootstrapProvider: {
                MicrotermAssetServer.BootstrapPayload(
                    generation: 1,
                    bridgeWSURL: "ws://127.0.0.1:1/b",
                    bridgeSubprotocol: "mh-mt-b",
                    networkWSURL: "ws://127.0.0.1:2/n",
                    networkSubprotocol: "mh-mt-n",
                    smpCores: 2,
                    maxMemoryPages: 8192,
                    dataDiskSizeBytes: 64 * 1024 * 1024,
                    jitEnabled: true
                )
            }
        )
        let port = try await server.start()
        defer { server.stop() }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "http://127.0.0.1:\(port)/\(token)/assets/tinyarm-jit.js")!

        // Full multi-chunk transfer matches SHA-256 bit-for-bit
        let (downloaded, resp) = try await session.data(from: url)
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)
        #expect(downloaded.count == bigSize)
        #expect(SHA256.hash(data: downloaded) == SHA256.hash(data: bigData))

        // HEAD returns Content-Length with empty body
        var headReq = URLRequest(url: url)
        headReq.httpMethod = "HEAD"
        let (headData, headResp) = try await session.data(for: headReq)
        let httpHead = try #require(headResp as? HTTPURLResponse)
        #expect(httpHead.statusCode == 200)
        #expect(httpHead.value(forHTTPHeaderField: "Content-Length") == "\(bigSize)")
        #expect(headData.isEmpty)

        // Multi-chunk Range crossing 256 KiB boundary
        let rangeStart = MicrotermAssetServer.streamChunkSize - 512
        let rangeEnd = MicrotermAssetServer.streamChunkSize * 2 + 1023
        var rangeReq = URLRequest(url: url)
        rangeReq.setValue("bytes=\(rangeStart)-\(rangeEnd)", forHTTPHeaderField: "Range")
        let (rangeData, rangeResp) = try await session.data(for: rangeReq)
        #expect((rangeResp as? HTTPURLResponse)?.statusCode == 206)
        #expect(rangeData == bigData.subdata(in: rangeStart..<(rangeEnd + 1)))

        // CSP policy sanity check
        let policyHeaders = WebKitHTTPAssetPolicy.responseHeaderLines(
            status: "200 OK",
            contentType: "text/html; charset=utf-8",
            contentLength: 0,
            contentEncoding: nil,
            extraHeaders: []
        ).joined(separator: "\r\n")
        #expect(policyHeaders.contains("Content-Security-Policy:"))
        #expect(policyHeaders.contains("wasm-unsafe-eval"))
        #expect(policyHeaders.contains("Cross-Origin-Opener-Policy: same-origin"))
        #expect(policyHeaders.contains("Cross-Origin-Embedder-Policy: require-corp"))
    }

    @Test("MicrotermDualChannelTransport reassembles split/coalesced MHRC frames and demuxes 1-byte Bridge WS prefixes")
    func bridgeTransportDemuxAndStreamingMHRC() async throws {
        // 1. Streaming MHRC reassembly across split + coalesced chunks
        let f1 = try MicrotermMHRCFrame(
            channel: .control,
            kind: .event,
            generation: 5,
            id: 0,
            payload: Data("{\"event\":\"bridge.ready\"}".utf8)
        ).encode()
        let f2 = try MicrotermMHRCFrame(
            channel: .bulk,
            kind: .procStdout,
            generation: 5,
            id: 42,
            payload: Data("hello-stream".utf8)
        ).encode()

        var combined = Data()
        combined.append(f1)
        combined.append(f2)

        var rxBuf = Data()
        var decoded: [MicrotermMHRCFrame] = []
        // Feed in 7-byte arbitrary slices (splits both header, payload, and CRC across chunks)
        var cursor = 0
        while cursor < combined.count {
            let end = min(combined.count, cursor + 7)
            let chunk = combined.subdata(in: cursor..<end)
            decoded.append(contentsOf: try MicrotermDualChannelTransport.extractMHRCFrames(from: &rxBuf, appending: chunk))
            cursor = end
        }
        #expect(rxBuf.isEmpty)
        #expect(decoded.count == 2)
        #expect(decoded[0].kind == .event)
        #expect(decoded[1].kind == .procStdout)
        #expect(decoded[1].id == 42)
        #expect(String(decoding: decoded[1].payload, as: UTF8.self) == "hello-stream")

        // 2. Live single Bridge WS 1-byte prefix routing (0x00 hvc0, 0x01 hvc1, 0x20 hostCall -> 0x21 hostReply)
        final class TestDelegate: MicrotermTransportDelegate, @unchecked Sendable {
            let events = OSAllocatedUnfairLock<[String]>(initialState: [])
            let streamPayloads = OSAllocatedUnfairLock<[(UInt32, Data)]>(initialState: [])
            let disconnected = OSAllocatedUnfairLock<String?>(initialState: nil)
            func microtermTransportConnected(generation: UInt64) {}
            func microtermTransportDisconnected(generation: UInt64, reason: String) {
                disconnected.withLock { $0 = reason }
            }
            func microtermReceivedEvent(generation: UInt64, name: String, payload: [String: Any]) {
                events.withLock { $0.append(name) }
            }
            func microtermReceivedStreamData(generation: UInt64, kind: MicrotermMHRCKind, streamID: UInt32, data: Data) {
                streamPayloads.withLock { $0.append((streamID, data)) }
            }
        }

        let delegate = TestDelegate()
        let token = "bridge-tok"
        let subproto = "mh-mt-bridge-test"
        let origin = "http://127.0.0.1:9999"
        let transport = MicrotermDualChannelTransport(
            generation: 5,
            expectedOrigin: origin,
            bridgePathToken: token,
            bridgeSubprotocol: subproto,
            delegate: delegate,
            hostCallHandler: { _, op, _, bin in
                (["echoOp": op, "binLen": bin.count], Data("OKBIN".utf8))
            }
        )
        let port = try await transport.start()
        defer { transport.failAndStop(reason: "test-done") }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/\(token)")!)
        req.setValue(origin, forHTTPHeaderField: "Origin")
        req.setValue(subproto, forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let ws = session.webSocketTask(with: req)
        ws.resume()

        // Send 0x00 + f1 (hvc0 event) and 0x01 + f2 (hvc1 stdout)
        try await ws.send(.data(MicrotermDualChannelTransport.wrapPrefixed(prefix: .hvc0Control, mhrcWire: f1)))
        try await ws.send(.data(MicrotermDualChannelTransport.wrapPrefixed(prefix: .hvc1Data, mhrcWire: f2)))

        // Send 0x20 hostCall and expect 0x21 hostReply
        let callJSON = Data("{\"op\":\"disk.ping\"}".utf8)
        let callBin = Data("abc".utf8)
        var callFrame = Data()
        callFrame.append(MicrotermBridgeWSPrefix.hostCall.rawValue)
        var callID: UInt32 = 77
        withUnsafeBytes(of: &callID) { callFrame.append(contentsOf: $0) }
        var jLen = UInt32(callJSON.count).littleEndian
        withUnsafeBytes(of: &jLen) { callFrame.append(contentsOf: $0) }
        callFrame.append(callJSON)
        callFrame.append(callBin)
        try await ws.send(.data(callFrame))

        let replyMsg = try await ws.receive()
        guard case .data(let replyData) = replyMsg else {
            Issue.record("Expected binary hostReply")
            return
        }
        #expect(replyData[0] == MicrotermBridgeWSPrefix.hostReply.rawValue)
        let replyID = UInt32(replyData[1]) | (UInt32(replyData[2]) << 8) | (UInt32(replyData[3]) << 16) | (UInt32(replyData[4]) << 24)
        #expect(replyID == 77)
        let replyJLen = Int(UInt32(replyData[5]) | (UInt32(replyData[6]) << 8) | (UInt32(replyData[7]) << 16) | (UInt32(replyData[8]) << 24))
        let replyJSON = try JSONSerialization.jsonObject(with: replyData.subdata(in: 9..<(9 + replyJLen))) as? [String: Any]
        #expect((replyJSON?["echoOp"] as? String) == "disk.ping")
        #expect((replyJSON?["binLen"] as? Int) == 3)
        #expect(String(decoding: replyData.subdata(in: (9 + replyJLen)..<replyData.count), as: UTF8.self) == "OKBIN")

        // Verify 0x00 & 0x01 deliveries
        #expect(delegate.events.withLock { $0 }.contains("bridge.ready"))
        let gotStream = delegate.streamPayloads.withLock { $0 }
        #expect(gotStream.count == 1 && gotStream[0].0 == 42 && String(decoding: gotStream[0].1, as: UTF8.self) == "hello-stream")
        ws.cancel(with: .normalClosure, reason: nil)
    }

    // MARK: - 3. MicrotermSparseDiskStore

    @Test("MicrotermSparseDiskStore enforces GenerationGate barrier, atomic seeding, and reset")
    func sparseDiskStoreGenerationBarrier() throws {
        let dir = try makeTempDir("mt-disk")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MicrotermSparseDiskStore(microtermDirectoryURL: dir)
        store.activateGeneration(1)

        let meta = try store.seedSparseBlocks(
            diskSize: 64 * 1024,
            blockSize: 4096,
            blocks: [(offset: 4096, data: Data("MICROTERM-EXT4".utf8))],
            generation: 1
        )
        #expect(meta.sizeBytes == 64 * 1024)
        #expect(store.isDiskPresentOnHost)

        let readBack = try store.read(offset: 4096, length: 14, generation: 1)
        #expect(readBack == Data("MICROTERM-EXT4".utf8))

        // Write + flush + persist metadata
        try store.write(offset: 8192, data: Data("DIRTY".utf8), generation: 1)
        _ = try store.flush(generation: 1)
        store.persistMetadataIfNeeded()

        // Stale generation 1 fails closed after activating generation 2
        store.activateGeneration(2)
        #expect(throws: MicrotermSparseDiskError.staleGeneration(expected: 2, actual: 1)) {
            _ = try store.read(offset: 4096, length: 4, generation: 1)
        }
        #expect(try store.read(offset: 8192, length: 5, generation: 2) == Data("DIRTY".utf8))

        // Reset removes disk & metadata cleanly
        try store.reset()
        #expect(!store.isDiskPresentOnHost)

        // End-to-end verification against the REAL bundled MicrotermBridge.bundle MTSPARSE template
        let realBridge = try MicrotermBridgeAssets.load()
        store.activateGeneration(3)
        let realMeta = try store.ensureDiskSeeded(fromGzippedTemplateURL: realBridge.dataDiskSeedURL, generation: 3)
        #expect(realMeta.sizeBytes == MicrotermSparseDiskMetadata.defaultLogicalCapacityBytes)
        #expect(realMeta.blockSize == 4096)
        #expect(realMeta.seedFormatVersion == MicrotermSparseDiskMetadata.currentSeedFormatVersion)
        // Verify APFS sparse allocation stays compact (< 32 MiB, i.e. < 0.1% of 32 GiB logical image)
        #expect(store.allocatedBytesOnDisk() < 32 * 1024 * 1024)
        // Verify ext4 superblock magic (0xEF53 little-endian) at byte offset 1024 + 0x38
        let ext4Magic = try store.read(offset: 1024 + 0x38, length: 2, generation: 3)
        #expect(Array(ext4Magic) == [0x53, 0xEF])

        // Legacy v1 (64 MiB) metadata on disk must automatically trigger atomic re-seed to current v2 (32 GiB)
        let legacyMeta = MicrotermSparseDiskMetadata(
            uid: "legacy-v1-64m",
            sizeBytes: 64 * 1024 * 1024,
            blockSize: 4096,
            seedFormatVersion: 1,
            generation: 1
        )
        try JSONEncoder().encode(legacyMeta).write(to: store.metadataURL, options: .atomic)
        let upgradedStore = MicrotermSparseDiskStore(microtermDirectoryURL: dir)
        upgradedStore.activateGeneration(1)
        #expect(upgradedStore.currentMetadata() == nil)
        let upgradedMeta = try upgradedStore.ensureDiskSeeded(fromGzippedTemplateURL: realBridge.dataDiskSeedURL, generation: 1)
        #expect(upgradedMeta.sizeBytes == MicrotermSparseDiskMetadata.defaultLogicalCapacityBytes)
        #expect(upgradedMeta.seedFormatVersion == MicrotermSparseDiskMetadata.currentSeedFormatVersion)

        // Host-backed read-only rootfs image store streams gzipped rootfs cleanly & enforces GenerationGate
        let (synAssetsURL, _) = try makeSyntheticBundles(in: dir)
        let synBundle = try MicrotermAssetBundle.load(from: synAssetsURL)
        let roStore = MicrotermReadOnlyImageStore(microtermDirectoryURL: dir)
        roStore.activateGeneration(1)
        let rawSize = try roStore.ensureImagePrepared(
            fromGzippedURL: synBundle.rootfsGzipURL,
            gzipSHA256: synBundle.manifest.rootfsGzipSHA256,
            generation: 1
        )
        #expect(rawSize == 15) // "ROOTFS-DEBIAN13"
        #expect(try roStore.read(offset: 0, length: 15, generation: 1) == Data("ROOTFS-DEBIAN13".utf8))
        roStore.activateGeneration(2)
        #expect(throws: MicrotermSparseDiskError.staleGeneration(expected: 2, actual: 1)) {
            _ = try roStore.read(offset: 0, length: 4, generation: 1)
        }
    }

    // MARK: - 4. MicrotermRunningExecution & MicrotermPTYSession

    @Test("MicrotermRunningExecution enforces stdin .null rejection, credit refill, and 300ms orphan drain grace")
    func runningExecutionSemantics() async throws {
        let credits = OSAllocatedUnfairLock<[(MicrotermStreamCreditChannel, UInt32)]>(initialState: [])
        let forceClosed = OSAllocatedUnfairLock<Bool>(initialState: false)

        let exec = MicrotermRunningExecution(
            handle: ExecutionHandle(runtimeID: .localMicroterm, sessionID: SessionID()),
            streamID: 7,
            stdinMode: .null,
            mergeStderr: false,
            timeout: nil,
            postExitDrainGrace: .milliseconds(50),
            sendStdinHandler: { _, _ in },
            signalHandler: { _, _ in },
            creditHandler: { _, ch, delta in credits.withLock { $0.append((ch, delta)) } },
            forceCloseHandler: { _ in forceClosed.withLock { $0 = true } }
        )

        // ExecStdinMode.null must fail closed with .stdinClosed
        await #expect(throws: RuntimeError.stdinClosed) {
            try await exec.sendStdin(Data("x".utf8))
        }

        // Emit >128 KiB to trigger stdout credit refill
        let bigChunk = Data(repeating: 0x61, count: 140 * 1024)
        exec.yieldOutput(stream: .stdout, data: bigChunk)
        // Simulate process exit while orphan grandchild keeps stderr open -> drain grace finishes cleanly
        exec.notifyProcessExited(exitCode: 0, signal: nil)

        var receivedBytes = 0
        var sawExitCode: Int32?
        for try await ev in exec.events {
            switch ev {
            case .output(.stdout, let data): receivedBytes += data.count
            case .output(.stderr, _): break
            case .exited(let code, _): sawExitCode = code
            }
        }
        #expect(receivedBytes == 140 * 1024)
        #expect(sawExitCode == 0)
        #expect(forceClosed.withLock { $0 })
        #expect(credits.withLock { $0.first?.0 == .stdout && ($0.first?.1 ?? 0) >= 140 * 1024 })
    }

    @Test("MicrotermPTYSession enforces bounded 512 KiB scrollback ceiling without crashing")
    func ptyBoundedScrollback() async throws {
        let pty = MicrotermPTYSession(
            sessionID: SessionID(),
            streamID: 9,
            writeHandler: { _, _ in },
            resizeHandler: { _, _ in },
            closeHandler: { _ in },
            creditHandler: { _, _, _ in }
        )
        // Push 768 KiB before consumer starts pulling -> oldest chunks evicted to stay <= 512 KiB
        for i in 0..<12 {
            pty.yieldOutput(Data(repeating: UInt8(65 + i), count: 64 * 1024))
        }
        pty.finish(error: nil)

        var total = 0
        for try await chunk in pty.outputStream {
            total += chunk.count
        }
        #expect(total <= MicrotermPTYSession.maxBufferedBytes)
        #expect(total > 0)
    }

    // MARK: - 5. Debian 13 DEB822 Mirrors & 3-Core RuntimeCatalog

    @Test("Debian 13 DEB822 mirror rendering validates HTTPS and Microterm adapter declares Debian/.bash capabilities")
    func debianMirrorsAndAdapterDescriptor() async throws {
        let dir = try makeTempDir("mt-adapter")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (assetsURL, bridgeURL) = try makeSyntheticBundles(in: dir)

        let official = try #require(MirrorCatalog.debianMirrors.first)
        let action = MirrorConfigRenderer.configAction(for: .debian, activeMirror: official)
        if case let .write(guestPath, content) = action {
            #expect(guestPath == "/etc/apt/sources.list.d/debian.sources")
            #expect(content.contains("Suites: trixie trixie-updates"))
            #expect(content.contains("URIs: https://deb.debian.org/debian"))
            #expect(content.contains("Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg"))
        } else {
            Issue.record("Expected .write action for Debian mirror")
        }

        // Adapter descriptor & capabilities
        let adapter = MicrotermRuntimeAdapter(
            baseDirectory: dir,
            assetBundleOverrideURL: assetsURL,
            bridgeBundleOverrideURL: bridgeURL
        )
        #expect(adapter.descriptor.id == .localMicroterm)
        #expect(adapter.descriptor.shellDialect == .bash)
        #expect(adapter.supportedMirrorCategories == [.debian, .pip, .npm])
        #expect(adapter.alpineBranch.isEmpty)

        #expect(MicrotermRuntimeAdapter.guestMemoryMiB == 1024)
        #expect(MicrotermRuntimeAdapter.maxWasmPages == 20480)
        #expect(MicrotermRuntimeAdapter.guestRAMBudgetBytes == Int64(1024 * 1024 * 1024))

        let usage = try await adapter.storageUsageSnapshot()
        #expect(usage.guestRAMBudgetBytes == Int64(1024 * 1024 * 1024))
        #expect(usage.rootfsImageBytes == 35)

        // Single local engine catalog (.localMicroterm) + legacy "ish-arm64" preference migration
        let suiteName = "dev.miniharness.test.mt.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set(RuntimeID.legacyLocalISH.rawValue, forKey: RuntimeRegistry.preferredLocalRuntimeDefaultsKey)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let envStore = LocalEnvironmentStore(storageURL: dir.appendingPathComponent("env.json"))
        let catalog = RuntimeFactory.makeLocalRuntimeCatalog(
            baseDirectory: dir,
            dnsSettingsStore: ContainerDNSSettingsStore(defaults: defaults),
            mirrorStore: MirrorConfigurationStore(defaults: defaults),
            environmentStore: envStore,
            microtermAssetBundleOverrideURL: assetsURL,
            microtermBridgeBundleOverrideURL: bridgeURL,
            microtermOSSupportedOverride: true
        )
        #expect(catalog.map(\.descriptor.id) == [.localMicroterm])
        #expect(catalog[0].descriptor.availability == .eligible)

        let redactor = try Redactor()
        let sshStore = try SSHConfigStore(
            storageURL: dir.appendingPathComponent("ssh.json"),
            secretVault: MicrotermTestSecretVault(),
            redactor: redactor
        )
        let registry = RuntimeRegistry(
            localCatalog: catalog,
            sshConfigStore: sshStore,
            userDefaultsSuiteName: suiteName
        )
        let snap = registry.activeLocalSnapshot
        #expect(snap.catalog.map(\.id) == [.localMicroterm])
        #expect(snap.effectiveRuntimeID == .localMicroterm)
        #expect(snap.fallbackReason == nil)
        #expect(defaults.string(forKey: RuntimeRegistry.preferredLocalRuntimeDefaultsKey) == RuntimeID.localMicroterm.rawValue)

        // Loopback SSRF guard blocks lockdownd (62078), loopback VPN (10.7.0.0/24), and host loopback
        #expect(LoopbackSSRFGuard.isBlockedLocalRuntimeEgress(addressFamily: AF_INET, bytes: [127, 0, 0, 1], port: 8080))
        #expect(LoopbackSSRFGuard.isBlockedLocalRuntimeEgress(addressFamily: AF_INET, bytes: [10, 7, 0, 1], port: 443))
        #expect(LoopbackSSRFGuard.isBlockedLocalRuntimeEgress(addressFamily: AF_INET, bytes: [1, 1, 1, 1], port: 62078))
        #expect(!LoopbackSSRFGuard.isBlockedLocalRuntimeEgress(addressFamily: AF_INET, bytes: [1, 1, 1, 1], port: 443))
    }

    // MARK: - 6. Live Real-Device / WebKit End-to-End Boot, Exec, 9P Mount & PTY

    @Test("Live Microterm WKWebView boots Debian 13, executes shell commands, mounts /workspaces 9P, and runs PTY")
    func liveMicrotermBootExecAndMountE2E() async throws {
        guard MicrotermAvailability.evaluate() == .eligible else {
            return
        }

        let dir = try makeTempDir("mt-live-e2e")
        defer { try? FileManager.default.removeItem(at: dir) }

        let suiteName = "dev.miniharness.test.mt-live.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let adapter = MicrotermRuntimeAdapter(
            baseDirectory: dir,
            dnsSettingsStore: ContainerDNSSettingsStore(defaults: defaults),
            mirrorStore: MirrorConfigurationStore(defaults: defaults),
            environmentStore: LocalEnvironmentStore(storageURL: dir.appendingPathComponent("env.json"))
        )

        // Seed a host file inside /workspaces with a known mtime to verify live 9P R/W & spec-compliant Filestat timestamps
        try adapter.storageLayout.ensureBaseDirectoriesExist()
        let hostProbeURL = adapter.workspacesDirectoryURL.appendingPathComponent("host-probe.txt")
        try Data("HELLO_FROM_IOS_HOST\n".utf8).write(to: hostProbeURL)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_714_521_600)],
            ofItemAtPath: hostProbeURL.path
        )

        do {
            try await adapter.prepare()
            try await adapter.boot()
        } catch {
            let logs = adapter.recentBootLogs().joined(separator: "\n")
            Issue.record("Microterm live boot failed: \(error)\n--- BOOT LOGS ---\n\(logs)")
            await adapter.shutdown()
            throw error
        }
        defer {
            Task { await adapter.shutdown() }
        }

        #expect(await adapter.currentState == .ready)
        #expect(adapter.currentBootStage == .ready)

        // 1. Exec shell command inside Debian 13 guest + verify default DNS 10.0.2.2 + 9P bidirectional R/W + 32 GiB overlay capacity
        let sessionCtx = RuntimeSessionContext(sessionID: SessionID(), workingDirectory: "/workspaces")
        let req = ExecRequest(
            executable: "/bin/bash",
            arguments: [
                "-c",
                "uname -m; grep PRETTY_NAME /etc/os-release; cat /etc/resolv.conf; cat /workspaces/host-probe.txt; echo GUEST_WRITE_OK > /workspaces/guest-reply.txt; echo OVERLAY_WRITE_OK > /root/overlay-probe.txt; cat /root/overlay-probe.txt; df -B1 / | tail -n 1 | awk '{print \"OVERLAY_BYTES=\"$2\" AVAIL_BYTES=\"$4}'; df -i / | tail -n 1 | awk '{print \"OVERLAY_INODES=\"$2}'"
            ],
            workingDirectory: "/workspaces",
            environment: [:],
            timeout: .seconds(20),
            mergeStderr: false,
            stdinMode: .null
        )
        let running = try await adapter.spawn(req, in: sessionCtx)
        var stdout = Data()
        var stderr = Data()
        var exitCode: Int32 = -1
        for try await ev in running.events {
            switch ev {
            case .output(.stdout, let data): stdout.append(data)
            case .output(.stderr, let data): stderr.append(data)
            case .exited(let code, _): exitCode = code
            }
        }
        let outText = String(decoding: stdout, as: UTF8.self)
        let errText = String(decoding: stderr, as: UTF8.self)
        #expect(exitCode == 0, "Exec failed (code=\(exitCode)): stderr=\(errText) stdout=\(outText)")
        #expect(outText.contains("aarch64"))
        #expect(outText.contains("Debian"))
        #expect(outText.contains("nameserver 10.0.2.2"))
        #expect(outText.contains("HELLO_FROM_IOS_HOST"))
        #expect(outText.contains("OVERLAY_WRITE_OK"))

        // Verify mounted overlayfs reports ~32 GiB capacity (>30 GiB) and >500k inodes
        let overlayBytesLine = outText.split(separator: "\n").first { $0.contains("OVERLAY_BYTES=") }
        let overlayInodesLine = outText.split(separator: "\n").first { $0.contains("OVERLAY_INODES=") }
        let overlayBytes = overlayBytesLine
            .flatMap { $0.split(separator: " ").first(where: { $0.hasPrefix("OVERLAY_BYTES=") }) }
            .flatMap { Int64($0.replacingOccurrences(of: "OVERLAY_BYTES=", with: "")) } ?? 0
        let overlayInodes = overlayInodesLine
            .flatMap { Int64($0.replacingOccurrences(of: "OVERLAY_INODES=", with: "")) } ?? 0
        #expect(overlayBytes > 30 * 1024 * 1024 * 1024, "Expected >30 GiB overlay capacity, got \(overlayBytes). Output:\n\(outText)")
        #expect(overlayInodes > 500_000, "Expected >500k overlay inodes, got \(overlayInodes). Output:\n\(outText)")

        let guestReplyURL = adapter.workspacesDirectoryURL.appendingPathComponent("guest-reply.txt")
        let replyText = try String(contentsOf: guestReplyURL, encoding: .utf8)
        #expect(replyText.contains("GUEST_WRITE_OK"))

        // 2. Verify chunked pipe stdin (>128 KiB, crossing 16 KiB bulk frame & 64 KiB pipe buffer) + closeStdin EOF
        var bigPayload = Data(capacity: 128 * 1024)
        for i in 0..<(128 * 1024) {
            bigPayload.append(UInt8((i &* 29 &+ 5) & 0xFF))
        }
        let pipeReq = ExecRequest(
            executable: "/bin/cat",
            arguments: [],
            workingDirectory: "/workspaces",
            environment: [:],
            timeout: .seconds(20),
            mergeStderr: false,
            stdinMode: .pipe
        )
        let pipeExec = try await adapter.spawn(pipeReq, in: sessionCtx)
        try await pipeExec.sendStdin(bigPayload)
        await pipeExec.closeStdin()
        var pipeOut = Data()
        var pipeCode: Int32 = -1
        for try await ev in pipeExec.events {
            switch ev {
            case .output(.stdout, let data): pipeOut.append(data)
            case .exited(let code, _): pipeCode = code
            default: break
            }
        }
        #expect(pipeCode == 0)
        #expect(pipeOut.count == bigPayload.count)
        #expect(SHA256.hash(data: pipeOut) == SHA256.hash(data: bigPayload))

        // 2b. Verify > 6 KiB command + custom env passes 64 KiB control frame & dynamic guestd cmd buffer
        let longPadding = String(repeating: "x", count: 6 * 1024)
        let longCmdReq = ExecRequest(
            executable: "/bin/bash",
            arguments: ["-c", "echo \"LONG_CMD_OK=${#LONG_VAR} PAD=${#1}\"", "--", longPadding],
            workingDirectory: "/workspaces",
            environment: ["LONG_VAR": String(repeating: "v", count: 512)],
            timeout: .seconds(15),
            mergeStderr: true,
            stdinMode: .null
        )
        let longExec = try await adapter.spawn(longCmdReq, in: sessionCtx)
        var longOut = Data()
        var longCode: Int32 = -1
        for try await ev in longExec.events {
            switch ev {
            case .output(_, let data): longOut.append(data)
            case .exited(let code, _): longCode = code
            }
        }
        let longText = String(decoding: longOut, as: UTF8.self)
        #expect(longCode == 0, "Long command failed: \(longText)")
        #expect(longText.contains("LONG_CMD_OK=512 PAD=6144"), "Unexpected long command output: \(longText)")

        // 2c. Verify guest VFS writeFile/readFile > 64 KiB & fast single-process listDirectory(/usr/bin)
        let vfs = adapter.fileSystem(for: sessionCtx)
        var guestBig = Data(capacity: 96 * 1024)
        for i in 0..<(96 * 1024) {
            guestBig.append(UInt8((i &* 17 &+ 3) & 0xFF))
        }
        try await vfs.writeFile(guestBig, at: "/tmp/vfs-big-test.bin", createIntermediateDirectories: false)
        let guestBigRead = try await vfs.readFile(at: "/tmp/vfs-big-test.bin")
        #expect(guestBigRead == guestBig)
        let usrBinEntries = try await vfs.listDirectory(at: "/usr/bin")
        #expect(usrBinEntries.count > 50)

        // 2d. Verify 9P /workspaces: paginated readdir (>1000 files), relative symlink, and touch mtime
        let manyDir = adapter.workspacesDirectoryURL.appendingPathComponent("many-files", isDirectory: true)
        try FileManager.default.createDirectory(at: manyDir, withIntermediateDirectories: true)
        for i in 0..<1100 {
            try Data().write(to: manyDir.appendingPathComponent(String(format: "f-%04d", i)))
        }
        let ninePReq = ExecRequest(
            executable: "/bin/bash",
            arguments: [
                "-c",
                """
                set -eu
                echo "MANY_COUNT=$(ls -1 /workspaces/many-files | wc -l | tr -d ' ')"
                ln -sf host-probe.txt /workspaces/rel-probe-link
                echo "LINK_TGT=$(readlink /workspaces/rel-probe-link)"
                echo "LINK_DATA=$(cat /workspaces/rel-probe-link)"
                echo "MTIME=$(stat -c '%Y' /workspaces/host-probe.txt)"
                """
            ],
            workingDirectory: "/workspaces",
            environment: [:],
            timeout: .seconds(20),
            mergeStderr: true,
            stdinMode: .null
        )
        let ninePExec = try await adapter.spawn(ninePReq, in: sessionCtx)
        var ninePOut = Data()
        var ninePCode: Int32 = -1
        for try await ev in ninePExec.events {
            switch ev {
            case .output(_, let data): ninePOut.append(data)
            case .exited(let code, _): ninePCode = code
            }
        }
        let ninePText = String(decoding: ninePOut, as: UTF8.self)
        #expect(ninePCode == 0, "9P probe failed (code=\(ninePCode)):\n\(ninePText)")
        #expect(ninePText.contains("MANY_COUNT=1100"), "Expected paginated 9P readdir to list all 1100 files:\n\(ninePText)")
        #expect(ninePText.contains("LINK_TGT=host-probe.txt"), "Expected 9P readlink to succeed:\n\(ninePText)")
        #expect(ninePText.contains("LINK_DATA=HELLO_FROM_IOS_HOST"), "Expected 9P relative symlink read to succeed:\n\(ninePText)")
        #expect(ninePText.contains("MTIME=1714521600"), "Expected spec-compliant 9P WASI Filestat mtime (2024-05-01T00:00:00Z):\n\(ninePText)")

        // 3. Verify interactive PTY open inherits environment & custom command, write, read, and close
        let pty = try await adapter.openPTY(
            in: sessionCtx,
            size: PTYSize(columns: 80, rows: 24),
            command: nil,
            environment: ["MH_PTY_ENV_TEST": "PTY_ENV_OK"]
        )
        try await pty.write(Data("echo \"PTY_E2E_OK $MH_PTY_ENV_TEST\"\nexit\n".utf8))
        var ptyOut = Data()
        for try await chunk in pty.outputStream {
            ptyOut.append(chunk)
            if String(decoding: ptyOut, as: UTF8.self).contains("PTY_E2E_OK PTY_ENV_OK") {
                break
            }
        }
        await pty.close()
        #expect(String(decoding: ptyOut, as: UTF8.self).contains("PTY_E2E_OK PTY_ENV_OK"))

        await adapter.shutdown()
        #expect(await adapter.currentState == .stopped)
    }

    @Test("Live Microterm guest passes full network matrix: clock.set, ICMP ping, TCP/HTTPS, pre-connect RST, multi-DNS failover & 2 MiB downlink backpressure")
    func liveMicrotermNetworkingE2E() async throws {
        guard MicrotermAvailability.evaluate() == .eligible else {
            return
        }

        let dir = try makeTempDir("mt-live-net")
        defer { try? FileManager.default.removeItem(at: dir) }

        let suiteName = "dev.miniharness.test.mt-net.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let dnsStore = ContainerDNSSettingsStore(defaults: defaults)

        let adapter = MicrotermRuntimeAdapter(
            baseDirectory: dir,
            dnsSettingsStore: dnsStore,
            mirrorStore: MirrorConfigurationStore(defaults: defaults),
            environmentStore: LocalEnvironmentStore(storageURL: dir.appendingPathComponent("env.json"))
        )

        try await adapter.prepare()
        try await adapter.boot()
        defer {
            Task { await adapter.shutdown() }
        }

        let sessionCtx = RuntimeSessionContext(sessionID: SessionID(), workingDirectory: "/workspaces")
        let expectedYear = Calendar(identifier: .gregorian).component(.year, from: Date())

        // 1. Verify native clock.set, gateway + external ICMP ping, direct IPv4 TCP, HTTPS TLS, pre-connect RST, and 2 MiB backpressured download
        let probeReq = ExecRequest(
            executable: "/bin/bash",
            arguments: [
                "-c",
                """
                set -u
                echo "GUEST_YEAR=$(date -u +%Y)"
                ping -c 1 -W 3 10.0.2.2 >/dev/null 2>&1 && echo "PING_GW=OK" || echo "PING_GW=FAIL"
                ping -c 2 -W 4 1.1.1.1 >/dev/null 2>&1 && echo "PING_EXT=OK" || echo "PING_EXT=FAIL"
                IP_CODE=$(curl --max-time 8 -sS -o /dev/null -w "%{http_code}" http://1.1.1.1)
                echo "IP_HTTP=$IP_CODE"
                HTTPS_CODE=$(curl --max-time 10 -sS -o /dev/null -w "%{http_code}" https://deb.debian.org)
                echo "HTTPS_HTTP=$HTTPS_CODE"
                RST_OUT=$(curl --max-time 3 -sS http://169.254.169.254:80 2>&1); RST_RC=$?
                echo "RST_RC=$RST_RC RST_MSG=$RST_OUT"
                DL_BYTES=$(curl --max-time 20 -sS -r 0-2097151 https://deb.debian.org/debian/dists/trixie/main/binary-arm64/Packages.gz | wc -c | tr -d ' ')
                echo "DL_BYTES=$DL_BYTES"
                """
            ],
            workingDirectory: "/workspaces",
            environment: [:],
            timeout: .seconds(35),
            mergeStderr: true,
            stdinMode: .null
        )
        let running = try await adapter.spawn(probeReq, in: sessionCtx)
        var out = Data()
        for try await ev in running.events {
            if case .output(_, let data) = ev {
                out.append(data)
            }
        }
        let report = String(decoding: out, as: UTF8.self)
        #expect(report.contains("GUEST_YEAR=\(expectedYear)"), "Expected native clock.set to sync UTC year \(expectedYear). Report:\n\(report)")
        #expect(report.contains("PING_GW=OK"), "Expected gateway ping 10.0.2.2 to succeed. Report:\n\(report)")
        #expect(report.contains("PING_EXT=OK"), "Expected unprivileged Darwin ICMP ping 1.1.1.1 to succeed. Report:\n\(report)")
        #expect(report.contains("IP_HTTP=301") || report.contains("IP_HTTP=200") || report.contains("IP_HTTP=302"),
                "Expected raw IPv4 TCP curl to http://1.1.1.1 to succeed. Report:\n\(report)")
        #expect(report.contains("HTTPS_HTTP=200") || report.contains("HTTPS_HTTP=301") || report.contains("HTTPS_HTTP=302"),
                "Expected DNS + TLS HTTPS curl to https://deb.debian.org to succeed. Report:\n\(report)")
        #expect(report.contains("RST_RC=7"), "Expected immediate pre-connect TCP RST (curl exit 7) on blocked 169.254.169.254:80. Report:\n\(report)")
        #expect(report.contains("DL_BYTES=2097152"), "Expected exact 2 MiB downlink transfer with zero dropped frames. Report:\n\(report)")

        // 2. Verify multi-DNS automatic failover: unreachable blackhole TEST-NET-1 first, working DNS second
        let sysDNS = ContainerDNSSettingsStore.parseActiveNameservers(fromResolvConf: ContainerDNSSettingsStore.readSystemResolvConf())
        let workingDNS = sysDNS.first ?? "1.1.1.1"
        _ = dnsStore.saveCustomServers(from: "192.0.2.1\n\(workingDNS)")
        dnsStore.setMode(.custom)
        _ = try await adapter.applyConfiguredDNS()

        let failoverReq = ExecRequest(
            executable: "/bin/bash",
            arguments: [
                "-c",
                "curl --max-time 10 -sS -o /dev/null -w 'FAILOVER_HTTP=%{http_code}\n' https://deb.debian.org"
            ],
            workingDirectory: "/workspaces",
            environment: [:],
            timeout: .seconds(15),
            mergeStderr: true,
            stdinMode: .null
        )
        let failoverExec = try await adapter.spawn(failoverReq, in: sessionCtx)
        var failoverOut = Data()
        var failoverCode: Int32 = -1
        for try await ev in failoverExec.events {
            switch ev {
            case .output(_, let data): failoverOut.append(data)
            case .exited(let code, _): failoverCode = code
            }
        }
        let failoverReport = String(decoding: failoverOut, as: UTF8.self)
        #expect(failoverCode == 0, "Multi-DNS failover probe failed:\n\(failoverReport)")
        #expect(failoverReport.contains("FAILOVER_HTTP=200") || failoverReport.contains("FAILOVER_HTTP=301") || failoverReport.contains("FAILOVER_HTTP=302"),
                "Expected DNS failover from dead 192.0.2.1 to \(workingDNS) to succeed. Report:\n\(failoverReport)")

        await adapter.shutdown()
    }

    @Test("MicrotermRuntimeAdapter.composeExecCommand places -- before KEY=VAL and transport rejects oversized RPC payloads without leaking pending slots")
    func composeExecCommandAndOversizedRPCGuard() async throws {
        let withEnv = MicrotermRuntimeAdapter.composeExecCommand(
            executable: "/bin/bash",
            arguments: ["-c", "echo hi"],
            environment: ["B": "x'y", "A": "1"]
        )
        #expect(withEnv == "exec env -- A='1' B='x'\\''y' '/bin/bash' '-c' 'echo hi'")

        let withoutEnv = MicrotermRuntimeAdapter.composeExecCommand(
            executable: "/bin/echo",
            arguments: ["ok"],
            environment: [:]
        )
        #expect(withoutEnv == "exec '/bin/echo' 'ok'")

        final class NoopDelegate: MicrotermTransportDelegate, @unchecked Sendable {
            func microtermTransportConnected(generation: UInt64) {}
            func microtermTransportDisconnected(generation: UInt64, reason: String) {}
            func microtermReceivedEvent(generation: UInt64, name: String, payload: [String: Any]) {}
            func microtermReceivedStreamData(generation: UInt64, kind: MicrotermMHRCKind, streamID: UInt32, data: Data) {}
        }

        let transport = MicrotermDualChannelTransport(
            generation: 1,
            expectedOrigin: "http://127.0.0.1:9999",
            bridgePathToken: "tok",
            bridgeSubprotocol: "mh-mt-oversized",
            delegate: NoopDelegate(),
            hostCallHandler: { _, _, _, _ in ([:], Data()) }
        )
        let oversizedCommand = String(repeating: "A", count: MicrotermMHRCChannel.control.maxPayloadBytes + 128)
        do {
            _ = try await transport.sendRPCRequest(
                method: "proc.spawn",
                params: ["streamID": 1, "cwd": "/workspaces", "command": oversizedCommand],
                timeout: .seconds(1)
            )
            Issue.record("Expected MicrotermMHRCDecodeError.payloadTooLarge")
        } catch let error as MicrotermMHRCDecodeError {
            if case .payloadTooLarge(let actual, let limit) = error {
                #expect(actual > limit)
                #expect(limit == MicrotermMHRCChannel.control.maxPayloadBytes)
            } else {
                Issue.record("Expected payloadTooLarge, got \(error)")
            }
        }
        #expect(transport.pendingRPCCount == 0)
    }

    @Test("ToolExecutionEngine turns RuntimeError.connectionLost and .notReady into model-recoverable tool errors instead of killing the Agent turn")
    func runtimeOOMDisconnectDoesNotKillAgentTurn() async throws {
        let dir = try makeTempDir("mt-oom-recover")
        defer { try? FileManager.default.removeItem(at: dir) }

        let layout = WorkspaceStorageLayout(baseDirectory: dir)
        final class DisconnectingRuntime: ExecutionRuntime, @unchecked Sendable {
            let descriptor = RuntimeDescriptor(
                id: .localMicroterm,
                displayName: "Local Linux (Microterm)",
                architecture: "aarch64",
                osSummary: "Debian 13",
                shellDialect: .bash,
                capabilities: [.interactivePTY, .backgroundProcesses]
            )
            private let layout: WorkspaceStorageLayout
            private let nextError = OSAllocatedUnfairLock<RuntimeError>(
                initialState: .connectionLost(reason: "WebKit WebContent process terminated unexpectedly (Jetsam or system reclaim).")
            )
            init(layout: WorkspaceStorageLayout) { self.layout = layout }
            func setNextError(_ err: RuntimeError) { nextError.withLock { $0 = err } }

            var currentState: RuntimeState { get async { .stopped } }
            nonisolated func subscribeState() -> AsyncStream<RuntimeState> {
                AsyncStream { $0.yield(.stopped); $0.finish() }
            }
            func prepare() async throws {}
            func boot() async throws {}
            func suspend() async {}
            func resume() async throws {}
            func shutdown() async {}
            func reclaimMemory(urgency: MemoryUrgency) async {}
            nonisolated func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem {
                MountedRuntimeFileSystem(runtimeID: descriptor.id, context: context, layout: layout)
            }
            func releaseSession(_ sessionID: SessionID) async {}
            func sessionStoragePaths(for sessionID: SessionID) async -> SessionStoragePaths {
                SessionStoragePaths.localDefault(for: sessionID)
            }
            func spawn(_ request: ExecRequest, in context: RuntimeSessionContext) async throws -> any RunningExecution {
                throw nextError.withLock { $0 }
            }
        }

        let sessionStore = try SessionStore(databaseURL: dir.appendingPathComponent("sessions.sqlite"))
        let session = try await sessionStore.createSession(
            title: "OOM Test",
            activeRuntimeID: .localMicroterm,
            workingDirectory: "/workspaces"
        )
        let sessionID = session.id
        let runtime = DisconnectingRuntime(layout: layout)
        let registry = ToolRegistry()
        try await registry.register(ShellExecTool())
        let engine = ToolExecutionEngine(
            registry: registry,
            policyEngine: PolicyEngine(),
            loopDetector: ToolLoopDetector(),
            hookPipeline: AgentHookPipeline(),
            sessionStore: sessionStore,
            fileEditGuard: FileEditGuard(layout: layout),
            planStore: PlanStore(sessionStore: sessionStore),
            processRegistry: BackgroundProcessRegistry(),
            redactor: try Redactor()
        )
        let runtimeContext = RuntimeSessionContext(sessionID: sessionID, workingDirectory: "/workspaces")

        let oomOutcome = try await engine.execute(
            ToolCallRecord(callID: "oom-1", toolName: "shell_exec", argumentsJSON: #"{"command":"perl memprobe.pl"}"#),
            runtimeContext: runtimeContext,
            runtime: runtime
        )
        #expect(oomOutcome.result.isError)
        #expect(oomOutcome.result.errorCode == "runtime_connection_lost")
        #expect(oomOutcome.result.output.contains("Jetsam"))

        runtime.setNextError(.notReady(currentState: .stopped))
        let notReadyOutcome = try await engine.execute(
            ToolCallRecord(callID: "oom-2", toolName: "shell_exec", argumentsJSON: #"{"command":"free -m"}"#),
            runtimeContext: runtimeContext,
            runtime: runtime
        )
        #expect(notReadyOutcome.result.isError)
        #expect(notReadyOutcome.result.errorCode == "runtime_not_ready")
        #expect(notReadyOutcome.result.output.contains("stopped"))

        #expect(TurnFailureCategory.inferred(fromCode: "runtime_connection_lost", domain: .transientInfra) == .connectionLost)
        #expect(TurnFailureCategory.inferred(fromCode: "runtime_not_ready", domain: .transientInfra) == .connectionLost)
    }

    @Test("AgentOrchestrator baselines prior crashes on new sessions and injects a one-shot runtime restart notice after mid-turn crash")
    func orchestratorSurfacesUnexpectedRuntimeRestartOnce() async throws {
        let dir = try makeTempDir("mt-restart-notice")
        defer { try? FileManager.default.removeItem(at: dir) }

        let layout = WorkspaceStorageLayout(baseDirectory: dir)
        final class RestartReportingRuntime: RuntimeInstanceLifecycleReporting, @unchecked Sendable {
            let descriptor = RuntimeDescriptor(
                id: .localMicroterm,
                displayName: "Local Linux (Microterm)",
                architecture: "aarch64",
                osSummary: "Debian 13",
                shellDialect: .bash,
                capabilities: [.interactivePTY, .backgroundProcesses]
            )
            private let layout: WorkspaceStorageLayout
            private let terminationLock = OSAllocatedUnfairLock<RuntimeTerminationRecord?>(
                initialState: RuntimeTerminationRecord(
                    sequence: 1,
                    stopReason: .webContentTerminated,
                    detail: "Stale crash from an earlier session",
                    lostState: "tmpfs cleared"
                )
            )
            init(layout: WorkspaceStorageLayout) { self.layout = layout }
            var currentState: RuntimeState { get async { .ready } }
            var lastUnexpectedTermination: RuntimeTerminationRecord? {
                get async { terminationLock.withLock { $0 } }
            }
            nonisolated func subscribeState() -> AsyncStream<RuntimeState> {
                AsyncStream { $0.yield(.ready); $0.finish() }
            }
            func prepare() async throws {}
            func boot() async throws {}
            func suspend() async {}
            func resume() async throws {}
            func shutdown() async {}
            func reclaimMemory(urgency: MemoryUrgency) async {}
            nonisolated func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem {
                MountedRuntimeFileSystem(runtimeID: descriptor.id, context: context, layout: layout)
            }
            func releaseSession(_ sessionID: SessionID) async {}
            func sessionStoragePaths(for sessionID: SessionID) async -> SessionStoragePaths {
                SessionStoragePaths.localDefault(for: sessionID)
            }
            func spawn(_ request: ExecRequest, in context: RuntimeSessionContext) async throws -> any RunningExecution {
                // Simulate WebContent OOM kill during tool execution, followed by adapter recovery.
                terminationLock.withLock {
                    $0 = RuntimeTerminationRecord(
                        sequence: 2,
                        stopReason: .webContentTerminated,
                        detail: "WebKit WebContent process terminated unexpectedly (Jetsam).",
                        lostState: "running processes and /tmp were discarded"
                    )
                }
                throw RuntimeError.connectionLost(reason: "WebKit WebContent process terminated unexpectedly (Jetsam).")
            }
        }

        final class CapturingLLMProvider: LLMProvider, @unchecked Sendable {
            let providerID = "stub-provider"
            let defaultModelID = "stub-model"
            let contextWindowTokens = 128_000
            let capturedRequests = OSAllocatedUnfairLock<[LLMRequest]>(initialState: [])

            func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
                let callNumber = capturedRequests.withLock { list -> Int in
                    list.append(request)
                    return list.count
                }
                return AsyncThrowingStream<LLMStreamEvent, Error> { cont in
                    if callNumber == 1 {
                        cont.yield(.toolCallDelta(LLMToolCallDelta(
                            index: 0,
                            callID: "tc-1",
                            toolName: "shell_exec",
                            argumentsDelta: #"{"command":"perl memprobe.pl"}"#
                        )))
                        cont.yield(.usage(TokenUsage(inputTokens: 10, outputTokens: 5)))
                        cont.yield(.finishReason(.toolCalls))
                    } else {
                        cont.yield(.textDelta("Recovered cleanly."))
                        cont.yield(.usage(TokenUsage(inputTokens: 10, outputTokens: 5)))
                        cont.yield(.finishReason(.stop))
                    }
                    cont.finish()
                }
            }
        }

        let sessionStore = try SessionStore(databaseURL: dir.appendingPathComponent("sessions.sqlite"))
        let session = try await sessionStore.createSession(
            title: "Restart Notice Test",
            activeRuntimeID: .localMicroterm,
            workingDirectory: "/workspaces"
        )
        let runtime = RestartReportingRuntime(layout: layout)
        let provider = CapturingLLMProvider()
        let planStore = PlanStore(sessionStore: sessionStore)
        let processRegistry = BackgroundProcessRegistry()
        let registry = ToolRegistry()
        try await registry.register(ShellExecTool())
        let hookPipeline = AgentHookPipeline()
        let toolEngine = ToolExecutionEngine(
            registry: registry,
            policyEngine: PolicyEngine(),
            loopDetector: ToolLoopDetector(),
            hookPipeline: hookPipeline,
            sessionStore: sessionStore,
            fileEditGuard: FileEditGuard(layout: layout),
            planStore: planStore,
            processRegistry: processRegistry,
            redactor: try Redactor()
        )
        let contextEngine = ContextEngine(
            sessionStore: sessionStore,
            planStore: planStore,
            processRegistry: processRegistry,
            hookPipeline: hookPipeline
        )
        let orchestrator = AgentOrchestrator(
            sessionID: session.id,
            runtime: runtime,
            llmProvider: provider,
            contextEngine: contextEngine,
            toolExecutionEngine: toolEngine,
            sessionStore: sessionStore,
            planStore: planStore,
            processRegistry: processRegistry,
            hookPipeline: hookPipeline
        )

        // Turn 1: Step 1 must NOT see stale sequence=1 crash; tool triggers sequence=2 crash;
        // Step 2 must see the restart notice in Runtime Notices and finish without aborting the turn.
        let summary1 = try await orchestrator.runPrompt("Probe memory")
        #expect(summary1.finalText == "Recovered cleanly.")

        // Turn 2 (no new crash): Step 3 must NOT repeat the already-acknowledged sequence=2 notice.
        let summary2 = try await orchestrator.runPrompt("Check status")
        #expect(summary2.finalText == "Recovered cleanly.")

        let requests = provider.capturedRequests.withLock { $0 }
        #expect(requests.count == 3)

        func renderedTail(of request: LLMRequest) -> String {
            request.messages.last?.blocks.compactMap { block -> String? in
                if case .text(let s) = block { return s }
                return nil
            }.joined(separator: "\n") ?? ""
        }

        let step1Tail = renderedTail(of: requests[0])
        let step2Tail = renderedTail(of: requests[1])
        let step3Tail = renderedTail(of: requests[2])

        #expect(!step1Tail.contains("Stale crash"))
        #expect(!step1Tail.contains("unexpectedly terminated"))
        #expect(step2Tail.contains("### Runtime Notices"))
        #expect(step2Tail.contains("web_content_terminated"))
        #expect(step2Tail.contains("running processes and /tmp were discarded"))
        #expect(!step3Tail.contains("unexpectedly terminated"))
    }
}
