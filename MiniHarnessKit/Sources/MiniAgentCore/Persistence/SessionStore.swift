import Foundation
import MiniRuntimeSPI
import SQLite3

// MARK: - Errors & Migrations

public enum SessionStoreError: Error, Sendable, Equatable, LocalizedError {
    case openFailed(path: String, code: Int32, message: String)
    case sqliteError(operation: String, code: Int32, message: String)
    case walModeNotEnabled(actualMode: String)
    case unsupportedNewerSchemaVersion(found: Int, supported: Int)
    case invalidMigrationOrder(version: Int, expectedGreaterThan: Int)
    case migrationFailed(version: Int, name: String, reason: String)
    case sessionAlreadyExists(SessionID)
    case sessionNotFound(SessionID)
    case eventNotFound(UUID)
    case invalidParentEvent(UUID)
    case invalidForkTarget(reason: String)
    case invalidSessionOperation(reason: String)
    case serializationFailure(reason: String)
    case storeClosed

    public var errorDescription: String? {
        switch self {
        case .openFailed(let path, let code, let message):
            return "Failed to open SQLite session store at '\(path)' (code \(code)): \(message)"
        case .sqliteError(let op, let code, let message):
            return "SQLite error during \(op) (code \(code)): \(message)"
        case .walModeNotEnabled(let actualMode):
            return "SQLite WAL mode could not be enabled (actual journal_mode: '\(actualMode)')."
        case .unsupportedNewerSchemaVersion(let found, let supported):
            return "Database schema version \(found) is newer than supported version \(supported)."
        case .invalidMigrationOrder(let version, let expected):
            return "Invalid migration version \(version); expected strictly greater than \(expected)."
        case .migrationFailed(let version, let name, let reason):
            return "Schema migration v\(version) ('\(name)') failed: \(reason)"
        case .sessionAlreadyExists(let id):
            return "Session '\(id)' already exists."
        case .sessionNotFound(let id):
            return "Session '\(id)' does not exist."
        case .eventNotFound(let id):
            return "Event '\(id.uuidString.lowercased())' does not exist in this session."
        case .invalidParentEvent(let id):
            return "Parent event '\(id.uuidString.lowercased())' does not exist in this session."
        case .invalidForkTarget(let reason):
            return reason
        case .invalidSessionOperation(let reason):
            return reason
        case .serializationFailure(let reason):
            return "Event serialization/deserialization failed: \(reason)"
        case .storeClosed:
            return "SessionStore has already been closed."
        }
    }
}

public struct SessionStoreMigration: Sendable, Hashable {
    public let version: Int
    public let name: String
    public let statements: [String]

    public init(version: Int, name: String, statements: [String]) {
        self.version = version
        self.name = name
        self.statements = statements
    }
}

// MARK: - SQLite WAL Tree-Backed SessionStore

