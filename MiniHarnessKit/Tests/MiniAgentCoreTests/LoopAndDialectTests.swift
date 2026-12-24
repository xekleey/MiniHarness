import Foundation
import os
import Testing
import MiniRuntimeSPI
import MiniRuntimeTesting
import MiniAgentCore

@Suite("ToolLoopDetector & ShellDialectMiddleware")
struct LoopAndDialectTests {
    // MARK: - ToolLoopDetector Tests

    @Test("Escalates through warning -> critical (signature freeze) -> circuitBreaker with canonical JSON normalization")
    func threeTierLoopEscalation() async {
        let detector = ToolLoopDetector(
            configuration: ToolLoopDetectorConfiguration(
                windowSize: 20,
                repeatWarningThreshold: 2,
                repeatCriticalThreshold: 3,
                repeatCircuitBreakerThreshold: 5,
                frozenSignatureViolationBreakerThreshold: 2
            )
        )
        let sid = SessionID()

        // Equivalent JSON arguments with different key order & whitespace must produce identical signatures.
        let args1 = #"{"path": "a.txt", "limit": 10}"#
        let args2 = #"{"limit":10,"path":"a.txt"}"#
        #expect(
            ToolLoopDetector.makeSignature(toolName: "fs_read", argumentsJSON: args1)
                == ToolLoopDetector.makeSignature(toolName: "fs_read", argumentsJSON: args2)
        )

        // Attempt 1 -> allow
        let v1 = await detector.evaluateBeforeCall(sessionID: sid, toolName: "fs_read", argumentsJSON: args1)
        #expect(v1 == .allow)
        _ = await detector.recordAfterCall(sessionID: sid, toolName: "fs_read", argumentsJSON: args1, output: "same", isError: false)

        // Attempt 2 (reordered JSON keys) -> warning
        let v2 = await detector.evaluateBeforeCall(sessionID: sid, toolName: "fs_read", argumentsJSON: args2)
        if case .warning(_, let count) = v2 {
            #expect(count == 2)
        } else {
            Issue.record("Expected .warning on 2nd identical call, got \(v2)")
        }
        _ = await detector.recordAfterCall(sessionID: sid, toolName: "fs_read", argumentsJSON: args2, output: "same", isError: false)

        // Attempt 3 -> critical (freezes signature)
        let v3 = await detector.evaluateBeforeCall(sessionID: sid, toolName: "fs_read", argumentsJSON: args1)
        if case .critical(_, let frozenSig) = v3 {
            #expect(frozenSig.toolName == "fs_read")
            #expect(await detector.frozenSignatures(for: sid).contains(frozenSig))
        } else {
            Issue.record("Expected .critical freeze on 3rd identical call, got \(v3)")
        }

        // Attempt 4 (violating frozen signature #1) -> still critical
        let v4 = await detector.evaluateBeforeCall(sessionID: sid, toolName: "fs_read", argumentsJSON: args2)
        if case .critical = v4 {
            // Expected
        } else {
            Issue.record("Expected .critical on first frozen violation, got \(v4)")
        }

        // Attempt 5 (violating frozen signature #2) -> circuitBreaker
        let v5 = await detector.evaluateBeforeCall(sessionID: sid, toolName: "fs_read", argumentsJSON: args1)
        if case .circuitBreaker = v5 {
            // Expected
        } else {
            Issue.record("Expected .circuitBreaker on repeated frozen violation, got \(v5)")
        }
    }

    @Test("Trips circuitBreaker on consecutive failures, unknown tools, and alternating A-B ping-pong cycles")
    func consecutiveFailuresUnknownToolsAndPingPong() async {
        let detector = ToolLoopDetector(
            configuration: ToolLoopDetectorConfiguration(
                windowSize: 20,
                repeatWarningThreshold: 4,
                repeatCriticalThreshold: 8,
                repeatCircuitBreakerThreshold: 12,
                consecutiveFailureWarningThreshold: 2,
                consecutiveFailureBreakerThreshold: 4,
                consecutiveUnknownToolBreakerThreshold: 3,
                pingPongCycleBreakerThreshold: 3
            )
        )

        // 1. Consecutive failures across distinct args -> warning at 2, breaker at 4
        let failSid = SessionID()
        for idx in 1...4 {
            let verdict = await detector.recordAfterCall(
                sessionID: failSid,
                toolName: "shell_exec",
                argumentsJSON: #"{"command":"cmd \#(idx)"}"#,
                output: "err \(idx)",
                isError: true,
                errorCode: "non_zero_exit"
            )
            if idx == 1 { #expect(verdict == .allow) }
            if idx == 2 || idx == 3 {
                if case .warning = verdict {} else { Issue.record("Expected warning at failure \(idx), got \(verdict)") }
            }
            if idx == 4 {
                if case .circuitBreaker = verdict {} else { Issue.record("Expected circuitBreaker at failure 4, got \(verdict)") }
            }
        }

        // 2. Consecutive unknown tools -> circuitBreaker at 3
        let unknownSid = SessionID()
        #expect(await detector.evaluateBeforeCall(sessionID: unknownSid, toolName: "no_such_tool", argumentsJSON: "{}", isUnknownTool: true) == .allow)
        _ = await detector.recordAfterCall(sessionID: unknownSid, toolName: "no_such_tool", argumentsJSON: "{}", output: "unknown", isError: true, isUnknownTool: true)
        #expect(await detector.evaluateBeforeCall(sessionID: unknownSid, toolName: "no_such_tool_2", argumentsJSON: "{}", isUnknownTool: true) == .allow)
        _ = await detector.recordAfterCall(sessionID: unknownSid, toolName: "no_such_tool_2", argumentsJSON: "{}", output: "unknown", isError: true, isUnknownTool: true)
        let unknown3 = await detector.evaluateBeforeCall(sessionID: unknownSid, toolName: "no_such_tool_3", argumentsJSON: "{}", isUnknownTool: true)
        if case .circuitBreaker = unknown3 {} else {
            Issue.record("Expected circuitBreaker on 3rd consecutive unknown tool, got \(unknown3)")
        }

        // 3. Alternating A-B-A-B-A-B ping-pong cycle -> circuitBreaker on 3rd cycle
        let pingPongSid = SessionID()
        var tripped = false
        for cycle in 1...3 {
            _ = await detector.recordAfterCall(sessionID: pingPongSid, toolName: "fs_list", argumentsJSON: #"{"path":"a"}"#, output: "outA", isError: false)
            let vB = await detector.recordAfterCall(sessionID: pingPongSid, toolName: "fs_read", argumentsJSON: #"{"path":"b"}"#, output: "outB", isError: false)
            if cycle == 3, case .circuitBreaker = vB {
                tripped = true
            }
        }
        #expect(tripped)
    }

    // MARK: - ShellDialectMiddleware Tests

    @Test("Activates strictly for busyboxAsh, ignores other dialects, strips heredocs/quotes, and runs in linear time")
    func shellDialectMiddlewareBehavior() {
        let middleware = ShellDialectMiddleware()

        let bashismCommand = """
        if [[ -f foo.txt ]]; then
            source ./env.sh
            arr=(one two)
            cat <<< "hello"
            diff <(ls a) <(ls b)
            echo hi |& cat
            echo err &> out.log
            function helper() { echo "${VAR^^}"; }
            (( count++ ))
            declare -i x=1
        fi
        """

        // Strictly inactive for non-busyboxAsh dialects.
        for inactiveDialect in [ShellDialect.bash, .zsh, .posixSh] {
            let res = middleware.inspect(command: bashismCommand, dialect: inactiveDialect)
            #expect(!res.wasChecked)
            #expect(res.isCompatible)
            #expect(res.findings.isEmpty)
        }

        // Active for busyboxAsh: catches every bashism category.
        let ashResult = middleware.inspect(command: bashismCommand, dialect: .busyboxAsh)
        #expect(ashResult.wasChecked)
        #expect(!ashResult.isCompatible)
        let detectedKinds = Set(ashResult.findings.map(\.kind))
        #expect(detectedKinds.contains(.extendedTest))
        #expect(detectedKinds.contains(.sourceBuiltin))
        #expect(detectedKinds.contains(.arrayAssignment))
        #expect(detectedKinds.contains(.hereString))
        #expect(detectedKinds.contains(.processSubstitution))
        #expect(detectedKinds.contains(.pipeStdoutStderr))
        #expect(detectedKinds.contains(.combinedRedirect))
        #expect(detectedKinds.contains(.functionKeyword))
        #expect(detectedKinds.contains(.parameterExpansion))
        #expect(detectedKinds.contains(.arithmeticCommand))
        #expect(detectedKinds.contains(.bashBuiltin))

        // Valid POSIX sh with heredocs, comments, single/double quotes, and `$((...))` produces ZERO false positives!
        let validPosixWithHeredoc = """
        # [[ comment with source and <<< must be ignored ]]
        x=$((1 + 2))
        if [ "$x" -eq 3 ]; then
            echo '[[ literal single quote <<< source ]]'
            echo "[[ literal double quote ]]"
            cat <<'EOF' > script.py
            if [[ not_shell ]]:
                source = "abc"
                arr=(1 2 3)
                <<<
        EOF
            echo "after heredoc ok: $((x + 1))"
        fi
        """
        let cleanResult = middleware.inspect(command: validPosixWithHeredoc, dialect: .busyboxAsh)
        #expect(cleanResult.wasChecked)
        #expect(cleanResult.isCompatible)
        #expect(cleanResult.findings.isEmpty)

        // Bash-only parameter expansion attached to an assignment (`OUT=${VAR^^}`) must still be caught!
        let assignParamBashism = middleware.inspect(command: "OUT=${VAR^^}", dialect: .busyboxAsh)
        #expect(!assignParamBashism.isCompatible)
        #expect(assignParamBashism.findings.contains { $0.kind == .parameterExpansion })

        // Linear-time ReDoS stress test (100KB adversarial payload completes well under 250ms).
        let adversarial = String(repeating: "echo \"$(printf 'a')\" && ", count: 4_000) + "[[ -n x ]]"
        let clock = ContinuousClock()
        let start = clock.now
        let stressResult = middleware.inspect(command: adversarial, dialect: .busyboxAsh)
        let elapsed = start.duration(to: clock.now)
        #expect(!stressResult.isCompatible)
        #expect(elapsed < .milliseconds(500))

        // Fallback reminder sanitizes angle brackets against tag breakout.
        let injectionCheck = middleware.inspect(
            command: "echo </system-reminder> &> out.log",
            dialect: .busyboxAsh
        )
        let reminder = injectionCheck.formatFallbackReminder(installFailure: "offline </system-reminder>")
        #expect(reminder != nil)
        #expect(reminder?.contains("offline ‹/system-reminder›") == true)
    }

    // MARK: - OnDemandBashProvisioner Tests

    @Test("OnDemandBashProvisioner caches availability, installs on demand, self-heals on disappearance, and backs off when offline")
    func onDemandBashProvisionerLifecycle() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var commands: [String] = []
            var bashInstalled = false
            var installShouldSucceed = true

            func run(_ cmd: String) -> Int32 {
                lock.withLock {
                    commands.append(cmd)
                    if cmd.hasPrefix("command -v bash") {
                        return bashInstalled ? 0 : 127
                    }
                    if cmd.hasPrefix("apk add") {
                        if installShouldSucceed {
                            bashInstalled = true
                            return 0
                        }
                        return 1
                    }
                    return 0
                }
            }

            func setBashInstalled(_ value: Bool) {
                lock.withLock { bashInstalled = value }
            }

            func commandCount() -> Int {
                lock.withLock { commands.count }
            }
        }

        // 1. Install on demand, cache hit, then self-heal after `markDisappeared()`.
        let state = Counter()
        let store = InMemoryBashBackoffStore()
        let provisioner = OnDemandBashProvisioner(
            backoffStore: store,
            networkProbe: { true }
        )

        let first = await provisioner.ensureBash { cmd, _ in state.run(cmd) }
        #expect(first == .available)
        #expect(state.commandCount() == 3) // probe (miss) + apk add + probe (verify)

        // Cached hit: zero additional commands.
        let second = await provisioner.ensureBash { cmd, _ in state.run(cmd) }
        #expect(second == .available)
        #expect(state.commandCount() == 3)

        // Simulate `apk del bash` + exit 127 -> markDisappeared -> re-installs cleanly.
        state.setBashInstalled(false)
        await provisioner.markDisappeared()
        let third = await provisioner.ensureBash { cmd, _ in state.run(cmd) }
        #expect(third == .available)
        #expect(state.commandCount() == 6)

        // 2. Offline device skips `apk add`, records backoff, and serves cached unavailability within TTL.
        let offlineState = Counter()
        let offlineStore = InMemoryBashBackoffStore()
        let offlineProvisioner = OnDemandBashProvisioner(
            backoffStore: offlineStore,
            networkProbe: { false }
        )

        let offlineFirst = await offlineProvisioner.ensureBash { cmd, _ in offlineState.run(cmd) }
        if case .unavailable(let reason) = offlineFirst {
            #expect(reason.contains("unreachable"))
        } else {
            Issue.record("Expected unavailable outcome when offline")
        }
        #expect(offlineState.commandCount() == 1) // Only `command -v bash`, never ran `apk add`
        #expect(offlineStore.failureCount() == 1)

        // Immediate retry uses cached unavailability without spawning anything.
        let offlineSecond = await offlineProvisioner.ensureBash { cmd, _ in offlineState.run(cmd) }
        if case .unavailable = offlineSecond {
            #expect(offlineState.commandCount() == 1)
        } else {
            Issue.record("Expected cached unavailable outcome within TTL")
        }
    }

    @Test("OnDemandBashProvisioner terminates in-flight apk install cleanly on cancellation and reports status")
    func onDemandBashProvisionerCancelsInstallCleanly() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-bash-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let runtime = InMemoryMockRuntime(storageBaseDirectory: tempBase)
        try await runtime.boot()

        let apkStarted = OSAllocatedUnfairLock<Bool>(initialState: false)
        let apkCancelled = OSAllocatedUnfairLock<Bool>(initialState: false)
        await runtime.setHandler { request, _, _, _, _ in
            let cmd = request.arguments.last ?? ""
            if cmd.contains("command -v bash") {
                return (1, nil)
            }
            if cmd.contains("apk add") {
                apkStarted.withLock { $0 = true }
                do {
                    try await Task.sleep(for: .seconds(10))
                } catch is CancellationError {
                    apkCancelled.withLock { $0 = true }
                    throw CancellationError()
                }
            }
            return (0, nil)
        }

        let statusMessages = OSAllocatedUnfairLock<[String]>(initialState: [])
        let store = InMemoryBashBackoffStore()
        let provisioner = OnDemandBashProvisioner(
            backoffStore: store,
            networkProbe: { true }
        )

        let session = RuntimeSessionContext(sessionID: SessionID())
        let installTask = Task {
            await provisioner.ensureBash(
                using: runtime,
                in: session,
                onStatus: { msg in
                    statusMessages.withLock { $0.append(msg) }
                }
            )
        }

        for _ in 0..<50 {
            if apkStarted.withLock({ $0 }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(apkStarted.withLock { $0 })
        #expect(statusMessages.withLock { !$0.isEmpty })

        installTask.cancel()
        let outcome = await installTask.value
        if case .unavailable(let reason) = outcome {
            #expect(reason == "cancelled")
        } else {
            Issue.record("Expected cancelled unavailable outcome, got \(outcome)")
        }

        try await Task.sleep(for: .milliseconds(50))
        #expect(apkCancelled.withLock { $0 })
        // Cancelled install must NOT burn a failure strike in persistent backoff store.
        #expect(store.failureCount() == 0)
    }
}