/// Append-only tree-structured event-sourced session store with sticky branch memory
/// and synchronized materialized projections in SQLite WAL mode.
///
/// Guarantees:
/// - Strict WAL mode verified on open (`PRAGMA journal_mode = WAL`).
/// - Append-only parent-pointer tree (`session_events.parent_id`) + sticky selections (`session_branch_selections`).
/// - Single-transaction atomicity across `session_events`, `session_branch_selections`, and `session_projections`.
/// - Optional defense-in-depth `Redactor` applied before event persistence and preview extraction.
public actor SessionStore {
    public static let builtInMigrations: [SessionStoreMigration] = [
        SessionStoreMigration(
            version: 1,
            name: "initial_schema",
            statements: [
                """
                CREATE TABLE session_projections (
                    session_id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL,
                    status_json TEXT NOT NULL,
                    initial_runtime_id TEXT,
                    active_runtime_id TEXT,
                    working_directory TEXT NOT NULL DEFAULT '/workspaces',
                    latest_sequence INTEGER NOT NULL DEFAULT 0,
                    active_leaf_id TEXT,
                    turn_count INTEGER NOT NULL DEFAULT 0,
                    last_message_preview TEXT NOT NULL DEFAULT '',
                    latest_compaction_epoch INTEGER NOT NULL DEFAULT 0,
                    total_input_tokens INTEGER NOT NULL DEFAULT 0,
                    total_output_tokens INTEGER NOT NULL DEFAULT 0,
                    total_cached_input_tokens INTEGER NOT NULL DEFAULT 0,
                    parent_session_id TEXT REFERENCES session_projections(session_id) ON DELETE CASCADE,
                    subagent_role TEXT,
                    workspace_id TEXT,
                    agent_driver_id TEXT NOT NULL DEFAULT 'builtin',
                    external_session_id TEXT
                );
                """,
                """
                CREATE INDEX idx_session_projections_updated_at
                ON session_projections(updated_at DESC, created_at DESC);
                """,
                """
                CREATE INDEX idx_session_projections_parent
                ON session_projections(parent_session_id, created_at ASC);
                """,
                """
                CREATE INDEX idx_session_projections_workspace
                ON session_projections(workspace_id, updated_at DESC);
                """,
                """
                CREATE INDEX idx_session_projections_runtime
                ON session_projections(active_runtime_id, updated_at DESC);
                """,
                """
                CREATE INDEX idx_session_projections_driver
                ON session_projections(agent_driver_id, updated_at DESC);
                """,
                """
                CREATE TABLE session_events (
                    session_id TEXT NOT NULL,
                    sequence INTEGER NOT NULL,
                    event_id TEXT NOT NULL UNIQUE,
                    parent_id TEXT,
                    turn_id TEXT,
                    event_type TEXT NOT NULL,
                    timestamp REAL NOT NULL,
                    payload_json TEXT NOT NULL,
                    PRIMARY KEY (session_id, sequence),
                    FOREIGN KEY (session_id) REFERENCES session_projections(session_id) ON DELETE CASCADE
                );
                """,
                """
                CREATE INDEX idx_session_events_session_parent
                ON session_events(session_id, parent_id, sequence ASC);
                """,
                """
                CREATE INDEX idx_session_events_session_type
                ON session_events(session_id, event_type, sequence DESC);
                """,
                """
                CREATE INDEX idx_session_events_session_turn
                ON session_events(session_id, turn_id, sequence ASC);
                """,
                """
                CREATE TABLE session_branch_selections (
                    session_id TEXT NOT NULL,
                    parent_key TEXT NOT NULL,
                    selected_child_id TEXT NOT NULL,
                    PRIMARY KEY (session_id, parent_key),
                    FOREIGN KEY (session_id) REFERENCES session_projections(session_id) ON DELETE CASCADE
                );
                """,
            ]
        ),
        SessionStoreMigration(
            version: 2,
            name: "add_session_workspace_binding",
            statements: [
                """
                ALTER TABLE session_projections
                ADD COLUMN workspace_kind TEXT NOT NULL DEFAULT 'shared';
                """,
                """
                ALTER TABLE session_projections
                ADD COLUMN isolated_owner_session_id TEXT;
                """,
                """
                CREATE INDEX idx_session_projections_workspace_kind
                ON session_projections(workspace_kind, updated_at DESC);
                """,
            ]
        ),
        SessionStoreMigration(
            version: 3,
            name: "add_session_title_source",
            statements: [
                """
                ALTER TABLE session_projections
                ADD COLUMN title_source TEXT NOT NULL DEFAULT 'untitled';
                """,
                """
                UPDATE session_projections
                SET title = '', title_source = 'untitled'
                WHERE TRIM(title) = ''
                   OR (turn_count = 0 AND TRIM(title) IN ('New Session', '新会话'));
                """,
                """
                UPDATE session_projections
                SET title_source = 'user'
                WHERE TRIM(title) != ''
                  AND title_source = 'untitled';
                """,
            ]
        ),
    ]

    private final class ConnectionBox: @unchecked Sendable {
        var handle: OpaquePointer?

        init(_ handle: OpaquePointer) {
            self.handle = handle
        }

        deinit {
            if let handle {
                sqlite3_close_v2(handle)
            }
        }
    }

    public let databaseURL: URL
    public let redactor: Redactor?
    public let supportedSchemaVersion: Int

    private let connection: ConnectionBox
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let sessionsBroadcaster: StateBroadcaster<[SessionProjection]>

    public init(
        databaseURL: URL,
        redactor: Redactor? = nil,
        additionalMigrations: [SessionStoreMigration] = []
    ) throws {
        self.databaseURL = databaseURL.standardizedFileURL
        self.redactor = redactor

        let allMigrations = Self.builtInMigrations + additionalMigrations
        var previousVersion = 0
        for migration in allMigrations {
            guard migration.version > previousVersion else {
                throw SessionStoreError.invalidMigrationOrder(
                    version: migration.version,
                    expectedGreaterThan: previousVersion
                )
            }
            previousVersion = migration.version
        }
        self.supportedSchemaVersion = previousVersion

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .deferredToDate
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        self.decoder = decoder

        let parentDir = self.databaseURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw SessionStoreError.openFailed(
                path: self.databaseURL.path,
                code: -1,
                message: "Unable to create parent directory: \(error.localizedDescription)"
            )
        }

        var rawHandle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let openRC = sqlite3_open_v2(self.databaseURL.path, &rawHandle, flags, nil)
        guard openRC == SQLITE_OK, let handle = rawHandle else {
            let message = rawHandle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown SQLite open error"
            if let rawHandle {
                sqlite3_close_v2(rawHandle)
            }
            throw SessionStoreError.openFailed(path: self.databaseURL.path, code: openRC, message: message)
        }

        let initialSessions: [SessionProjection]
        do {
            try Self.configureConnection(handle)
            try Self.runMigrations(handle, migrations: allMigrations, supportedVersion: previousVersion)
            initialSessions = try Self.fetchAllSessions(handle, decoder: decoder)
        } catch {
            sqlite3_close_v2(handle)
            throw error
        }

        self.connection = ConnectionBox(handle)
        self.sessionsBroadcaster = StateBroadcaster(initialState: initialSessions)
    }

    /// Synchronous snapshot of all persisted session projections ordered by `updatedAt DESC, createdAt DESC`.
    /// Hydrated during `init` from SQLite and atomically refreshed after every committed transaction.
    public nonisolated var currentSessions: [SessionProjection] {
        sessionsBroadcaster.currentState
    }

    public nonisolated func subscribeSessions(
        bufferingPolicy: AsyncStream<[SessionProjection]>.Continuation.BufferingPolicy = .bufferingNewest(32)
    ) -> AsyncStream<[SessionProjection]> {
        sessionsBroadcaster.subscribe(bufferingPolicy: bufferingPolicy)
    }

    // MARK: - Lifecycle & Introspection

    public func close() throws {
        guard let handle = connection.handle else { return }
        _ = sqlite3_wal_checkpoint_v2(handle, nil, SQLITE_CHECKPOINT_PASSIVE, nil, nil)
        let rc = sqlite3_close_v2(handle)
        connection.handle = nil
        guard rc == SQLITE_OK else {
            throw SessionStoreError.sqliteError(operation: "close", code: rc, message: "sqlite3_close_v2 failed")
        }
    }

    public func checkpointWAL() throws {
        let handle = try requireHandle()
        var logFrames: Int32 = 0
        var checkpointedFrames: Int32 = 0
        let rc = sqlite3_wal_checkpoint_v2(
            handle,
            nil,
            SQLITE_CHECKPOINT_TRUNCATE,
            &logFrames,
            &checkpointedFrames
        )
        guard rc == SQLITE_OK else {
            throw Self.makeSQLiteError(handle, operation: "wal_checkpoint", code: rc)
        }
    }

    public func currentSchemaVersion() throws -> Int {
        let handle = try requireHandle()
        return try Self.queryInt(handle, sql: "SELECT COALESCE(MAX(version), 0) FROM schema_migrations;")
    }

    public func journalMode() throws -> String {
        let handle = try requireHandle()
        return try Self.querySingleString(handle, sql: "PRAGMA journal_mode;")
    }

    // MARK: - Session Management

    public func createSession(
        id: SessionID = SessionID(),
        title: String,
        titleSource: SessionTitleSource? = nil,
        activeRuntimeID: RuntimeID? = .defaultLocal,
        workingDirectory: String = WorkspaceStorageLayout.workspacesGuestRoot,
        workspaceBinding: SessionWorkspaceBinding = .shared(workspaceID: nil),
        agentDriverID: AgentDriverID = .builtIn,
        externalSessionID: String? = nil,
        parentSessionID: SessionID? = nil,
        subagentRole: String? = nil,
        createdAt: Date = Date()
    ) throws -> SessionProjection {
        let handle = try requireHandle()
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSource = titleSource ?? (trimmed.isEmpty ? .untitled : .user)
        let effectiveTitle = resolvedSource == .untitled ? "" : (redactor?.redact(trimmed) ?? trimmed)
        let normalizedDir = GuestPathResolver.normalizeLexicalAbsolutePath(workingDirectory)
        let effectiveRuntimeID = (activeRuntimeID ?? .defaultLocal).canonicalizedForLocalMigration

        let projection = SessionProjection(
            sessionID: id,
            title: effectiveTitle,
            titleSource: resolvedSource,
            createdAt: createdAt,
            updatedAt: createdAt,
            status: .idle,
            activeRuntimeID: effectiveRuntimeID,
            workingDirectory: normalizedDir,
            workspaceBinding: workspaceBinding,
            agentDriverID: agentDriverID,
            externalSessionID: externalSessionID,
            latestSequence: 0,
            activeLeafID: nil,
            turnCount: 0,
            lastMessagePreview: "",
            latestCompactionEpoch: 0,
            totalInputTokens: 0,
            totalOutputTokens: 0,
            totalCachedInputTokens: 0,
            parentSessionID: parentSessionID,
            subagentRole: subagentRole
        )

        try withImmediateTransaction(handle) {
            if try sessionRowExists(handle, sessionID: id) {
                throw SessionStoreError.sessionAlreadyExists(id)
            }
            if let parentSessionID {
                guard try sessionRowExists(handle, sessionID: parentSessionID) else {
                    throw SessionStoreError.sessionNotFound(parentSessionID)
                }
            }
            try insertProjection(
                handle,
                projection: projection,
                initialRuntimeID: effectiveRuntimeID
            )
        }

        return projection
    }

    public func projection(for sessionID: SessionID) throws -> SessionProjection? {
        let handle = try requireHandle()
        return try fetchProjectionRecord(handle, sessionID: sessionID)?.projection
    }

    public func listSessions(includeSubagents: Bool = false) throws -> [SessionProjection] {
        let handle = try requireHandle()
        let results = try Self.fetchAllSessions(handle, decoder: decoder, includeSubagents: includeSubagents)
        if !includeSubagents {
            sessionsBroadcaster.send(results)
        }
        return results
    }

    /// Returns all first-class child subagent sessions owned by `parentSessionID`, ordered by `createdAt ASC`.
    public func childSessions(for parentSessionID: SessionID) throws -> [SessionProjection] {
        let handle = try requireHandle()
        let sql = """
            SELECT session_id, title, created_at, updated_at, status_json, initial_runtime_id,
                   active_runtime_id, working_directory, latest_sequence, active_leaf_id,
                   turn_count, last_message_preview,
                   latest_compaction_epoch, total_input_tokens, total_output_tokens,
                   total_cached_input_tokens, parent_session_id, subagent_role,
                   workspace_id, agent_driver_id, external_session_id,
                   workspace_kind, isolated_owner_session_id, title_source
            FROM session_projections
            WHERE parent_session_id = ?
            ORDER BY created_at ASC;
            """
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(handle, stmt: stmt, index: 1, value: parentSessionID.uuidString)

        var results: [SessionProjection] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                results.append(try Self.decodeProjectionRecord(stmt, decoder: decoder).projection)
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw Self.makeSQLiteError(handle, operation: "childSessions", code: rc)
            }
        }
        return results
    }

    public func renameSession(
        _ sessionID: SessionID,
        title: String,
        updatedAt: Date = Date()
    ) throws -> SessionProjection {
        let handle = try requireHandle()
        let effectiveTitle = redactor?.redact(title) ?? title

        return try withImmediateTransaction(handle) {
            guard let record = try fetchProjectionRecord(handle, sessionID: sessionID) else {
                throw SessionStoreError.sessionNotFound(sessionID)
            }
            let p = record.projection
            let updated = SessionProjection(
                sessionID: p.sessionID,
                title: effectiveTitle,
                titleSource: .user,
                createdAt: p.createdAt,
                updatedAt: max(p.updatedAt, updatedAt),
                status: p.status,
                activeRuntimeID: p.activeRuntimeID,
                workingDirectory: p.workingDirectory,
                workspaceBinding: p.workspaceBinding,
                agentDriverID: p.agentDriverID,
                externalSessionID: p.externalSessionID,
                latestSequence: p.latestSequence,
                activeLeafID: p.activeLeafID,
                turnCount: p.turnCount,
                lastMessagePreview: p.lastMessagePreview,
                latestCompactionEpoch: p.latestCompactionEpoch,
                totalInputTokens: p.totalInputTokens,
                totalOutputTokens: p.totalOutputTokens,
                totalCachedInputTokens: p.totalCachedInputTokens,
                parentSessionID: p.parentSessionID,
                subagentRole: p.subagentRole
            )
            try updateProjection(handle, projection: updated)
            return updated
        }
    }

    /// Atomically applies an automatically generated or protocol-supplied (e.g. ACP `sessionInfoUpdate`)
    /// title unless the session has been explicitly renamed by the user (`.user`).
    /// Preserves `updatedAt` so background title completion does not reorder sessions.
    @discardableResult
    public func applyAutoTitle(
        _ sessionID: SessionID,
        title: String,
        allowUpdatingAuto: Bool = false
    ) throws -> SessionProjection? {
        let handle = try requireHandle()
        guard let normalized = SessionTitleGenerator.normalizeTitle(title) else {
            return nil
        }
        let effectiveTitle = redactor?.redact(normalized) ?? normalized
        guard !effectiveTitle.isEmpty else { return nil }

        return try withImmediateTransaction(handle) {
            guard let record = try fetchProjectionRecord(handle, sessionID: sessionID) else {
                return nil
            }
            let p = record.projection
            switch p.titleSource {
            case .user:
                return nil
            case .auto where !allowUpdatingAuto:
                return nil
            case .untitled, .auto:
                break
            }
            if p.titleSource == .auto && p.title == effectiveTitle {
                return p
            }
            let updated = SessionProjection(
                sessionID: p.sessionID,
                title: effectiveTitle,
                titleSource: .auto,
                createdAt: p.createdAt,
                updatedAt: p.updatedAt,
                status: p.status,
                activeRuntimeID: p.activeRuntimeID,
                workingDirectory: p.workingDirectory,
                workspaceBinding: p.workspaceBinding,
                agentDriverID: p.agentDriverID,
                externalSessionID: p.externalSessionID,
                latestSequence: p.latestSequence,
                activeLeafID: p.activeLeafID,
                turnCount: p.turnCount,
                lastMessagePreview: p.lastMessagePreview,
                latestCompactionEpoch: p.latestCompactionEpoch,
                totalInputTokens: p.totalInputTokens,
                totalOutputTokens: p.totalOutputTokens,
                totalCachedInputTokens: p.totalCachedInputTokens,
                parentSessionID: p.parentSessionID,
                subagentRole: p.subagentRole
            )
            try updateProjection(handle, projection: updated)
            return updated
        }
    }

    /// Updates a session's bound workspace directory, optionally recording a `.workspaceChanged` event.
    @discardableResult
    public func updateWorkingDirectory(
        _ newDirectory: String,
        for sessionID: SessionID,
        appendEvent: Bool = true,
        updatedAt: Date = Date()
    ) throws -> SessionProjection {
        let handle = try requireHandle()
        let normalizedNew = GuestPathResolver.normalizeLexicalAbsolutePath(newDirectory)

        return try withImmediateTransaction(handle) {
            guard let record = try fetchProjectionRecord(handle, sessionID: sessionID) else {
                throw SessionStoreError.sessionNotFound(sessionID)
            }
            let p = record.projection
            if p.workingDirectory == normalizedNew {
                return p
            }

            if appendEvent {
                let payload = SessionEventPayload.workspaceChanged(
                    WorkspaceChangedEvent(previousDirectory: p.workingDirectory, newDirectory: normalizedNew)
                )
                let effectivePayload = redactor?.redact(payload) ?? payload
                let payloadJSON = try encodeJSONString(effectivePayload)
                let eventID = UUID()
                let envelope = SessionEventEnvelope(
                    sequence: p.latestSequence + 1,
                    id: eventID,
                    parentID: p.activeLeafID,
                    sessionID: sessionID,
                    turnID: nil,
                    timestamp: updatedAt,
                    payload: effectivePayload
                )
                try insertEventRow(handle, envelope: envelope, payloadJSON: payloadJSON)
                try upsertBranchSelection(handle, sessionID: sessionID, parentID: p.activeLeafID, childID: eventID)
                let updated = p.applying(envelope)
                try updateProjection(handle, projection: updated)
                return updated
            } else {
                let updated = SessionProjection(
                    sessionID: p.sessionID,
                    title: p.title,
                    titleSource: p.titleSource,
                    createdAt: p.createdAt,
                    updatedAt: max(p.updatedAt, updatedAt),
                    status: p.status,
                    activeRuntimeID: p.activeRuntimeID,
                    workingDirectory: normalizedNew,
                    workspaceBinding: p.workspaceBinding,
                    agentDriverID: p.agentDriverID,
                    externalSessionID: p.externalSessionID,
                    latestSequence: p.latestSequence,
                    activeLeafID: p.activeLeafID,
                    turnCount: p.turnCount,
                    lastMessagePreview: p.lastMessagePreview,
                    latestCompactionEpoch: p.latestCompactionEpoch,
                    totalInputTokens: p.totalInputTokens,
                    totalOutputTokens: p.totalOutputTokens,
                    totalCachedInputTokens: p.totalCachedInputTokens,
                    parentSessionID: p.parentSessionID,
                    subagentRole: p.subagentRole
                )
                try updateProjection(handle, projection: updated)
                return updated
            }
        }
    }

    /// Persists an updated external ACP session ID for `sessionID`.
    @discardableResult
    public func updateExternalSessionID(
        _ externalSessionID: String?,
        for sessionID: SessionID
    ) throws -> SessionProjection {
        let handle = try requireHandle()
        return try withImmediateTransaction(handle) {
            guard let record = try fetchProjectionRecord(handle, sessionID: sessionID) else {
                throw SessionStoreError.sessionNotFound(sessionID)
            }
            let p = record.projection
            let updated = SessionProjection(
                sessionID: p.sessionID,
                title: p.title,
                titleSource: p.titleSource,
                createdAt: p.createdAt,
                updatedAt: p.updatedAt,
                status: p.status,
                activeRuntimeID: p.activeRuntimeID,
                workingDirectory: p.workingDirectory,
                workspaceBinding: p.workspaceBinding,
                agentDriverID: p.agentDriverID,
                externalSessionID: externalSessionID,
                latestSequence: p.latestSequence,
                activeLeafID: p.activeLeafID,
                turnCount: p.turnCount,
                lastMessagePreview: p.lastMessagePreview,
                latestCompactionEpoch: p.latestCompactionEpoch,
                totalInputTokens: p.totalInputTokens,
                totalOutputTokens: p.totalOutputTokens,
                totalCachedInputTokens: p.totalCachedInputTokens,
                parentSessionID: p.parentSessionID,
                subagentRole: p.subagentRole
            )
            try updateProjection(handle, projection: updated)
            return updated
        }
    }

    /// Updates the persisted `agent_driver_id` for `sessionID` (e.g., recovering a session whose external
    /// ACP profile was removed) and clears any stale `external_session_id` when switching drivers.
    @discardableResult
    public func updateAgentDriverID(
        _ newDriverID: AgentDriverID,
        for sessionID: SessionID,
        clearExternalSessionID: Bool = true
    ) throws -> SessionProjection {
        let handle = try requireHandle()
        return try withImmediateTransaction(handle) {
            guard let record = try fetchProjectionRecord(handle, sessionID: sessionID) else {
                throw SessionStoreError.sessionNotFound(sessionID)
            }
            let p = record.projection
            let updated = SessionProjection(
                sessionID: p.sessionID,
                title: p.title,
                titleSource: p.titleSource,
                createdAt: p.createdAt,
                updatedAt: Date(),
                status: p.status,
                activeRuntimeID: p.activeRuntimeID,
                workingDirectory: p.workingDirectory,
                workspaceBinding: p.workspaceBinding,
                agentDriverID: newDriverID,
                externalSessionID: clearExternalSessionID ? nil : p.externalSessionID,
                latestSequence: p.latestSequence,
                activeLeafID: p.activeLeafID,
                turnCount: p.turnCount,
                lastMessagePreview: p.lastMessagePreview,
                latestCompactionEpoch: p.latestCompactionEpoch,
                totalInputTokens: p.totalInputTokens,
                totalOutputTokens: p.totalOutputTokens,
                totalCachedInputTokens: p.totalCachedInputTokens,
                parentSessionID: p.parentSessionID,
                subagentRole: p.subagentRole
            )
            try updateProjection(handle, projection: updated)
            return updated
        }
    }

    /// Reconciles sessions left stranded in `.running` after a crash or force-quit.
    @discardableResult
    public func reconcileInterruptedSessionsOnBoot(
        reason: String = "Session interrupted by app restart."
    ) throws -> Int {
        let sessions = try listSessions(includeSubagents: true)
        var reconciledCount = 0
        for session in sessions {
            switch session.status {
            case .running:
                _ = try append(
                    .turnCancelled(TurnCancelledEvent(reason: reason)),
                    to: session.sessionID
                )
                reconciledCount += 1
            case .idle, .paused, .failed, .cancelled:
                continue
            }
        }
        return reconciledCount
    }

    /// Rewrites `working_directory` (and optionally `workspace_id`) for `.shared` sessions whose path matches
    /// or lies inside `oldPrefix`, scoped to `runtimeID` when specified so local workspace mutations
    /// never affect SSH sessions or `.isolated` per-session folders.
    public enum WorkspaceIDRemap: Sendable, Equatable {
        case preserve
        case set(String?)
    }

    public enum RuntimeRemapScope: Sendable, Equatable {
        case all
        case localOnly
        case exact(RuntimeID)
    }

    @discardableResult
    public func remapWorkingDirectory(
        from oldPrefix: String,
        to newPrefix: String,
        runtimeID: RuntimeID? = nil,
        workspaceIDRemap: WorkspaceIDRemap = .preserve,
        collapseSubpaths: Bool = false,
        rewriteEvents: Bool = false
    ) throws -> Int {
        let scope: RuntimeRemapScope = runtimeID.map { .exact($0) } ?? .all
        return try remapWorkingDirectory(
            from: oldPrefix,
            to: newPrefix,
            runtimeScope: scope,
            workspaceIDRemap: workspaceIDRemap,
            collapseSubpaths: collapseSubpaths,
            rewriteEvents: rewriteEvents
        )
    }

    @discardableResult
    public func remapWorkingDirectory(
        from oldPrefix: String,
        to newPrefix: String,
        runtimeScope: RuntimeRemapScope,
        workspaceIDRemap: WorkspaceIDRemap = .preserve,
        collapseSubpaths: Bool = false,
        rewriteEvents: Bool = false
    ) throws -> Int {
        let handle = try requireHandle()
        let normalizedOld = GuestPathResolver.normalizeLexicalAbsolutePath(oldPrefix)
        let normalizedNew = GuestPathResolver.normalizeLexicalAbsolutePath(newPrefix)

        return try withImmediateTransaction(handle) {
            let sql = """
                SELECT session_id, title, created_at, updated_at, status_json, initial_runtime_id,
                       active_runtime_id, working_directory, latest_sequence, active_leaf_id,
                       turn_count, last_message_preview,
                       latest_compaction_epoch, total_input_tokens, total_output_tokens,
                       total_cached_input_tokens, parent_session_id, subagent_role,
                       workspace_id, agent_driver_id, external_session_id,
                       workspace_kind, isolated_owner_session_id, title_source
                FROM session_projections;
                """
            let stmt = try Self.prepare(handle, sql: sql)
            defer { sqlite3_finalize(stmt) }
            var records: [ProjectionRecord] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_ROW {
                    records.append(try Self.decodeProjectionRecord(stmt, decoder: decoder))
                } else if rc == SQLITE_DONE {
                    break
                } else {
                    throw Self.makeSQLiteError(handle, operation: "remapWorkingDirectory.scan", code: rc)
                }
            }

            var updatedCount = 0
            for record in records {
                let p = record.projection
                guard !p.isIsolatedSession else {
                    continue
                }
                let effectiveID = (p.activeRuntimeID ?? .defaultLocal).canonicalizedForLocalMigration
                switch runtimeScope {
                case .all:
                    break
                case .localOnly:
                    if effectiveID.isRemoteSSH {
                        continue
                    }
                case .exact(let targetID):
                    if effectiveID != targetID {
                        continue
                    }
                }
                guard let rewrittenCurrent = Self.rewritePathPrefix(
                    p.workingDirectory,
                    from: normalizedOld,
                    to: normalizedNew,
                    collapseSubpaths: collapseSubpaths
                ) else {
                    continue
                }

                let resolvedWorkspaceID: String?
                switch workspaceIDRemap {
                case .preserve:
                    resolvedWorkspaceID = p.sharedWorkspaceID
                case .set(let updatedID):
                    resolvedWorkspaceID = updatedID
                }
                let nextBinding: SessionWorkspaceBinding = .shared(
                    workspaceID: resolvedWorkspaceID
                )
                let updated = SessionProjection(
                    sessionID: p.sessionID,
                    title: p.title,
                    titleSource: p.titleSource,
                    createdAt: p.createdAt,
                    updatedAt: p.updatedAt,
                    status: p.status,
                    activeRuntimeID: p.activeRuntimeID,
                    workingDirectory: rewrittenCurrent,
                    workspaceBinding: nextBinding,
                    agentDriverID: p.agentDriverID,
                    externalSessionID: p.externalSessionID,
                    latestSequence: p.latestSequence,
                    activeLeafID: p.activeLeafID,
                    turnCount: p.turnCount,
                    lastMessagePreview: p.lastMessagePreview,
                    latestCompactionEpoch: p.latestCompactionEpoch,
                    totalInputTokens: p.totalInputTokens,
                    totalOutputTokens: p.totalOutputTokens,
                    totalCachedInputTokens: p.totalCachedInputTokens,
                    parentSessionID: p.parentSessionID,
                    subagentRole: p.subagentRole
                )
                try updateProjection(handle, projection: updated)
                if rewriteEvents {
                    try rewriteSessionEventPaths(
                        handle,
                        sessionID: p.sessionID,
                        from: normalizedOld,
                        to: normalizedNew,
                        collapseSubpaths: collapseSubpaths
                    )
                }
                updatedCount += 1
            }
            return updatedCount
        }
    }

    /// Atomically promotes a top-level isolated session (and all of its subagent child sessions)
    /// into a shared persistent workspace, rewriting both `workspaceBinding`, `workingDirectory`,
    /// and persisted event path references in a single `IMMEDIATE` transaction.
    @discardableResult
    public func promoteIsolatedSession(
        _ sessionID: SessionID,
        toWorkspaceID newWorkspaceID: String,
        toRootDirectory newRootDirectory: String,
        updatedAt: Date = Date()
    ) throws -> SessionProjection {
        let handle = try requireHandle()
        let oldIsolatedRoot = WorkspaceStorageLayout.isolatedChatGuestPath(for: sessionID)
        let normalizedNewRoot = GuestPathResolver.normalizeLexicalAbsolutePath(newRootDirectory)

        return try withImmediateTransaction(handle) {
            guard let record = try fetchProjectionRecord(handle, sessionID: sessionID) else {
                throw SessionStoreError.sessionNotFound(sessionID)
            }
            let p = record.projection
            guard !p.isSubagent, p.ownsIsolatedDirectory else {
                throw SessionStoreError.invalidSessionOperation(
                    reason: "Session '\(sessionID)' is not a top-level isolated session and cannot be promoted."
                )
            }

            let promotedBinding = SessionWorkspaceBinding.shared(workspaceID: newWorkspaceID)
            let nextWorkingDir = Self.rewritePathPrefix(
                p.workingDirectory,
                from: oldIsolatedRoot,
                to: normalizedNewRoot,
                collapseSubpaths: false
            ) ?? normalizedNewRoot

            let updatedParent = SessionProjection(
                sessionID: p.sessionID,
                title: p.title,
                titleSource: p.titleSource,
                createdAt: p.createdAt,
                updatedAt: max(p.updatedAt, updatedAt),
                status: p.status,
                activeRuntimeID: p.activeRuntimeID,
                workingDirectory: nextWorkingDir,
                workspaceBinding: promotedBinding,
                agentDriverID: p.agentDriverID,
                externalSessionID: p.externalSessionID,
                latestSequence: p.latestSequence,
                activeLeafID: p.activeLeafID,
                turnCount: p.turnCount,
                lastMessagePreview: p.lastMessagePreview,
                latestCompactionEpoch: p.latestCompactionEpoch,
                totalInputTokens: p.totalInputTokens,
                totalOutputTokens: p.totalOutputTokens,
                totalCachedInputTokens: p.totalCachedInputTokens,
                parentSessionID: p.parentSessionID,
                subagentRole: p.subagentRole
            )
            try updateProjection(handle, projection: updatedParent)
            try rewriteSessionEventPaths(
                handle,
                sessionID: p.sessionID,
                from: oldIsolatedRoot,
                to: normalizedNewRoot,
                collapseSubpaths: false
            )

            // Promote all child subagent rows belonging to this session in the same transaction.
            let childSQL = """
                SELECT session_id, title, created_at, updated_at, status_json, initial_runtime_id,
                       active_runtime_id, working_directory, latest_sequence, active_leaf_id,
                       turn_count, last_message_preview,
                       latest_compaction_epoch, total_input_tokens, total_output_tokens,
                       total_cached_input_tokens, parent_session_id, subagent_role,
                       workspace_id, agent_driver_id, external_session_id,
                       workspace_kind, isolated_owner_session_id, title_source
                FROM session_projections
                WHERE parent_session_id = ?;
                """
            let childStmt = try Self.prepare(handle, sql: childSQL)
            defer { sqlite3_finalize(childStmt) }
            try Self.bindText(handle, stmt: childStmt, index: 1, value: sessionID.uuidString)

            var children: [SessionProjection] = []
            while true {
                let rc = sqlite3_step(childStmt)
                if rc == SQLITE_ROW {
                    children.append(try Self.decodeProjectionRecord(childStmt, decoder: decoder).projection)
                } else if rc == SQLITE_DONE {
                    break
                } else {
                    throw Self.makeSQLiteError(handle, operation: "promoteIsolatedSession.children", code: rc)
                }
            }

            for child in children {
                let nextChildDir = Self.rewritePathPrefix(
                    child.workingDirectory,
                    from: oldIsolatedRoot,
                    to: normalizedNewRoot,
                    collapseSubpaths: false
                ) ?? normalizedNewRoot
                let updatedChild = SessionProjection(
                    sessionID: child.sessionID,
                    title: child.title,
                    titleSource: child.titleSource,
                    createdAt: child.createdAt,
                    updatedAt: child.updatedAt,
                    status: child.status,
                    activeRuntimeID: child.activeRuntimeID,
                    workingDirectory: nextChildDir,
                    workspaceBinding: promotedBinding,
                    agentDriverID: child.agentDriverID,
                    externalSessionID: child.externalSessionID,
                    latestSequence: child.latestSequence,
                    activeLeafID: child.activeLeafID,
                    turnCount: child.turnCount,
                    lastMessagePreview: child.lastMessagePreview,
                    latestCompactionEpoch: child.latestCompactionEpoch,
                    totalInputTokens: child.totalInputTokens,
                    totalOutputTokens: child.totalOutputTokens,
                    totalCachedInputTokens: child.totalCachedInputTokens,
                    parentSessionID: child.parentSessionID,
                    subagentRole: child.subagentRole
                )
                try updateProjection(handle, projection: updatedChild)
                try rewriteSessionEventPaths(
                    handle,
                    sessionID: child.sessionID,
                    from: oldIsolatedRoot,
                    to: normalizedNewRoot,
                    collapseSubpaths: false
                )
            }

            return updatedParent
        }
    }

    public func deleteSession(_ sessionID: SessionID) throws {
        let handle = try requireHandle()
        try withImmediateTransaction(handle) {
            guard try sessionRowExists(handle, sessionID: sessionID) else {
                throw SessionStoreError.sessionNotFound(sessionID)
            }
            let stmt = try Self.prepare(handle, sql: "DELETE FROM session_projections WHERE session_id = ?;")
            defer { sqlite3_finalize(stmt) }
            try Self.bindText(handle, stmt: stmt, index: 1, value: sessionID.uuidString)
            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_DONE else {
                throw Self.makeSQLiteError(handle, operation: "deleteSession", code: rc)
            }
        }
    }

    // MARK: - Tree Append, Navigation & Fork

    @discardableResult
    public func append(
        _ payload: SessionEventPayload,
        to sessionID: SessionID,
        parentID: TreeParentTarget = .activeLeaf,
        turnID: UUID? = nil,
        eventID: UUID = UUID(),
        timestamp: Date = Date()
    ) throws -> (envelope: SessionEventEnvelope, projection: SessionProjection) {
        let handle = try requireHandle()
        let effectivePayload = redactor?.redact(payload) ?? payload
        let payloadJSON = try encodeJSONString(effectivePayload)

        return try withImmediateTransaction(handle) {
            guard let record = try fetchProjectionRecord(handle, sessionID: sessionID) else {
                throw SessionStoreError.sessionNotFound(sessionID)
            }
            let existing = record.projection

            let resolvedParentID: UUID?
            switch parentID {
            case .activeLeaf:
                resolvedParentID = existing.activeLeafID
            case .explicit(let explicitParent):
                if let explicitParent {
                    guard try eventExistsInSession(handle, sessionID: sessionID, eventID: explicitParent) else {
                        throw SessionStoreError.invalidParentEvent(explicitParent)
                    }
                }
                resolvedParentID = explicitParent
            }

            let nextSeq = existing.latestSequence + 1
            let envelope = SessionEventEnvelope(
                sequence: nextSeq,
                id: eventID,
                parentID: resolvedParentID,
                sessionID: sessionID,
                turnID: turnID,
                timestamp: timestamp,
                payload: effectivePayload
            )
            try insertEventRow(handle, envelope: envelope, payloadJSON: payloadJSON)
            try upsertBranchSelection(handle, sessionID: sessionID, parentID: resolvedParentID, childID: eventID)

            let updatedProjection: SessionProjection
            if resolvedParentID == existing.activeLeafID {
                updatedProjection = existing.applying(envelope)
            } else {
                // Branched under an explicit non-leaf parent: sync ancestor sticky selections & rebuild active-path metrics.
                let allEvents = try fetchAllEvents(handle, sessionID: sessionID)
                let selections = try fetchBranchSelections(handle, sessionID: sessionID)
                let tree = ConversationTree(nodes: allEvents, activeLeafID: eventID, preferredChildByParentID: selections)
                if let plan = tree.switchPlan(to: eventID) {
                    for update in plan.selectionUpdates {
                        try upsertBranchSelection(
                            handle,
                            sessionID: sessionID,
                            parentID: update.parentID,
                            childID: update.childID
                        )
                    }
                }
                var baseForRebuild = existing
                if case .runtimeSwitched(let switched) = effectivePayload {
                    baseForRebuild = SessionProjection(
                        sessionID: existing.sessionID,
                        title: existing.title,
                        titleSource: existing.titleSource,
                        createdAt: existing.createdAt,
                        updatedAt: existing.updatedAt,
                        status: existing.status,
                        activeRuntimeID: switched.descriptor.id,
                        workingDirectory: existing.workingDirectory,
                        workspaceBinding: existing.workspaceBinding,
                        agentDriverID: existing.agentDriverID,
                        externalSessionID: existing.externalSessionID,
                        latestSequence: existing.latestSequence,
                        activeLeafID: existing.activeLeafID,
                        turnCount: existing.turnCount,
                        lastMessagePreview: existing.lastMessagePreview,
                        latestCompactionEpoch: existing.latestCompactionEpoch,
                        totalInputTokens: existing.totalInputTokens,
                        totalOutputTokens: existing.totalOutputTokens,
                        totalCachedInputTokens: existing.totalCachedInputTokens,
                        parentSessionID: existing.parentSessionID,
                        subagentRole: existing.subagentRole
                    )
                } else if case .workspaceChanged(let changed) = effectivePayload {
                    baseForRebuild = SessionProjection(
                        sessionID: existing.sessionID,
                        title: existing.title,
                        titleSource: existing.titleSource,
                        createdAt: existing.createdAt,
                        updatedAt: existing.updatedAt,
                        status: existing.status,
                        activeRuntimeID: existing.activeRuntimeID,
                        workingDirectory: changed.newDirectory,
                        workspaceBinding: existing.workspaceBinding,
                        agentDriverID: existing.agentDriverID,
                        externalSessionID: existing.externalSessionID,
                        latestSequence: existing.latestSequence,
                        activeLeafID: existing.activeLeafID,
                        turnCount: existing.turnCount,
                        lastMessagePreview: existing.lastMessagePreview,
                        latestCompactionEpoch: existing.latestCompactionEpoch,
                        totalInputTokens: existing.totalInputTokens,
                        totalOutputTokens: existing.totalOutputTokens,
                        totalCachedInputTokens: existing.totalCachedInputTokens,
                        parentSessionID: existing.parentSessionID,
                        subagentRole: existing.subagentRole
                    )
                }
                updatedProjection = SessionProjection.rebuilding(
                    from: baseForRebuild,
                    activePath: tree.activePath,
                    latestSequence: nextSeq,
                    activeLeafID: eventID,
                    updatedAt: timestamp,
                    settleInFlightStatus: false
                )
            }

            try updateProjection(handle, projection: updatedProjection)
            return (envelope, updatedProjection)
        }
    }

    /// Atomically appends an ordered batch of events in a single SQLite `IMMEDIATE` transaction,
    /// chaining each subsequent event onto the previous event's ID so callers (such as `.runtimeSwitched`
    /// paired with `.userTurn` or `.assistantTurn`) never leave partial/orphan events on crash or error.
    @discardableResult
    public func appendBatch(
        _ payloads: [SessionEventPayload],
        to sessionID: SessionID,
        parentID: TreeParentTarget = .activeLeaf,
        turnID: UUID? = nil,
        timestamp: Date = Date()
    ) throws -> (envelopes: [SessionEventEnvelope], projection: SessionProjection) {
        guard !payloads.isEmpty else {
            guard let proj = try projection(for: sessionID) else {
                throw SessionStoreError.sessionNotFound(sessionID)
            }
            return ([], proj)
        }
        let handle = try requireHandle()
        let encodedItems: [(payload: SessionEventPayload, json: String, id: UUID)] = try payloads.map { payload in
            let effective = redactor?.redact(payload) ?? payload
            let json = try encodeJSONString(effective)
            return (effective, json, UUID())
        }

        return try withImmediateTransaction(handle) {
            guard let record = try fetchProjectionRecord(handle, sessionID: sessionID) else {
                throw SessionStoreError.sessionNotFound(sessionID)
            }
            var currentProjection = record.projection

            let firstParentID: UUID?
            switch parentID {
            case .activeLeaf:
                firstParentID = currentProjection.activeLeafID
            case .explicit(let explicitParent):
                if let explicitParent {
                    guard try eventExistsInSession(handle, sessionID: sessionID, eventID: explicitParent) else {
                        throw SessionStoreError.invalidParentEvent(explicitParent)
                    }
                }
                firstParentID = explicitParent
            }

            var envelopes: [SessionEventEnvelope] = []
            envelopes.reserveCapacity(encodedItems.count)
            var nextParentID = firstParentID

            for item in encodedItems {
                let nextSeq = currentProjection.latestSequence + 1
                let envelope = SessionEventEnvelope(
                    sequence: nextSeq,
                    id: item.id,
                    parentID: nextParentID,
                    sessionID: sessionID,
                    turnID: turnID,
                    timestamp: timestamp,
                    payload: item.payload
                )
                try insertEventRow(handle, envelope: envelope, payloadJSON: item.json)
                try upsertBranchSelection(handle, sessionID: sessionID, parentID: nextParentID, childID: item.id)

                if nextParentID == currentProjection.activeLeafID {
                    currentProjection = currentProjection.applying(envelope)
                } else {
                    let allEvents = try fetchAllEvents(handle, sessionID: sessionID)
                    let selections = try fetchBranchSelections(handle, sessionID: sessionID)
                    let tree = ConversationTree(nodes: allEvents, activeLeafID: item.id, preferredChildByParentID: selections)
                    if let plan = tree.switchPlan(to: item.id) {
                        for update in plan.selectionUpdates {
                            try upsertBranchSelection(
                                handle,
                                sessionID: sessionID,
                                parentID: update.parentID,
                                childID: update.childID
                            )
                        }
                    }
                    var baseForRebuild = currentProjection
                    if case .runtimeSwitched(let switched) = item.payload {
                        baseForRebuild = SessionProjection(
                            sessionID: currentProjection.sessionID,
                            title: currentProjection.title,
                            titleSource: currentProjection.titleSource,
                            createdAt: currentProjection.createdAt,
                            updatedAt: currentProjection.updatedAt,
                            status: currentProjection.status,
                            activeRuntimeID: switched.descriptor.id,
                            workingDirectory: currentProjection.workingDirectory,
                            workspaceBinding: currentProjection.workspaceBinding,
                            agentDriverID: currentProjection.agentDriverID,
                            externalSessionID: currentProjection.externalSessionID,
                            latestSequence: currentProjection.latestSequence,
                            activeLeafID: currentProjection.activeLeafID,
                            turnCount: currentProjection.turnCount,
                            lastMessagePreview: currentProjection.lastMessagePreview,
                            latestCompactionEpoch: currentProjection.latestCompactionEpoch,
                            totalInputTokens: currentProjection.totalInputTokens,
                            totalOutputTokens: currentProjection.totalOutputTokens,
                            totalCachedInputTokens: currentProjection.totalCachedInputTokens,
                            parentSessionID: currentProjection.parentSessionID,
                            subagentRole: currentProjection.subagentRole
                        )
                    } else if case .workspaceChanged(let changed) = item.payload {
                        baseForRebuild = SessionProjection(
                            sessionID: currentProjection.sessionID,
                            title: currentProjection.title,
                            titleSource: currentProjection.titleSource,
                            createdAt: currentProjection.createdAt,
                            updatedAt: currentProjection.updatedAt,
                            status: currentProjection.status,
                            activeRuntimeID: currentProjection.activeRuntimeID,
                            workingDirectory: changed.newDirectory,
                            workspaceBinding: currentProjection.workspaceBinding,
                            agentDriverID: currentProjection.agentDriverID,
                            externalSessionID: currentProjection.externalSessionID,
                            latestSequence: currentProjection.latestSequence,
                            activeLeafID: currentProjection.activeLeafID,
                            turnCount: currentProjection.turnCount,
                            lastMessagePreview: currentProjection.lastMessagePreview,
                            latestCompactionEpoch: currentProjection.latestCompactionEpoch,
                            totalInputTokens: currentProjection.totalInputTokens,
                            totalOutputTokens: currentProjection.totalOutputTokens,
                            totalCachedInputTokens: currentProjection.totalCachedInputTokens,
                            parentSessionID: currentProjection.parentSessionID,
                            subagentRole: currentProjection.subagentRole
                        )
                    }
                    currentProjection = SessionProjection.rebuilding(
                        from: baseForRebuild,
                        activePath: tree.activePath,
                        latestSequence: nextSeq,
                        activeLeafID: item.id,
                        updatedAt: timestamp,
                        settleInFlightStatus: false
                    )
                }

                envelopes.append(envelope)
                nextParentID = item.id
            }

            try updateProjection(handle, projection: currentProjection)
            return (envelopes, currentProjection)
        }
    }

    /// Loads the complete indexed conversation tree (all nodes + sticky branch selections) for `sessionID`.
    public func loadTree(for sessionID: SessionID) throws -> ConversationTree<SessionEventEnvelope> {
        let handle = try requireHandle()
        guard let record = try fetchProjectionRecord(handle, sessionID: sessionID) else {
            throw SessionStoreError.sessionNotFound(sessionID)
        }
        let allEvents = try fetchAllEvents(handle, sessionID: sessionID)
        let selections = try fetchBranchSelections(handle, sessionID: sessionID)
        return ConversationTree(
            nodes: allEvents,
            activeLeafID: record.projection.activeLeafID,
            preferredChildByParentID: selections
        )
    }

    /// Returns ONLY events along the active root-to-leaf path (or root-to-`throughEventID` when specified).
    /// This is the canonical history query for `ContextEngine`, `PlanStore`, and UI projections.
    public func activePathEvents(
        for sessionID: SessionID,
        throughEventID: UUID? = nil,
        types: Set<SessionEventType>? = nil
    ) throws -> [SessionEventEnvelope] {
        let tree = try loadTree(for: sessionID)
        let path: [SessionEventEnvelope]
        if let throughEventID {
            guard tree.node(id: throughEventID) != nil else {
                throw SessionStoreError.eventNotFound(throughEventID)
            }
            path = tree.pathToNode(throughEventID)
        } else {
            path = tree.activePath
        }
        guard let types else { return path }
        return path.filter { types.contains($0.payload.eventType) }
    }

    /// Returns the most recent event matching `types` strictly on the active root-to-leaf path.
    public func latestActiveEvent(
        for sessionID: SessionID,
        matching types: Set<SessionEventType>
    ) throws -> SessionEventEnvelope? {
        guard !types.isEmpty else { return nil }
        let path = try activePathEvents(for: sessionID)
        return path.last { types.contains($0.payload.eventType) }
    }

    /// Switches the active branch to `eventID`, descending via sticky branch selections to the target leaf,
    /// persisting the updated selections and rebuilding the materialized projection atomically.
    @discardableResult
    public func switchBranch(
        to eventID: UUID,
        in sessionID: SessionID
    ) throws -> (projection: SessionProjection, tree: ConversationTree<SessionEventEnvelope>) {
        let handle = try requireHandle()
        return try withImmediateTransaction(handle) {
            guard let record = try fetchProjectionRecord(handle, sessionID: sessionID) else {
                throw SessionStoreError.sessionNotFound(sessionID)
            }
            let allEvents = try fetchAllEvents(handle, sessionID: sessionID)
            var selections = try fetchBranchSelections(handle, sessionID: sessionID)
            let currentTree = ConversationTree(
                nodes: allEvents,
                activeLeafID: record.projection.activeLeafID,
                preferredChildByParentID: selections
            )
            guard let plan = currentTree.switchPlan(to: eventID) else {
                throw SessionStoreError.eventNotFound(eventID)
            }

            for update in plan.selectionUpdates {
                try upsertBranchSelection(
                    handle,
                    sessionID: sessionID,
                    parentID: update.parentID,
                    childID: update.childID
                )
                selections[update.parentID] = update.childID
            }

            let updatedTree = ConversationTree(
                nodes: allEvents,
                activeLeafID: plan.resolvedLeafID,
                preferredChildByParentID: selections
            )
            let updatedProjection = SessionProjection.rebuilding(
                from: record.projection,
                activePath: updatedTree.activePath,
                latestSequence: record.projection.latestSequence,
                activeLeafID: plan.resolvedLeafID,
                settleInFlightStatus: true
            )
            try updateProjection(handle, projection: updatedProjection)
            return (updatedProjection, updatedTree)
        }
    }

    /// Atomic result returned by `SessionStore.prepareRecoveryFrontier`.
    public struct SessionRecoveryFrontier: Sendable, Equatable {
        public let frontierEventID: UUID?
        public let prunedEventIDs: [UUID]
        public let projection: SessionProjection

        public init(
            frontierEventID: UUID?,
            prunedEventIDs: [UUID],
            projection: SessionProjection
        ) {
            self.frontierEventID = frontierEventID
            self.prunedEventIDs = prunedEventIDs
            self.projection = projection
        }
    }

    /// Atomically prunes a terminal `.turnFailed` / `.turnCancelled` leaf (and optionally its
    /// single-child incomplete text-only `.assistantTurn` parent) and repositions `active_leaf_id`
    /// onto the exact preceding healthy frontier while preserving monotonic `latest_sequence` and
    /// cleaning up `session_branch_selections`.
    @discardableResult
    public func prepareRecoveryFrontier(
        for sessionID: SessionID,
        fromStatusEventID: UUID,
        mode: TurnRecoveryPruneMode
    ) throws -> SessionRecoveryFrontier {
        let handle = try requireHandle()
        return try withImmediateTransaction(handle) {
            guard let record = try fetchProjectionRecord(handle, sessionID: sessionID) else {
                throw SessionStoreError.sessionNotFound(sessionID)
            }
            let allEvents = try fetchAllEvents(handle, sessionID: sessionID)
            var selections = try fetchBranchSelections(handle, sessionID: sessionID)
            let tree = ConversationTree(
                nodes: allEvents,
                activeLeafID: record.projection.activeLeafID,
                preferredChildByParentID: selections
            )
            guard let statusNode = tree.node(id: fromStatusEventID) else {
                throw SessionStoreError.eventNotFound(fromStatusEventID)
            }
            switch statusNode.payload {
            case .turnFailed, .turnCancelled:
                break
            default:
                throw SessionStoreError.invalidSessionOperation(
                    reason: "Only terminal turnFailed/turnCancelled status events can be recovered in place."
                )
            }
            guard tree.siblings(ofParent: statusNode.id).isEmpty else {
                throw SessionStoreError.invalidSessionOperation(
                    reason: "Only a leaf status event with zero child events can be pruned for recovery."
                )
            }

            var toPrune: [SessionEventEnvelope] = [statusNode]
            var frontierID: UUID? = statusNode.parentID.flatMap { tree.nodesByID[$0] != nil ? $0 : nil }

            if mode == .terminalStatusAndIncompleteAssistant,
               let candidateParentID = frontierID,
               let parentNode = tree.node(id: candidateParentID),
               tree.siblings(ofParent: candidateParentID) == [statusNode.id],
               case .assistantTurn(let assistant) = parentNode.payload,
               assistant.toolCalls.isEmpty,
               (assistant.finishReason == .error || assistant.finishReason == .cancelled) {
                toPrune.append(parentNode)
                frontierID = parentNode.parentID.flatMap { tree.nodesByID[$0] != nil ? $0 : nil }
            }

            let prunedIDs = toPrune.map(\.id)
            let prunedIDSet = Set(prunedIDs)

            for node in toPrune {
                try deleteEventRow(handle, sessionID: sessionID, eventID: node.id)
                try deleteBranchSelection(handle, sessionID: sessionID, parentID: node.id)
                selections.removeValue(forKey: node.id)
            }

            for node in toPrune {
                let normalizedParent = node.parentID.flatMap { tree.nodesByID[$0] != nil ? $0 : nil }
                if let p = normalizedParent, prunedIDSet.contains(p) {
                    continue
                }
                if selections[normalizedParent] == node.id {
                    let remainingSiblings = tree.siblings(ofParent: normalizedParent).filter { !prunedIDSet.contains($0) }
                    if let replacement = remainingSiblings.last {
                        try upsertBranchSelection(handle, sessionID: sessionID, parentID: normalizedParent, childID: replacement)
                        selections[normalizedParent] = replacement
                    } else {
                        try deleteBranchSelection(handle, sessionID: sessionID, parentID: normalizedParent)
                        selections.removeValue(forKey: normalizedParent)
                    }
                }
            }

            let remainingEvents = allEvents.filter { !prunedIDSet.contains($0.id) }
            let remainingTree = ConversationTree(
                nodes: remainingEvents,
                activeLeafID: frontierID,
                preferredChildByParentID: selections
            )
            let updatedProjection = SessionProjection.rebuilding(
                from: record.projection,
                activePath: remainingTree.activePath,
                latestSequence: record.projection.latestSequence,
                activeLeafID: frontierID,
                settleInFlightStatus: true
            )
            try updateProjection(handle, projection: updatedProjection)
            return SessionRecoveryFrontier(
                frontierEventID: frontierID,
                prunedEventIDs: prunedIDs,
                projection: updatedProjection
            )
        }
    }

    /// Repositions the session's `active_leaf_id` without altering `session_branch_selections`.
    /// Used by `AgentOrchestrator.regenerateResponse` to set the write cursor at the anchor `.userTurn`
    /// and restore the previous leaf cleanly if cancelled before any event is persisted.
    @discardableResult
    public func setActiveLeaf(
        _ leafID: UUID?,
        for sessionID: SessionID
    ) throws -> SessionProjection {
        let handle = try requireHandle()
        return try withImmediateTransaction(handle) {
            guard let record = try fetchProjectionRecord(handle, sessionID: sessionID) else {
                throw SessionStoreError.sessionNotFound(sessionID)
            }
            if let leafID {
                guard try eventExistsInSession(handle, sessionID: sessionID, eventID: leafID) else {
                    throw SessionStoreError.eventNotFound(leafID)
                }
            }
            let allEvents = try fetchAllEvents(handle, sessionID: sessionID)
            let selections = try fetchBranchSelections(handle, sessionID: sessionID)
            let tree = ConversationTree(
                nodes: allEvents,
                activeLeafID: leafID,
                preferredChildByParentID: selections
            )
            let updated = SessionProjection.rebuilding(
                from: record.projection,
                activePath: tree.activePath,
                latestSequence: record.projection.latestSequence,
                activeLeafID: leafID,
                settleInFlightStatus: true
            )
            try updateProjection(handle, projection: updated)
            return updated
        }
    }

    /// Creates a brand-new standalone session cloned from the linear `[root ... throughEventID]` prefix.
    /// Automatically extends past an intermediate tool-calling `.assistantTurn` to its paired `.toolResultBatch`
    /// so the forked session always contains tool-call-balanced LLM history, and remaps `CompactionEpochEvent`
    /// node IDs + optional session-scoped auxiliary paths (`attachments` / `offloads`).
    @discardableResult
    public func forkSession(
        from sourceSessionID: SessionID,
        throughEventID: UUID,
        newSessionID: SessionID = SessionID(),
        title: String? = nil,
        targetWorkspaceBinding: SessionWorkspaceBinding? = nil,
        pathRewrites: [(from: String, to: String)] = [],
        createdAt: Date = Date()
    ) throws -> SessionProjection {
        let handle = try requireHandle()

        return try withImmediateTransaction(handle) {
            guard let sourceRecord = try fetchProjectionRecord(handle, sessionID: sourceSessionID) else {
                throw SessionStoreError.sessionNotFound(sourceSessionID)
            }
            if try sessionRowExists(handle, sessionID: newSessionID) {
                throw SessionStoreError.sessionAlreadyExists(newSessionID)
            }

            let sourceEvents = try fetchAllEvents(handle, sessionID: sourceSessionID)
            let sourceSelections = try fetchBranchSelections(handle, sessionID: sourceSessionID)
            let sourceTree = ConversationTree(
                nodes: sourceEvents,
                activeLeafID: sourceRecord.projection.activeLeafID,
                preferredChildByParentID: sourceSelections
            )
            guard sourceTree.node(id: throughEventID) != nil else {
                throw SessionStoreError.eventNotFound(throughEventID)
            }

            let prefix = Self.balancedForkPrefix(through: throughEventID, in: sourceTree)
            guard !prefix.isEmpty else {
                throw SessionStoreError.invalidForkTarget(reason: "Fork prefix is empty.")
            }

            let forkTitleSource: SessionTitleSource
            let effectiveTitle: String
            if let explicit = title?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                effectiveTitle = redactor?.redact(explicit) ?? explicit
                forkTitleSource = .user
            } else if sourceRecord.projection.hasTitle {
                let rawTitle = "\(sourceRecord.projection.title) (Fork)"
                effectiveTitle = redactor?.redact(rawTitle) ?? rawTitle
                forkTitleSource = sourceRecord.projection.titleSource == .user ? .user : .auto
            } else {
                effectiveTitle = ""
                forkTitleSource = .untitled
            }
            let normalizedRewrites = pathRewrites.map {
                (
                    from: GuestPathResolver.normalizeLexicalAbsolutePath($0.from),
                    to: GuestPathResolver.normalizeLexicalAbsolutePath($0.to)
                )
            }

            // Build fresh cloned linear event chain with remapped UUIDs & compaction anchors.
            var oldToNewEventID: [UUID: UUID] = [:]
            oldToNewEventID.reserveCapacity(prefix.count)
            var clonedEnvelopes: [SessionEventEnvelope] = []
            clonedEnvelopes.reserveCapacity(prefix.count)

            var previousNewID: UUID?
            for (idx, oldEnvelope) in prefix.enumerated() {
                let newEventID = UUID()
                oldToNewEventID[oldEnvelope.id] = newEventID
                let remappedPayload = Self.remapForkedPayload(
                    oldEnvelope.payload,
                    eventIDMap: oldToNewEventID,
                    pathRewrites: normalizedRewrites
                )
                let effectivePayload = redactor?.redact(remappedPayload) ?? remappedPayload
                let cloned = SessionEventEnvelope(
                    sequence: Int64(idx + 1),
                    id: newEventID,
                    parentID: previousNewID,
                    sessionID: newSessionID,
                    turnID: oldEnvelope.turnID,
                    timestamp: oldEnvelope.timestamp,
                    payload: effectivePayload
                )
                clonedEnvelopes.append(cloned)
                previousNewID = newEventID
            }

            // Restore the working directory effective at `throughEventID` rather than the tip of the source session.
            var effectiveForkWorkingDir = sourceRecord.projection.workingDirectory
            if let lastWorkspaceChange = clonedEnvelopes.last(where: {
                if case .workspaceChanged = $0.payload { return true }
                return false
            }), case .workspaceChanged(let wsEv) = lastWorkspaceChange.payload {
                effectiveForkWorkingDir = wsEv.newDirectory
            } else if let firstWorkspaceChange = clonedEnvelopes.first(where: {
                if case .workspaceChanged = $0.payload { return true }
                return false
            }), case .workspaceChanged(let wsEv) = firstWorkspaceChange.payload {
                effectiveForkWorkingDir = wsEv.previousDirectory
            } else {
                for (oldP, newP) in normalizedRewrites {
                    if let rewritten = Self.rewritePathPrefix(
                        effectiveForkWorkingDir,
                        from: oldP,
                        to: newP,
                        collapseSubpaths: false
                    ) {
                        effectiveForkWorkingDir = rewritten
                        break
                    }
                }
            }

            let resolvedForkBinding: SessionWorkspaceBinding
            if let explicitBinding = targetWorkspaceBinding {
                resolvedForkBinding = explicitBinding
            } else if sourceRecord.projection.isIsolatedSession {
                resolvedForkBinding = .isolated(ownerSessionID: newSessionID)
            } else {
                resolvedForkBinding = sourceRecord.projection.workspaceBinding
            }

            let baseProjection = SessionProjection(
                sessionID: newSessionID,
                title: effectiveTitle,
                titleSource: forkTitleSource,
                createdAt: createdAt,
                updatedAt: createdAt,
                status: .idle,
                activeRuntimeID: sourceRecord.projection.activeRuntimeID,
                workingDirectory: effectiveForkWorkingDir,
                workspaceBinding: resolvedForkBinding,
                agentDriverID: sourceRecord.projection.agentDriverID,
                externalSessionID: nil,
                latestSequence: Int64(clonedEnvelopes.count),
                activeLeafID: previousNewID
            )
            let finalProjection = SessionProjection.rebuilding(
                from: baseProjection,
                activePath: clonedEnvelopes,
                latestSequence: Int64(clonedEnvelopes.count),
                activeLeafID: previousNewID,
                updatedAt: createdAt,
                settleInFlightStatus: true
            )

            try insertProjection(
                handle,
                projection: finalProjection,
                initialRuntimeID: sourceRecord.projection.activeRuntimeID
            )
            for envelope in clonedEnvelopes {
                let payloadJSON = try encodeJSONString(envelope.payload)
                try insertEventRow(handle, envelope: envelope, payloadJSON: payloadJSON)
                try upsertBranchSelection(
                    handle,
                    sessionID: newSessionID,
                    parentID: envelope.parentID,
                    childID: envelope.id
                )
            }

            return finalProjection
        }
    }

    // MARK: - Fork Balancing & Payload Remapping

    /// Extends a fork prefix past any dangling tool-call step along the active path so every
    /// `tool_use` block is paired with its matching `tool_result` block.
    private static func balancedForkPrefix(
        through targetEventID: UUID,
        in tree: ConversationTree<SessionEventEnvelope>
    ) -> [SessionEventEnvelope] {
        var prefix = tree.forkPrefix(through: targetEventID)
        guard let last = prefix.last else { return prefix }

        var pendingCallIDs = Set<String>()
        switch last.payload {
        case .assistantTurn(let assistant) where !assistant.toolCalls.isEmpty:
            pendingCallIDs = Set(assistant.toolCalls.map(\.callID))
        case .toolCallBatch(let batch):
            pendingCallIDs = Set(batch.calls.map(\.callID))
        default:
            return prefix
        }

        // Walk forward along the sticky active path descending from `last` until all pending call IDs resolve.
        let leafID = tree.resolveStickyLeaf(from: last.id)
        let fullBranch = tree.pathToNode(leafID)
        guard let startIndex = fullBranch.firstIndex(where: { $0.id == last.id }) else {
            return prefix
        }

        var idx = startIndex + 1
        while idx < fullBranch.count && !pendingCallIDs.isEmpty {
            let next = fullBranch[idx]
            // Stop if we hit a brand-new user turn before results arrived (aborted turn).
            if case .userTurn = next.payload { break }
            prefix.append(next)
            if case .toolResultBatch(let batch) = next.payload {
                for res in batch.results {
                    pendingCallIDs.remove(res.callID)
                }
            }
            idx += 1
        }
        return prefix
    }

    private static func remapForkedPayload(
        _ payload: SessionEventPayload,
        eventIDMap: [UUID: UUID],
        pathRewrites: [(from: String, to: String)]
    ) -> SessionEventPayload {
        func rewrite(_ path: String) -> String {
            for rule in pathRewrites {
                if let replaced = rewritePathPrefix(path, from: rule.from, to: rule.to, collapseSubpaths: false) {
                    return replaced
                }
            }
            return path
        }

        switch payload {
        case .userTurn(let e):
            guard !pathRewrites.isEmpty && !e.attachments.isEmpty else { return payload }
            return .userTurn(UserTurnEvent(
                text: e.text,
                attachments: e.attachments.map { $0.withRewrittenPath(rewrite($0.path)) }
            ))

        case .assistantTurn(let e):
            guard !pathRewrites.isEmpty else { return payload }
            var updatedText = e.text
            for rule in pathRewrites {
                updatedText = replaceInlinePathPrefix(updatedText, from: rule.from, to: rule.to)
            }
            guard updatedText != e.text else { return payload }
            return .assistantTurn(
                AssistantTurnEvent(
                    text: updatedText,
                    reasoningBlocks: e.reasoningBlocks,
                    reasoningDurationMilliseconds: e.reasoningDurationMilliseconds,
                    toolCalls: e.toolCalls,
                    usage: e.usage,
                    modelID: e.modelID,
                    finishReason: e.finishReason
                )
            )

        case .toolResultBatch(let batch):
            guard !pathRewrites.isEmpty else { return payload }
            let remapped = batch.results.map { r in
                ToolResultRecord(
                    callID: r.callID,
                    toolName: r.toolName,
                    output: r.output,
                    isError: r.isError,
                    errorCode: r.errorCode,
                    offloadedPath: r.offloadedPath.map(rewrite),
                    durationMilliseconds: r.durationMilliseconds,
                    metadata: r.metadata,
                    attachments: r.attachments.map { $0.withRewrittenPath(rewrite($0.path)) }
                )
            }
            return .toolResultBatch(ToolResultBatchEvent(results: remapped))

        case .workspaceChanged(let ev):
            guard !pathRewrites.isEmpty else { return payload }
            return .workspaceChanged(
                WorkspaceChangedEvent(
                    previousDirectory: rewrite(ev.previousDirectory),
                    newDirectory: rewrite(ev.newDirectory)
                )
            )

        case .compactionEpoch(let e):
            let remappedCoveredID = eventIDMap[e.coveredThroughEventID] ?? e.coveredThroughEventID
            let remappedArtifacts = pathRewrites.isEmpty ? e.artifactPaths : e.artifactPaths.map(rewrite)
            return .compactionEpoch(
                CompactionEpochEvent(
                    epochIndex: e.epochIndex,
                    coveredThroughEventID: remappedCoveredID,
                    summaryText: e.summaryText,
                    preservedPlan: e.preservedPlan,
                    artifactPaths: remappedArtifacts,
                    estimatedTokensBefore: e.estimatedTokensBefore,
                    estimatedTokensAfter: e.estimatedTokensAfter
                )
            )

        default:
            return payload
        }
    }

    // MARK: - Internal SQLite Helpers

    private struct ProjectionRecord {
        let projection: SessionProjection
        let initialRuntimeID: RuntimeID?
    }

    private func requireHandle() throws -> OpaquePointer {
        guard let handle = connection.handle else {
            throw SessionStoreError.storeClosed
        }
        return handle
    }

    private static func configureConnection(_ handle: OpaquePointer) throws {
        let mode = try querySingleString(handle, sql: "PRAGMA journal_mode = WAL;")
        guard mode.lowercased() == "wal" else {
            throw SessionStoreError.walModeNotEnabled(actualMode: mode)
        }
        try exec(handle, sql: "PRAGMA synchronous = NORMAL;")
        try exec(handle, sql: "PRAGMA foreign_keys = ON;")
        try exec(handle, sql: "PRAGMA busy_timeout = 5000;")
        try exec(handle, sql: "PRAGMA temp_store = MEMORY;")
    }

    private static func runMigrations(
        _ handle: OpaquePointer,
        migrations: [SessionStoreMigration],
        supportedVersion: Int
    ) throws {
        try exec(
            handle,
            sql: """
                CREATE TABLE IF NOT EXISTS schema_migrations (
                    version INTEGER PRIMARY KEY,
                    name TEXT NOT NULL,
                    applied_at REAL NOT NULL
                );
                """
        )

        let currentVersion = try queryInt(handle, sql: "SELECT COALESCE(MAX(version), 0) FROM schema_migrations;")
        if currentVersion > supportedVersion {
            throw SessionStoreError.unsupportedNewerSchemaVersion(
                found: currentVersion,
                supported: supportedVersion
            )
        }

        for migration in migrations where migration.version > currentVersion {
            try exec(handle, sql: "BEGIN IMMEDIATE;")
            do {
                let skipAlreadyAppliedTitleSourceColumn =
                    if migration.version == 3, migration.name == "add_session_title_source" {
                        try columnExists(handle, table: "session_projections", column: "title_source")
                    } else {
                        false
                    }
                if !skipAlreadyAppliedTitleSourceColumn {
                    for statement in migration.statements {
                        try exec(handle, sql: statement)
                    }
                }
                let stmt = try prepare(
                    handle,
                    sql: "INSERT INTO schema_migrations (version, name, applied_at) VALUES (?, ?, ?);"
                )
                defer { sqlite3_finalize(stmt) }
                try bindInt64(handle, stmt: stmt, index: 1, value: Int64(migration.version))
                try bindText(handle, stmt: stmt, index: 2, value: migration.name)
                try bindDouble(handle, stmt: stmt, index: 3, value: Date().timeIntervalSinceReferenceDate)
                let rc = sqlite3_step(stmt)
                guard rc == SQLITE_DONE else {
                    throw makeSQLiteError(handle, operation: "recordMigration", code: rc)
                }
                try exec(handle, sql: "COMMIT;")
            } catch {
                _ = try? exec(handle, sql: "ROLLBACK;")
                throw SessionStoreError.migrationFailed(
                    version: migration.version,
                    name: migration.name,
                    reason: error.localizedDescription
                )
            }
        }
    }

    private static func columnExists(_ handle: OpaquePointer, table: String, column: String) throws -> Bool {
        let stmt = try prepare(handle, sql: "PRAGMA table_info(\(table));")
        defer { sqlite3_finalize(stmt) }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                if let name = columnOptionalText(stmt, index: 1), name == column {
                    return true
                }
            } else if rc == SQLITE_DONE {
                return false
            } else {
                throw makeSQLiteError(handle, operation: "columnExists", code: rc)
            }
        }
    }

    private func withImmediateTransaction<T>(_ handle: OpaquePointer, _ body: () throws -> T) throws -> T {
        try Self.exec(handle, sql: "BEGIN IMMEDIATE;")
        do {
            let result = try body()
            try Self.exec(handle, sql: "COMMIT;")
            if let refreshed = try? Self.fetchAllSessions(handle, decoder: decoder) {
                sessionsBroadcaster.send(refreshed)
            }
            return result
        } catch {
            _ = try? Self.exec(handle, sql: "ROLLBACK;")
            throw error
        }
    }

    private static func fetchAllSessions(
        _ handle: OpaquePointer,
        decoder: JSONDecoder,
        includeSubagents: Bool = false
    ) throws -> [SessionProjection] {
        let whereClause = includeSubagents ? "" : "WHERE parent_session_id IS NULL\n            "
        let sql = """
            SELECT session_id, title, created_at, updated_at, status_json, initial_runtime_id,
                   active_runtime_id, working_directory, latest_sequence, active_leaf_id,
                   turn_count, last_message_preview,
                   latest_compaction_epoch, total_input_tokens, total_output_tokens,
                   total_cached_input_tokens, parent_session_id, subagent_role,
                   workspace_id, agent_driver_id, external_session_id,
                   workspace_kind, isolated_owner_session_id, title_source
            FROM session_projections
            \(whereClause)ORDER BY updated_at DESC, created_at DESC;
            """
        let stmt = try prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }

        var results: [SessionProjection] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                results.append(try decodeProjectionRecord(stmt, decoder: decoder).projection)
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw makeSQLiteError(handle, operation: "listSessions", code: rc)
            }
        }
        return results
    }

    private func sessionRowExists(_ handle: OpaquePointer, sessionID: SessionID) throws -> Bool {
        let stmt = try Self.prepare(handle, sql: "SELECT 1 FROM session_projections WHERE session_id = ? LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(handle, stmt: stmt, index: 1, value: sessionID.uuidString)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW { return true }
        if rc == SQLITE_DONE { return false }
        throw Self.makeSQLiteError(handle, operation: "sessionRowExists", code: rc)
    }

    private func eventExistsInSession(_ handle: OpaquePointer, sessionID: SessionID, eventID: UUID) throws -> Bool {
        let stmt = try Self.prepare(
            handle,
            sql: "SELECT 1 FROM session_events WHERE session_id = ? AND event_id = ? LIMIT 1;"
        )
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(handle, stmt: stmt, index: 1, value: sessionID.uuidString)
        try Self.bindText(handle, stmt: stmt, index: 2, value: eventID.uuidString.lowercased())
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW { return true }
        if rc == SQLITE_DONE { return false }
        throw Self.makeSQLiteError(handle, operation: "eventExistsInSession", code: rc)
    }

    private func fetchProjectionRecord(_ handle: OpaquePointer, sessionID: SessionID) throws -> ProjectionRecord? {
        let sql = """
            SELECT session_id, title, created_at, updated_at, status_json, initial_runtime_id,
                   active_runtime_id, working_directory, latest_sequence, active_leaf_id,
                   turn_count, last_message_preview,
                   latest_compaction_epoch, total_input_tokens, total_output_tokens,
                   total_cached_input_tokens, parent_session_id, subagent_role,
                   workspace_id, agent_driver_id, external_session_id,
                   workspace_kind, isolated_owner_session_id, title_source
            FROM session_projections
            WHERE session_id = ?
            LIMIT 1;
            """
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(handle, stmt: stmt, index: 1, value: sessionID.uuidString)

        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW {
            return try Self.decodeProjectionRecord(stmt, decoder: decoder)
        }
        if rc == SQLITE_DONE {
            return nil
        }
        throw Self.makeSQLiteError(handle, operation: "fetchProjectionRecord", code: rc)
    }

    private func insertProjection(
        _ handle: OpaquePointer,
        projection: SessionProjection,
        initialRuntimeID: RuntimeID?
    ) throws {
        let sql = """
            INSERT INTO session_projections (
                session_id, title, created_at, updated_at, status_json, initial_runtime_id,
                active_runtime_id, working_directory, latest_sequence, active_leaf_id,
                turn_count, last_message_preview,
                latest_compaction_epoch, total_input_tokens, total_output_tokens,
                total_cached_input_tokens, parent_session_id, subagent_role,
                workspace_id, agent_driver_id, external_session_id,
                workspace_kind, isolated_owner_session_id, title_source
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }

        let statusJSON = try encodeJSONString(projection.status)
        let (workspaceKind, persistedWorkspaceID, persistedOwnerID) = Self.encodeWorkspaceBinding(projection.workspaceBinding)
        try Self.bindText(handle, stmt: stmt, index: 1, value: projection.sessionID.uuidString)
        try Self.bindText(handle, stmt: stmt, index: 2, value: projection.title)
        try Self.bindDouble(handle, stmt: stmt, index: 3, value: projection.createdAt.timeIntervalSinceReferenceDate)
        try Self.bindDouble(handle, stmt: stmt, index: 4, value: projection.updatedAt.timeIntervalSinceReferenceDate)
        try Self.bindText(handle, stmt: stmt, index: 5, value: statusJSON)
        try Self.bindOptionalText(handle, stmt: stmt, index: 6, value: initialRuntimeID?.rawValue)
        try Self.bindOptionalText(handle, stmt: stmt, index: 7, value: projection.activeRuntimeID?.rawValue)
        try Self.bindText(handle, stmt: stmt, index: 8, value: projection.workingDirectory)
        try Self.bindInt64(handle, stmt: stmt, index: 9, value: projection.latestSequence)
        try Self.bindOptionalText(handle, stmt: stmt, index: 10, value: projection.activeLeafID?.uuidString.lowercased())
        try Self.bindInt64(handle, stmt: stmt, index: 11, value: Int64(projection.turnCount))
        try Self.bindText(handle, stmt: stmt, index: 12, value: projection.lastMessagePreview)
        try Self.bindInt64(handle, stmt: stmt, index: 13, value: Int64(projection.latestCompactionEpoch))
        try Self.bindInt64(handle, stmt: stmt, index: 14, value: Int64(projection.totalInputTokens))
        try Self.bindInt64(handle, stmt: stmt, index: 15, value: Int64(projection.totalOutputTokens))
        try Self.bindInt64(handle, stmt: stmt, index: 16, value: Int64(projection.totalCachedInputTokens))
        try Self.bindOptionalText(handle, stmt: stmt, index: 17, value: projection.parentSessionID?.uuidString)
        try Self.bindOptionalText(handle, stmt: stmt, index: 18, value: projection.subagentRole)
        try Self.bindOptionalText(handle, stmt: stmt, index: 19, value: persistedWorkspaceID)
        try Self.bindText(handle, stmt: stmt, index: 20, value: projection.agentDriverID.rawValue)
        try Self.bindOptionalText(handle, stmt: stmt, index: 21, value: projection.externalSessionID)
        try Self.bindText(handle, stmt: stmt, index: 22, value: workspaceKind)
        try Self.bindOptionalText(handle, stmt: stmt, index: 23, value: persistedOwnerID)
        try Self.bindText(handle, stmt: stmt, index: 24, value: projection.titleSource.rawValue)

        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw Self.makeSQLiteError(handle, operation: "insertProjection", code: rc)
        }
    }

    private func updateProjection(_ handle: OpaquePointer, projection: SessionProjection) throws {
        let sql = """
            UPDATE session_projections
            SET title = ?,
                updated_at = ?,
                status_json = ?,
                active_runtime_id = ?,
                working_directory = ?,
                latest_sequence = ?,
                active_leaf_id = ?,
                turn_count = ?,
                last_message_preview = ?,
                latest_compaction_epoch = ?,
                total_input_tokens = ?,
                total_output_tokens = ?,
                total_cached_input_tokens = ?,
                workspace_id = ?,
                agent_driver_id = ?,
                external_session_id = ?,
                workspace_kind = ?,
                isolated_owner_session_id = ?,
                title_source = ?
            WHERE session_id = ?;
            """
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }

        let statusJSON = try encodeJSONString(projection.status)
        let (workspaceKind, persistedWorkspaceID, persistedOwnerID) = Self.encodeWorkspaceBinding(projection.workspaceBinding)
        try Self.bindText(handle, stmt: stmt, index: 1, value: projection.title)
        try Self.bindDouble(handle, stmt: stmt, index: 2, value: projection.updatedAt.timeIntervalSinceReferenceDate)
        try Self.bindText(handle, stmt: stmt, index: 3, value: statusJSON)
        try Self.bindOptionalText(handle, stmt: stmt, index: 4, value: projection.activeRuntimeID?.rawValue)
        try Self.bindText(handle, stmt: stmt, index: 5, value: projection.workingDirectory)
        try Self.bindInt64(handle, stmt: stmt, index: 6, value: projection.latestSequence)
        try Self.bindOptionalText(handle, stmt: stmt, index: 7, value: projection.activeLeafID?.uuidString.lowercased())
        try Self.bindInt64(handle, stmt: stmt, index: 8, value: Int64(projection.turnCount))
        try Self.bindText(handle, stmt: stmt, index: 9, value: projection.lastMessagePreview)
        try Self.bindInt64(handle, stmt: stmt, index: 10, value: Int64(projection.latestCompactionEpoch))
        try Self.bindInt64(handle, stmt: stmt, index: 11, value: Int64(projection.totalInputTokens))
        try Self.bindInt64(handle, stmt: stmt, index: 12, value: Int64(projection.totalOutputTokens))
        try Self.bindInt64(handle, stmt: stmt, index: 13, value: Int64(projection.totalCachedInputTokens))
        try Self.bindOptionalText(handle, stmt: stmt, index: 14, value: persistedWorkspaceID)
        try Self.bindText(handle, stmt: stmt, index: 15, value: projection.agentDriverID.rawValue)
        try Self.bindOptionalText(handle, stmt: stmt, index: 16, value: projection.externalSessionID)
        try Self.bindText(handle, stmt: stmt, index: 17, value: workspaceKind)
        try Self.bindOptionalText(handle, stmt: stmt, index: 18, value: persistedOwnerID)
        try Self.bindText(handle, stmt: stmt, index: 19, value: projection.titleSource.rawValue)
        try Self.bindText(handle, stmt: stmt, index: 20, value: projection.sessionID.uuidString)

        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw Self.makeSQLiteError(handle, operation: "updateProjection", code: rc)
        }
    }

    private func upsertBranchSelection(
        _ handle: OpaquePointer,
        sessionID: SessionID,
        parentID: UUID?,
        childID: UUID
    ) throws {
        let sql = """
            INSERT INTO session_branch_selections (session_id, parent_key, selected_child_id)
            VALUES (?, ?, ?)
            ON CONFLICT(session_id, parent_key)
            DO UPDATE SET selected_child_id = excluded.selected_child_id;
            """
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(handle, stmt: stmt, index: 1, value: sessionID.uuidString)
        try Self.bindText(handle, stmt: stmt, index: 2, value: ConversationTree<SessionEventEnvelope>.selectionKey(for: parentID))
        try Self.bindText(handle, stmt: stmt, index: 3, value: childID.uuidString.lowercased())
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw Self.makeSQLiteError(handle, operation: "upsertBranchSelection", code: rc)
        }
    }

    private func deleteEventRow(
        _ handle: OpaquePointer,
        sessionID: SessionID,
        eventID: UUID
    ) throws {
        let sql = "DELETE FROM session_events WHERE session_id = ? AND event_id = ?;"
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(handle, stmt: stmt, index: 1, value: sessionID.uuidString)
        try Self.bindText(handle, stmt: stmt, index: 2, value: eventID.uuidString.lowercased())
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw Self.makeSQLiteError(handle, operation: "deleteEventRow", code: rc)
        }
    }

    private func deleteBranchSelection(
        _ handle: OpaquePointer,
        sessionID: SessionID,
        parentID: UUID?
    ) throws {
        let sql = "DELETE FROM session_branch_selections WHERE session_id = ? AND parent_key = ?;"
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(handle, stmt: stmt, index: 1, value: sessionID.uuidString)
        try Self.bindText(handle, stmt: stmt, index: 2, value: ConversationTree<SessionEventEnvelope>.selectionKey(for: parentID))
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw Self.makeSQLiteError(handle, operation: "deleteBranchSelection", code: rc)
        }
    }

    private func fetchBranchSelections(
        _ handle: OpaquePointer,
        sessionID: SessionID
    ) throws -> [UUID?: UUID] {
        let sql = """
            SELECT parent_key, selected_child_id
            FROM session_branch_selections
            WHERE session_id = ?;
            """
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(handle, stmt: stmt, index: 1, value: sessionID.uuidString)

        var map: [UUID?: UUID] = [:]
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                let parentKey = try Self.columnText(stmt, index: 0)
                let childRaw = try Self.columnText(stmt, index: 1)
                guard let childID = UUID(uuidString: childRaw) else {
                    throw SessionStoreError.serializationFailure(reason: "Invalid selected_child_id UUID: '\(childRaw)'")
                }
                let parentID = ConversationTree<SessionEventEnvelope>.parentID(fromSelectionKey: parentKey)
                map[parentID] = childID
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw Self.makeSQLiteError(handle, operation: "fetchBranchSelections", code: rc)
            }
        }
        return map
    }

    private func rewriteSessionEventPaths(
        _ handle: OpaquePointer,
        sessionID: SessionID,
        from normalizedOld: String,
        to normalizedNew: String,
        collapseSubpaths: Bool
    ) throws {
        let events = try fetchAllEvents(
            handle,
            sessionID: sessionID,
            types: [.workspaceChanged, .userTurn, .assistantTurn, .toolResultBatch, .compactionEpoch]
        )
        guard !events.isEmpty else { return }

        let updateSQL = "UPDATE session_events SET payload_json = ? WHERE session_id = ? AND sequence = ?;"
        let stmt = try Self.prepare(handle, sql: updateSQL)
        defer { sqlite3_finalize(stmt) }

        for envelope in events {
            guard let rewritten = Self.rewritePayloadPaths(
                envelope.payload,
                from: normalizedOld,
                to: normalizedNew,
                collapseSubpaths: collapseSubpaths
            ) else {
                continue
            }
            let payloadJSON = try encodeJSONString(rewritten)
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            try Self.bindText(handle, stmt: stmt, index: 1, value: payloadJSON)
            try Self.bindText(handle, stmt: stmt, index: 2, value: sessionID.uuidString)
            try Self.bindInt64(handle, stmt: stmt, index: 3, value: envelope.sequence)
            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_DONE else {
                throw Self.makeSQLiteError(handle, operation: "rewriteSessionEventPaths", code: rc)
            }
        }
    }

    private static func encodeWorkspaceBinding(
        _ binding: SessionWorkspaceBinding
    ) -> (kind: String, workspaceID: String?, isolatedOwnerSessionID: String?) {
        switch binding {
        case .isolated(let ownerSessionID):
            return ("isolated", nil, ownerSessionID.uuidString)
        case .shared(let workspaceID):
            return ("shared", workspaceID, nil)
        }
    }

    private static func decodeWorkspaceBinding(
        kind: String,
        workspaceID: String?,
        isolatedOwnerSessionID: String?
    ) throws -> SessionWorkspaceBinding {
        switch kind {
        case "shared":
            guard isolatedOwnerSessionID == nil else {
                throw SessionStoreError.serializationFailure(
                    reason: "Shared session row unexpectedly has isolated_owner_session_id='\(isolatedOwnerSessionID ?? "")'."
                )
            }
            return .shared(workspaceID: workspaceID)
        case "isolated":
            guard workspaceID == nil else {
                throw SessionStoreError.serializationFailure(
                    reason: "Isolated session row unexpectedly has workspace_id='\(workspaceID ?? "")'."
                )
            }
            guard let rawOwner = isolatedOwnerSessionID,
                  let ownerID = SessionID(uuidString: rawOwner) else {
                throw SessionStoreError.serializationFailure(
                    reason: "Isolated session row has missing or invalid isolated_owner_session_id: '\(isolatedOwnerSessionID ?? "<null>")'."
                )
            }
            return .isolated(ownerSessionID: ownerID)
        default:
            throw SessionStoreError.serializationFailure(
                reason: "Invalid workspace_kind '\(kind)'."
            )
        }
    }

    /// Replaces occurrences of `normalizedOld` inside prose/Markdown text only at path-safe
    /// boundaries (followed by `/`, punctuation, whitespace, or end-of-string), preventing partial
    /// prefix corruption while keeping embedded media/file links valid after fork or promotion.
    private static func replaceInlinePathPrefix(
        _ text: String,
        from normalizedOld: String,
        to normalizedNew: String
    ) -> String {
        guard !normalizedOld.isEmpty, normalizedOld != normalizedNew, text.contains(normalizedOld) else {
            return text
        }
        var output = ""
        output.reserveCapacity(text.count)
        var searchStart = text.startIndex
        while let range = text.range(of: normalizedOld, range: searchStart..<text.endIndex) {
            let boundaryOK: Bool
            if range.upperBound == text.endIndex {
                boundaryOK = true
            } else {
                let nextChar = text[range.upperBound]
                boundaryOK = !nextChar.isASCII
                    || nextChar == "/"
                    || nextChar.isWhitespace
                    || ")]}\"'`<>.,;:!?".contains(nextChar)
            }
            let leadingOK: Bool
            if range.lowerBound == text.startIndex {
                leadingOK = true
            } else {
                let prevChar = text[text.index(before: range.lowerBound)]
                leadingOK = !prevChar.isASCII
                    || (!prevChar.isLetter && !prevChar.isNumber && prevChar != "_" && prevChar != "-" && prevChar != "/" && prevChar != ".")
            }
            output.append(contentsOf: text[searchStart..<range.lowerBound])
            if leadingOK && boundaryOK {
                output.append(normalizedNew)
            } else {
                output.append(contentsOf: text[range])
            }
            searchStart = range.upperBound
        }
        output.append(contentsOf: text[searchStart..<text.endIndex])
        return output
    }

    private static func rewritePathPrefix(
        _ path: String,
        from normalizedOld: String,
        to normalizedNew: String,
        collapseSubpaths: Bool
    ) -> String? {
        let norm = GuestPathResolver.normalizeLexicalAbsolutePath(path)
        if norm == normalizedOld {
            return normalizedNew
        }
        let oldWithSlash = normalizedOld == "/" ? "/" : "\(normalizedOld)/"
        if norm.hasPrefix(oldWithSlash) {
            if collapseSubpaths {
                return normalizedNew
            }
            let tail = String(norm.dropFirst(normalizedOld.count))
            return GuestPathResolver.normalizeLexicalAbsolutePath("\(normalizedNew)\(tail)")
        }
        return nil
    }

    private static func rewritePayloadPaths(
        _ payload: SessionEventPayload,
        from normalizedOld: String,
        to normalizedNew: String,
        collapseSubpaths: Bool
    ) -> SessionEventPayload? {
        switch payload {
        case .workspaceChanged(let ev):
            let newPrev = rewritePathPrefix(
                ev.previousDirectory,
                from: normalizedOld,
                to: normalizedNew,
                collapseSubpaths: collapseSubpaths
            )
            let newDir = rewritePathPrefix(
                ev.newDirectory,
                from: normalizedOld,
                to: normalizedNew,
                collapseSubpaths: collapseSubpaths
            )
            guard newPrev != nil || newDir != nil else { return nil }
            return .workspaceChanged(
                WorkspaceChangedEvent(
                    previousDirectory: newPrev ?? ev.previousDirectory,
                    newDirectory: newDir ?? ev.newDirectory
                )
            )

        case .userTurn(let ev):
            var changed = false
            let rewrittenAttachments = ev.attachments.map { att -> AttachmentDescriptor in
                if let rewritten = rewritePathPrefix(
                    att.path,
                    from: normalizedOld,
                    to: normalizedNew,
                    collapseSubpaths: collapseSubpaths
                ) {
                    changed = true
                    return att.withRewrittenPath(rewritten)
                }
                return att
            }
            guard changed else { return nil }
            return .userTurn(UserTurnEvent(text: ev.text, attachments: rewrittenAttachments))

        case .assistantTurn(let ev):
            guard !collapseSubpaths else { return nil }
            let updatedText = replaceInlinePathPrefix(ev.text, from: normalizedOld, to: normalizedNew)
            guard updatedText != ev.text else { return nil }
            return .assistantTurn(
                AssistantTurnEvent(
                    text: updatedText,
                    reasoningBlocks: ev.reasoningBlocks,
                    reasoningDurationMilliseconds: ev.reasoningDurationMilliseconds,
                    toolCalls: ev.toolCalls,
                    usage: ev.usage,
                    modelID: ev.modelID,
                    finishReason: ev.finishReason
                )
            )

        case .toolResultBatch(let ev):
            var changed = false
            let rewrittenResults = ev.results.map { rec -> ToolResultRecord in
                var recordChanged = false
                let newOffload: String?
                if let offload = rec.offloadedPath,
                   let rewritten = rewritePathPrefix(
                       offload,
                       from: normalizedOld,
                       to: normalizedNew,
                       collapseSubpaths: collapseSubpaths
                   ) {
                    newOffload = rewritten
                    recordChanged = true
                } else {
                    newOffload = rec.offloadedPath
                }

                let newAttachments = rec.attachments.map { att -> AttachmentDescriptor in
                    if let rewritten = rewritePathPrefix(
                        att.path,
                        from: normalizedOld,
                        to: normalizedNew,
                        collapseSubpaths: collapseSubpaths
                    ) {
                        recordChanged = true
                        return att.withRewrittenPath(rewritten)
                    }
                    return att
                }

                guard recordChanged else {
                    return rec
                }
                changed = true
                return ToolResultRecord(
                    callID: rec.callID,
                    toolName: rec.toolName,
                    output: rec.output,
                    isError: rec.isError,
                    errorCode: rec.errorCode,
                    offloadedPath: newOffload,
                    durationMilliseconds: rec.durationMilliseconds,
                    metadata: rec.metadata,
                    attachments: newAttachments
                )
            }
            guard changed else { return nil }
            return .toolResultBatch(ToolResultBatchEvent(results: rewrittenResults))

        case .compactionEpoch(let ev):
            var changed = false
            let rewrittenArtifacts = ev.artifactPaths.map { path -> String in
                if let rewritten = rewritePathPrefix(
                    path,
                    from: normalizedOld,
                    to: normalizedNew,
                    collapseSubpaths: collapseSubpaths
                ) {
                    changed = true
                    return rewritten
                }
                return path
            }
            guard changed else { return nil }
            return .compactionEpoch(
                CompactionEpochEvent(
                    epochIndex: ev.epochIndex,
                    coveredThroughEventID: ev.coveredThroughEventID,
                    summaryText: ev.summaryText,
                    preservedPlan: ev.preservedPlan,
                    artifactPaths: rewrittenArtifacts,
                    estimatedTokensBefore: ev.estimatedTokensBefore,
                    estimatedTokensAfter: ev.estimatedTokensAfter
                )
            )

        default:
            return nil
        }
    }

    private func insertEventRow(
        _ handle: OpaquePointer,
        envelope: SessionEventEnvelope,
        payloadJSON: String
    ) throws {
        let sql = """
            INSERT INTO session_events (
                session_id, sequence, event_id, parent_id, turn_id, event_type, timestamp, payload_json
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?);
            """
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }

        try Self.bindText(handle, stmt: stmt, index: 1, value: envelope.sessionID.uuidString)
        try Self.bindInt64(handle, stmt: stmt, index: 2, value: envelope.sequence)
        try Self.bindText(handle, stmt: stmt, index: 3, value: envelope.id.uuidString.lowercased())
        try Self.bindOptionalText(handle, stmt: stmt, index: 4, value: envelope.parentID?.uuidString.lowercased())
        try Self.bindOptionalText(handle, stmt: stmt, index: 5, value: envelope.turnID?.uuidString.lowercased())
        try Self.bindText(handle, stmt: stmt, index: 6, value: envelope.payload.eventType.rawValue)
        try Self.bindDouble(handle, stmt: stmt, index: 7, value: envelope.timestamp.timeIntervalSinceReferenceDate)
        try Self.bindText(handle, stmt: stmt, index: 8, value: payloadJSON)

        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw Self.makeSQLiteError(handle, operation: "insertEventRow", code: rc)
        }
    }

    private func fetchAllEvents(
        _ handle: OpaquePointer,
        sessionID: SessionID,
        types: Set<SessionEventType>? = nil
    ) throws -> [SessionEventEnvelope] {
        var clauses: [String] = ["session_id = ?"]
        let sortedTypes: [String]
        if let types {
            if types.isEmpty { return [] }
            sortedTypes = types.map(\.rawValue).sorted()
            let placeholders = sortedTypes.map { _ in "?" }.joined(separator: ", ")
            clauses.append("event_type IN (\(placeholders))")
        } else {
            sortedTypes = []
        }

        let sql = """
            SELECT sequence, event_id, parent_id, session_id, turn_id, timestamp, payload_json
            FROM session_events
            WHERE \(clauses.joined(separator: " AND "))
            ORDER BY sequence ASC;
            """
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }

        var bindIdx: Int32 = 1
        try Self.bindText(handle, stmt: stmt, index: bindIdx, value: sessionID.uuidString)
        bindIdx += 1
        for typeName in sortedTypes {
            try Self.bindText(handle, stmt: stmt, index: bindIdx, value: typeName)
            bindIdx += 1
        }

        var envelopes: [SessionEventEnvelope] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                envelopes.append(try decodeEventEnvelope(stmt))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw Self.makeSQLiteError(handle, operation: "fetchAllEvents", code: rc)
            }
        }
        return envelopes
    }

    private static func decodeProjectionRecord(
        _ stmt: OpaquePointer,
        decoder: JSONDecoder
    ) throws -> ProjectionRecord {
        let sidRaw = try columnText(stmt, index: 0)
        guard let sessionID = SessionID(uuidString: sidRaw) else {
            throw SessionStoreError.serializationFailure(reason: "Invalid session_id UUID: '\(sidRaw)'")
        }
        let title = try columnText(stmt, index: 1)
        let createdAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 2))
        let updatedAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 3))
        let statusJSON = try columnText(stmt, index: 4)
        let status: SessionStatus = try decodeJSONString(statusJSON, decoder: decoder)
        let initialRuntimeID = Self.columnOptionalText(stmt, index: 5).map { RuntimeID($0) }
        let activeRuntimeID = Self.columnOptionalText(stmt, index: 6).map { RuntimeID($0).canonicalizedForLocalMigration }
        let workingDirectory = Self.columnOptionalText(stmt, index: 7)
            ?? WorkspaceStorageLayout.workspacesGuestRoot
        let latestSequence = sqlite3_column_int64(stmt, 8)
        let activeLeafID: UUID?
        if let rawLeaf = Self.columnOptionalText(stmt, index: 9) {
            guard let parsed = UUID(uuidString: rawLeaf) else {
                throw SessionStoreError.serializationFailure(reason: "Invalid active_leaf_id UUID: '\(rawLeaf)'")
            }
            activeLeafID = parsed
        } else {
            activeLeafID = nil
        }
        let turnCount = Int(sqlite3_column_int64(stmt, 10))
        let preview = try Self.columnText(stmt, index: 11)

        let latestCompactionEpoch = Int(sqlite3_column_int64(stmt, 12))
        let totalInputTokens = Int(sqlite3_column_int64(stmt, 13))
        let totalOutputTokens = Int(sqlite3_column_int64(stmt, 14))
        let totalCachedInputTokens = Int(sqlite3_column_int64(stmt, 15))
        let parentSessionID: SessionID?
        if let rawParentSession = Self.columnOptionalText(stmt, index: 16) {
            guard let parsed = SessionID(uuidString: rawParentSession) else {
                throw SessionStoreError.serializationFailure(reason: "Invalid parent_session_id UUID: '\(rawParentSession)'")
            }
            parentSessionID = parsed
        } else {
            parentSessionID = nil
        }
        let subagentRole = Self.columnOptionalText(stmt, index: 17)
        let workspaceID = Self.columnOptionalText(stmt, index: 18)
        let agentDriverID: AgentDriverID
        if let rawDriverID = Self.columnOptionalText(stmt, index: 19), !rawDriverID.isEmpty {
            guard let parsed = AgentDriverID(rawValue: rawDriverID) else {
                throw SessionStoreError.serializationFailure(reason: "Invalid agent_driver_id: '\(rawDriverID)'")
            }
            agentDriverID = parsed
        } else {
            agentDriverID = .builtIn
        }
        let externalSessionID = Self.columnOptionalText(stmt, index: 20)
        let rawWorkspaceKind = try Self.columnText(stmt, index: 21)
        let rawIsolatedOwnerID = Self.columnOptionalText(stmt, index: 22)
        let rawTitleSource = Self.columnOptionalText(stmt, index: 23)
        let titleSource = rawTitleSource.flatMap(SessionTitleSource.init(rawValue:))
            ?? (title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .untitled : .user)
        let workspaceBinding = try Self.decodeWorkspaceBinding(
            kind: rawWorkspaceKind,
            workspaceID: workspaceID,
            isolatedOwnerSessionID: rawIsolatedOwnerID
        )

        let projection = SessionProjection(
            sessionID: sessionID,
            title: title,
            titleSource: titleSource,
            createdAt: createdAt,
            updatedAt: updatedAt,
            status: status,
            activeRuntimeID: activeRuntimeID,
            workingDirectory: workingDirectory,
            workspaceBinding: workspaceBinding,
            agentDriverID: agentDriverID,
            externalSessionID: externalSessionID,
            latestSequence: latestSequence,
            activeLeafID: activeLeafID,
            turnCount: turnCount,
            lastMessagePreview: preview,
            latestCompactionEpoch: latestCompactionEpoch,
            totalInputTokens: totalInputTokens,
            totalOutputTokens: totalOutputTokens,
            totalCachedInputTokens: totalCachedInputTokens,
            parentSessionID: parentSessionID,
            subagentRole: subagentRole
        )
        return ProjectionRecord(
            projection: projection,
            initialRuntimeID: initialRuntimeID
        )
    }

    private func decodeEventEnvelope(_ stmt: OpaquePointer) throws -> SessionEventEnvelope {
        let sequence = sqlite3_column_int64(stmt, 0)
        let eventIDRaw = try Self.columnText(stmt, index: 1)
        guard let eventID = UUID(uuidString: eventIDRaw) else {
            throw SessionStoreError.serializationFailure(reason: "Invalid event_id UUID: '\(eventIDRaw)'")
        }
        let parentID: UUID?
        if let rawParent = Self.columnOptionalText(stmt, index: 2) {
            guard let parsed = UUID(uuidString: rawParent) else {
                throw SessionStoreError.serializationFailure(reason: "Invalid parent_id UUID: '\(rawParent)'")
            }
            parentID = parsed
        } else {
            parentID = nil
        }
        let sessionIDRaw = try Self.columnText(stmt, index: 3)
        guard let sessionID = SessionID(uuidString: sessionIDRaw) else {
            throw SessionStoreError.serializationFailure(reason: "Invalid session_id UUID: '\(sessionIDRaw)'")
        }
        let turnID: UUID?
        if let rawTurn = Self.columnOptionalText(stmt, index: 4) {
            guard let parsed = UUID(uuidString: rawTurn) else {
                throw SessionStoreError.serializationFailure(reason: "Invalid turn_id UUID: '\(rawTurn)'")
            }
            turnID = parsed
        } else {
            turnID = nil
        }
        let timestamp = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 5))
        let payloadJSON = try Self.columnText(stmt, index: 6)
        let payload: SessionEventPayload = try decodeJSONString(payloadJSON)

        return SessionEventEnvelope(
            sequence: sequence,
            id: eventID,
            parentID: parentID,
            sessionID: sessionID,
            turnID: turnID,
            timestamp: timestamp,
            payload: payload
        )
    }

    private func encodeJSONString<T: Encodable>(_ value: T) throws -> String {
        do {
            let data = try encoder.encode(value)
            guard let string = String(data: data, encoding: .utf8) else {
                throw SessionStoreError.serializationFailure(reason: "Encoded JSON was not valid UTF-8.")
            }
            return string
        } catch let error as SessionStoreError {
            throw error
        } catch {
            throw SessionStoreError.serializationFailure(reason: error.localizedDescription)
        }
    }

    private func decodeJSONString<T: Decodable>(_ raw: String) throws -> T {
        try Self.decodeJSONString(raw, decoder: decoder)
    }

    private static func decodeJSONString<T: Decodable>(_ raw: String, decoder: JSONDecoder) throws -> T {
        do {
            return try decoder.decode(T.self, from: Data(raw.utf8))
        } catch {
            throw SessionStoreError.serializationFailure(reason: error.localizedDescription)
        }
    }

    // MARK: - Static SQLite Low-Level Wrappers

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func exec(_ handle: OpaquePointer, sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
            if let errMsg { sqlite3_free(errMsg) }
            throw SessionStoreError.sqliteError(operation: sql.prefix(64).description, code: rc, message: message)
        }
    }

    private static func prepare(_ handle: OpaquePointer, sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let prepared = stmt else {
            throw makeSQLiteError(handle, operation: "prepare", code: rc)
        }
        return prepared
    }

    private static func querySingleString(_ handle: OpaquePointer, sql: String) throws -> String {
        let stmt = try prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_ROW else {
            throw makeSQLiteError(handle, operation: sql, code: rc)
        }
        return try columnText(stmt, index: 0)
    }

    private static func queryInt(_ handle: OpaquePointer, sql: String) throws -> Int {
        let stmt = try prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_ROW else {
            throw makeSQLiteError(handle, operation: sql, code: rc)
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private static func bindText(_ handle: OpaquePointer, stmt: OpaquePointer, index: Int32, value: String) throws {
        let rc = sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
        guard rc == SQLITE_OK else {
            throw makeSQLiteError(handle, operation: "bindText", code: rc)
        }
    }

    private static func bindOptionalText(_ handle: OpaquePointer, stmt: OpaquePointer, index: Int32, value: String?) throws {
        if let value {
            try bindText(handle, stmt: stmt, index: index, value: value)
        } else {
            let rc = sqlite3_bind_null(stmt, index)
            guard rc == SQLITE_OK else {
                throw makeSQLiteError(handle, operation: "bindNull", code: rc)
            }
        }
    }

    private static func bindInt64(_ handle: OpaquePointer, stmt: OpaquePointer, index: Int32, value: Int64) throws {
        let rc = sqlite3_bind_int64(stmt, index, value)
        guard rc == SQLITE_OK else {
            throw makeSQLiteError(handle, operation: "bindInt64", code: rc)
        }
    }

    private static func bindDouble(_ handle: OpaquePointer, stmt: OpaquePointer, index: Int32, value: Double) throws {
        let rc = sqlite3_bind_double(stmt, index, value)
        guard rc == SQLITE_OK else {
            throw makeSQLiteError(handle, operation: "bindDouble", code: rc)
        }
    }

    private static func columnText(_ stmt: OpaquePointer, index: Int32) throws -> String {
        guard let cStr = sqlite3_column_text(stmt, index) else {
            throw SessionStoreError.serializationFailure(reason: "Unexpected NULL in non-null TEXT column \(index).")
        }
        return String(cString: cStr)
    }

    private static func columnOptionalText(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let cStr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: cStr)
    }

    private static func makeSQLiteError(_ handle: OpaquePointer, operation: String, code: Int32) -> SessionStoreError {
        let message = String(cString: sqlite3_errmsg(handle))
        return .sqliteError(operation: operation, code: code, message: message)
    }
}
