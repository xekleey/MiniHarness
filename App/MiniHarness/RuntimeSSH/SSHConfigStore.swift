import CryptoKit
import Foundation
import MiniAgentCore
import MiniRuntimeSPI

// MARK: - OpenSSH Private Key Codec (Pure CryptoKit: Ed25519 + ECDSA P-256/384/521)

public enum SSHKeyCodecError: Error, Sendable, Equatable, LocalizedError {
    case invalidPEMFormat
    case encryptedKeyUnsupported
    case unsupportedKeyType(String)
    case malformedKeyData(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPEMFormat:
            return "Invalid OpenSSH private key format. Expected '-----BEGIN OPENSSH PRIVATE KEY-----'."
        case .encryptedKeyUnsupported:
            return "Passphrase-encrypted private keys are not supported yet. Import an unencrypted Ed25519/ECDSA key or generate a device key directly in MiniHarness."
        case .unsupportedKeyType(let type):
            return "Unsupported SSH key type '\(type)'. Supported key types: ssh-ed25519, ecdsa-sha2-nistp256/384/521."
        case .malformedKeyData(let reason):
            return "Malformed OpenSSH key data: \(reason)"
        }
    }
}

public enum ParsedSSHPrivateKey: Sendable {
    case ed25519(Curve25519.Signing.PrivateKey)
    case p256(P256.Signing.PrivateKey)
    case p384(P384.Signing.PrivateKey)
    case p521(P521.Signing.PrivateKey)
}

public struct SSHInspectedKeyMetadata: Sendable {
    public let parsed: ParsedSSHPrivateKey
    public let keyType: String
    public let publicKeyOpenSSH: String
    public let sha256Fingerprint: String
}

public enum SSHKeyCodec {
    private static let openSSHMagic = Data("openssh-key-v1\0".utf8)

    /// Parses an unencrypted OpenSSH private key PEM and derives its algorithm type,
    /// OpenSSH `authorized_keys` public key line, and `SHA256:` fingerprint in one pass.
    public static func inspectOpenSSHPrivateKey(
        _ rawPEM: String,
        comment: String = "miniharness@ios"
    ) throws -> SSHInspectedKeyMetadata {
        let parsed = try parseOpenSSHPrivateKey(rawPEM)
        let (keyType, pubBlob) = openSSHPublicKeyBlob(for: parsed)
        let publicLine = "\(keyType) \(pubBlob.base64EncodedString()) \(comment)"
        let fingerprint = sha256Fingerprint(publicKeyBlob: pubBlob)
        return SSHInspectedKeyMetadata(
            parsed: parsed,
            keyType: keyType,
            publicKeyOpenSSH: publicLine,
            sha256Fingerprint: fingerprint
        )
    }

    /// Generates a brand-new Ed25519 key pair in standard OpenSSH private key + `.pub` authorized_keys format.
    public static func generateEd25519KeyPair(
        comment: String = "miniharness@ios"
    ) -> (privateKeyOpenSSH: String, publicKeyOpenSSH: String, fingerprintSHA256: String) {
        let privateKey = Curve25519.Signing.PrivateKey()
        let rawPrivate = privateKey.rawRepresentation // 32 bytes
        let rawPublic = privateKey.publicKey.rawRepresentation // 32 bytes

        var pubBlob = Data()
        appendSSHString("ssh-ed25519", to: &pubBlob)
        appendSSHData(rawPublic, to: &pubBlob)

        let checkInt = UInt32.random(in: 0...UInt32.max)
        var privSection = Data()
        appendUInt32(checkInt, to: &privSection)
        appendUInt32(checkInt, to: &privSection)
        appendSSHString("ssh-ed25519", to: &privSection)
        appendSSHData(rawPublic, to: &privSection)
        var combined64 = Data()
        combined64.append(rawPrivate)
        combined64.append(rawPublic)
        appendSSHData(combined64, to: &privSection)
        appendSSHString(comment, to: &privSection)

        // OpenSSH padding: 1, 2, 3, ... up to cipher block size (8 for "none").
        var padByte: UInt8 = 1
        while privSection.count % 8 != 0 {
            privSection.append(padByte)
            padByte &+= 1
        }

        var container = Data()
        container.append(openSSHMagic)
        appendSSHString("none", to: &container) // ciphername
        appendSSHString("none", to: &container) // kdfname
        appendSSHData(Data(), to: &container)   // kdfoptions
        appendUInt32(1, to: &container)         // number of keys
        appendSSHData(pubBlob, to: &container)
        appendSSHData(privSection, to: &container)

        let b64 = container.base64EncodedString()
        let wrapped = stride(from: 0, to: b64.count, by: 70).map { offset -> String in
            let start = b64.index(b64.startIndex, offsetBy: offset)
            let end = b64.index(start, offsetBy: min(70, b64.count - offset))
            return String(b64[start..<end])
        }.joined(separator: "\n")

        let privatePEM = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        \(wrapped)
        -----END OPENSSH PRIVATE KEY-----
        """
        let publicLine = "ssh-ed25519 \(pubBlob.base64EncodedString()) \(comment)"
        let fingerprint = sha256Fingerprint(publicKeyBlob: pubBlob)
        return (privatePEM, publicLine, fingerprint)
    }

    /// Formats a parsed `CryptoKit` private key as an OpenSSH `authorized_keys` public key line.
    public static func openSSHPublicKeyLine(
        for key: ParsedSSHPrivateKey,
        comment: String = "miniharness@ios"
    ) -> String {
        let (keyType, pubBlob) = openSSHPublicKeyBlob(for: key)
        return "\(keyType) \(pubBlob.base64EncodedString()) \(comment)"
    }

    private static func openSSHPublicKeyBlob(for key: ParsedSSHPrivateKey) -> (keyType: String, blob: Data) {
        var pubBlob = Data()
        let keyType: String
        switch key {
        case .ed25519(let priv):
            keyType = "ssh-ed25519"
            appendSSHString(keyType, to: &pubBlob)
            appendSSHData(priv.publicKey.rawRepresentation, to: &pubBlob)
        case .p256(let priv):
            keyType = "ecdsa-sha2-nistp256"
            appendSSHString(keyType, to: &pubBlob)
            appendSSHString("nistp256", to: &pubBlob)
            appendSSHData(priv.publicKey.x963Representation, to: &pubBlob)
        case .p384(let priv):
            keyType = "ecdsa-sha2-nistp384"
            appendSSHString(keyType, to: &pubBlob)
            appendSSHString("nistp384", to: &pubBlob)
            appendSSHData(priv.publicKey.x963Representation, to: &pubBlob)
        case .p521(let priv):
            keyType = "ecdsa-sha2-nistp521"
            appendSSHString(keyType, to: &pubBlob)
            appendSSHString("nistp521", to: &pubBlob)
            appendSSHData(priv.publicKey.x963Representation, to: &pubBlob)
        }
        return (keyType, pubBlob)
    }

    /// Computes OpenSSH-compatible `SHA256:<base64-without-padding>` host/user key fingerprint.
    public static func sha256Fingerprint(publicKeyBlob: Data) -> String {
        let digest = SHA256.hash(data: publicKeyBlob)
        let b64 = Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:\(b64)"
    }

    /// Parses an unencrypted `-----BEGIN OPENSSH PRIVATE KEY-----` block into a native `CryptoKit` signing key.
    public static func parseOpenSSHPrivateKey(_ rawPEM: String) throws -> ParsedSSHPrivateKey {
        let beginMarker = "-----BEGIN OPENSSH PRIVATE KEY-----"
        let endMarker = "-----END OPENSSH PRIVATE KEY-----"
        guard let beginRange = rawPEM.range(of: beginMarker),
              let endRange = rawPEM.range(of: endMarker, range: beginRange.upperBound..<rawPEM.endIndex) else {
            throw SSHKeyCodecError.invalidPEMFormat
        }
        let body = rawPEM[beginRange.upperBound..<endRange.lowerBound]
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
        guard let decoded = Data(base64Encoded: body) else {
            throw SSHKeyCodecError.invalidPEMFormat
        }

        var cursor = ByteCursor(decoded)
        guard let magic = cursor.readBytes(openSSHMagic.count), magic == openSSHMagic else {
            throw SSHKeyCodecError.malformedKeyData("Missing openssh-key-v1 header.")
        }
        let cipherName = try cursor.readSSHString()
        let kdfName = try cursor.readSSHString()
        _ = try cursor.readSSHData() // kdfoptions

        if cipherName != "none" || kdfName != "none" {
            throw SSHKeyCodecError.encryptedKeyUnsupported
        }

        let keyCount = try cursor.readUInt32()
        guard keyCount >= 1 else {
            throw SSHKeyCodecError.malformedKeyData("Key container holds zero keys.")
        }
        _ = try cursor.readSSHData() // public key blob
        let privBlob = try cursor.readSSHData()

        var privCursor = ByteCursor(privBlob)
        let check1 = try privCursor.readUInt32()
        let check2 = try privCursor.readUInt32()
        guard check1 == check2 else {
            throw SSHKeyCodecError.malformedKeyData("Private key check integers do not match.")
        }

        let keyType = try privCursor.readSSHString()
        switch keyType {
        case "ssh-ed25519":
            _ = try privCursor.readSSHData() // pubkey (32 bytes)
            let privAndPub = try privCursor.readSSHData()
            guard privAndPub.count >= 32 else {
                throw SSHKeyCodecError.malformedKeyData("Ed25519 private key length is shorter than 32 bytes.")
            }
            let seed = Data(privAndPub.prefix(32))
            do {
                return .ed25519(try Curve25519.Signing.PrivateKey(rawRepresentation: seed))
            } catch {
                throw SSHKeyCodecError.malformedKeyData(error.localizedDescription)
            }

        case "ecdsa-sha2-nistp256":
            _ = try privCursor.readSSHString() // curve name
            _ = try privCursor.readSSHData()   // Q (uncompressed point)
            let scalar = try normalizeMPInt(privCursor.readSSHData(), expectedByteLength: 32)
            do {
                return .p256(try P256.Signing.PrivateKey(rawRepresentation: scalar))
            } catch {
                throw SSHKeyCodecError.malformedKeyData(error.localizedDescription)
            }

        case "ecdsa-sha2-nistp384":
            _ = try privCursor.readSSHString()
            _ = try privCursor.readSSHData()
            let scalar = try normalizeMPInt(privCursor.readSSHData(), expectedByteLength: 48)
            do {
                return .p384(try P384.Signing.PrivateKey(rawRepresentation: scalar))
            } catch {
                throw SSHKeyCodecError.malformedKeyData(error.localizedDescription)
            }

        case "ecdsa-sha2-nistp521":
            _ = try privCursor.readSSHString()
            _ = try privCursor.readSSHData()
            let scalar = try normalizeMPInt(privCursor.readSSHData(), expectedByteLength: 66)
            do {
                return .p521(try P521.Signing.PrivateKey(rawRepresentation: scalar))
            } catch {
                throw SSHKeyCodecError.malformedKeyData(error.localizedDescription)
            }

        default:
            throw SSHKeyCodecError.unsupportedKeyType(keyType)
        }
    }

    private static func normalizeMPInt(_ raw: Data, expectedByteLength: Int) throws -> Data {
        var bytes = Array(raw)
        while bytes.count > expectedByteLength && bytes.first == 0 {
            bytes.removeFirst()
        }
        guard bytes.count <= expectedByteLength else {
            throw SSHKeyCodecError.malformedKeyData("ECDSA scalar exceeds \(expectedByteLength) bytes.")
        }
        if bytes.count < expectedByteLength {
            bytes = Array(repeating: 0, count: expectedByteLength - bytes.count) + bytes
        }
        return Data(bytes)
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private static func appendSSHData(_ bytes: Data, to data: inout Data) {
        appendUInt32(UInt32(bytes.count), to: &data)
        data.append(bytes)
    }

    private static func appendSSHString(_ text: String, to data: inout Data) {
        appendSSHData(Data(text.utf8), to: &data)
    }

    private struct ByteCursor {
        private let data: Data
        private var offset: Int = 0

        init(_ data: Data) { self.data = data }

        mutating func readBytes(_ count: Int) -> Data? {
            guard count >= 0, offset + count <= data.count else { return nil }
            let slice = data.subdata(in: offset..<(offset + count))
            offset += count
            return slice
        }

        mutating func readUInt32() throws -> UInt32 {
            guard let bytes = readBytes(4) else {
                throw SSHKeyCodecError.malformedKeyData("Unexpected EOF reading uint32.")
            }
            return bytes.withUnsafeBytes { raw in
                UInt32(bigEndian: raw.loadUnaligned(as: UInt32.self))
            }
        }

        mutating func readSSHData() throws -> Data {
            let length = Int(try readUInt32())
            guard let bytes = readBytes(length) else {
                throw SSHKeyCodecError.malformedKeyData("Unexpected EOF reading SSH length-prefixed data.")
            }
            return bytes
        }

        mutating func readSSHString() throws -> String {
            let bytes = try readSSHData()
            guard let str = String(data: bytes, encoding: .utf8) else {
                throw SSHKeyCodecError.malformedKeyData("SSH string is not valid UTF-8.")
            }
            return str
        }
    }
}

// MARK: - Single-File Atomic SSHConfigStore

public enum SSHConfigStoreError: Error, Sendable, Equatable, LocalizedError {
    case emptyKeyName
    case referencedKeyNotFound(SSHKeyID)
    case keyInUse(hostNames: [String])
    case hostNotFound(SSHHostID)

    public var errorDescription: String? {
        switch self {
        case .emptyKeyName:
            return String(localized: "Enter a name for this SSH key.")
        case .referencedKeyNotFound:
            return String(localized: "The selected SSH key was not found in your global SSH key library.")
        case .keyInUse(let hostNames):
            let list = hostNames.joined(separator: ", ")
            return String(localized: "This SSH key is still used by \(list). Switch those hosts to another key or password first.")
        case .hostNotFound:
            return String(localized: "The target SSH host is no longer configured.")
        }
    }
}

/// Single-source-of-truth persistent store for global SSH keys, SSH host profiles (with embedded TOFU fingerprints),
/// and SSH workspace bindings (`<base>/Config/ssh_config.json`), backed by `SecretVault` for credentials.
actor SSHConfigStore {
    let storageURL: URL
    let secretVault: any SecretVault
    let redactor: Redactor

    private nonisolated let broadcaster: StateBroadcaster<SSHConfigSnapshot>
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(
        storageURL: URL,
        secretVault: any SecretVault,
        redactor: Redactor
    ) throws {
        self.storageURL = storageURL.standardizedFileURL
        self.secretVault = secretVault
        self.redactor = redactor

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec

        let initial: SSHConfigSnapshot
        if FileManager.default.fileExists(atPath: self.storageURL.path) {
            let data = try Data(contentsOf: self.storageURL)
            initial = try dec.decode(SSHConfigSnapshot.self, from: data)
        } else {
            initial = SSHConfigSnapshot()
        }
        self.broadcaster = StateBroadcaster(initialState: initial)
    }

    nonisolated var currentSnapshot: SSHConfigSnapshot {
        broadcaster.currentState
    }

    nonisolated func subscribe() -> AsyncStream<SSHConfigSnapshot> {
        broadcaster.subscribe()
    }

    nonisolated func host(id: SSHHostID) -> SSHHostProfile? {
        broadcaster.currentState.host(for: id)
    }

    nonisolated func key(id: SSHKeyID) -> SSHKeyProfile? {
        broadcaster.currentState.key(for: id)
    }

    nonisolated func hostsUsingKey(id: SSHKeyID) -> [SSHHostProfile] {
        broadcaster.currentState.hosts(usingKey: id)
    }

    nonisolated func acpAgents(for hostID: SSHHostID) -> [ACPAgentProfile] {
        broadcaster.currentState.acpAgents(for: hostID)
    }

    nonisolated func acpAgent(id: UUID, on hostID: SSHHostID) -> ACPAgentProfile? {
        broadcaster.currentState.acpAgent(id: id, on: hostID)
    }

    nonisolated func acpAgent(id: UUID) -> ACPAgentProfile? {
        broadcaster.currentState.acpAgent(id: id)?.agent
    }

    /// Registers all persisted global SSH keys, host passwords, and host-scoped ACP secret env keys into `Redactor`.
    func syncRedactorFromVault() async {
        let current = broadcaster.currentState
        for key in current.keys {
            if let pem = try? await secretVault.secret(forKey: key.secretKey), !pem.isEmpty {
                redactor.registerSecret(pem)
            }
        }
        var acpVaultKeys = Set<String>()
        for host in current.hosts {
            if let passwordKey = host.authMethod.passwordSecretKey,
               let secret = try? await secretVault.secret(forKey: passwordKey),
               !secret.isEmpty {
                redactor.registerSecret(secret)
            }
            for agent in host.acpAgents {
                for envKey in agent.secretEnvKeys {
                    acpVaultKeys.insert(SecretVaultNamespace.sshACPVaultKey(profileID: agent.id, name: envKey))
                }
            }
        }
        for vaultKey in acpVaultKeys {
            if let value = try? await secretVault.secret(forKey: vaultKey), !value.isEmpty {
                redactor.registerSecret(value)
            }
        }
    }

    func snapshot() -> SSHConfigSnapshot {
        broadcaster.currentState
    }

    // MARK: - Global SSH Key CRUD

    @discardableResult
    func createGeneratedEd25519Key(
        displayName: String,
        comment: String = "miniharness@ios"
    ) async throws -> SSHKeyProfile {
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw SSHConfigStoreError.emptyKeyName
        }

        let generated = SSHKeyCodec.generateEd25519KeyPair(comment: comment)
        let keyID = SSHKeyID()
        let profile = SSHKeyProfile(
            id: keyID,
            displayName: trimmedName,
            keyType: "ssh-ed25519",
            publicKeyOpenSSH: generated.publicKeyOpenSSH,
            sha256Fingerprint: generated.fingerprintSHA256,
            secretKey: SSHKeyProfile.defaultSecretKey(for: keyID)
        )

        try await secretVault.setSecret(generated.privateKeyOpenSSH, forKey: profile.secretKey)
        redactor.registerSecret(generated.privateKeyOpenSSH)

        var state = broadcaster.currentState
        state.keys.append(profile)
        do {
            try persist(state)
        } catch {
            try? await secretVault.deleteSecret(forKey: profile.secretKey)
            redactor.unregisterSecret(generated.privateKeyOpenSSH)
            throw error
        }
        return profile
    }

    @discardableResult
    func importPrivateKey(
        displayName: String,
        privateKeyPEM: String,
        comment: String = "miniharness@ios"
    ) async throws -> SSHKeyProfile {
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw SSHConfigStoreError.emptyKeyName
        }

        let trimmedPEM = privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines)
        let inspected = try SSHKeyCodec.inspectOpenSSHPrivateKey(trimmedPEM, comment: comment)

        let keyID = SSHKeyID()
        let profile = SSHKeyProfile(
            id: keyID,
            displayName: trimmedName,
            keyType: inspected.keyType,
            publicKeyOpenSSH: inspected.publicKeyOpenSSH,
            sha256Fingerprint: inspected.sha256Fingerprint,
            secretKey: SSHKeyProfile.defaultSecretKey(for: keyID)
        )

        try await secretVault.setSecret(trimmedPEM, forKey: profile.secretKey)
        redactor.registerSecret(trimmedPEM)

        var state = broadcaster.currentState
        state.keys.append(profile)
        do {
            try persist(state)
        } catch {
            try? await secretVault.deleteSecret(forKey: profile.secretKey)
            redactor.unregisterSecret(trimmedPEM)
            throw error
        }
        return profile
    }

    @discardableResult
    func updateKey(
        id: SSHKeyID,
        displayName: String,
        replacementPrivateKeyPEM: String? = nil,
        comment: String = "miniharness@ios"
    ) async throws -> SSHKeyProfile {
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw SSHConfigStoreError.emptyKeyName
        }
        guard let existing = broadcaster.currentState.key(for: id) else {
            throw SSHConfigStoreError.referencedKeyNotFound(id)
        }

        let cleanedReplacement = replacementPrivateKeyPEM?.trimmingCharacters(in: .whitespacesAndNewlines)
        let inspectedReplacement: SSHInspectedKeyMetadata? = if let cleanedReplacement, !cleanedReplacement.isEmpty {
            try SSHKeyCodec.inspectOpenSSHPrivateKey(cleanedReplacement, comment: comment)
        } else {
            nil
        }

        let previousPEM: String? = if inspectedReplacement != nil {
            try? await secretVault.secret(forKey: existing.secretKey)
        } else {
            nil
        }

        if let cleanedReplacement, !cleanedReplacement.isEmpty, inspectedReplacement != nil {
            try await secretVault.setSecret(cleanedReplacement, forKey: existing.secretKey)
            redactor.registerSecret(cleanedReplacement)
        }

        var state = broadcaster.currentState
        guard let idx = state.keys.firstIndex(where: { $0.id == id }) else {
            throw SSHConfigStoreError.referencedKeyNotFound(id)
        }
        state.keys[idx].displayName = trimmedName
        if let meta = inspectedReplacement {
            state.keys[idx].keyType = meta.keyType
            state.keys[idx].publicKeyOpenSSH = meta.publicKeyOpenSSH
            state.keys[idx].sha256Fingerprint = meta.sha256Fingerprint
        }
        let updated = state.keys[idx]

        do {
            try persist(state)
        } catch {
            if let prev = previousPEM, !prev.isEmpty {
                try? await secretVault.setSecret(prev, forKey: existing.secretKey)
            }
            if let cleanedReplacement, !cleanedReplacement.isEmpty, cleanedReplacement != previousPEM {
                redactor.unregisterSecret(cleanedReplacement)
            }
            throw error
        }

        if let prev = previousPEM, !prev.isEmpty, prev != cleanedReplacement {
            redactor.unregisterSecret(prev)
        }
        return updated
    }

    func deleteKey(id: SSHKeyID) async throws {
        let current = broadcaster.currentState
        let referencingHosts = current.hosts(usingKey: id)
        if !referencingHosts.isEmpty {
            throw SSHConfigStoreError.keyInUse(hostNames: referencingHosts.map(\.displayName))
        }
        guard let existing = current.key(for: id) else { return }

        let existingPEM = try? await secretVault.secret(forKey: existing.secretKey)

        // Re-check latest state after await to prevent concurrent host binding race.
        var state = broadcaster.currentState
        let latestReferencing = state.hosts(usingKey: id)
        if !latestReferencing.isEmpty {
            throw SSHConfigStoreError.keyInUse(hostNames: latestReferencing.map(\.displayName))
        }
        state.keys.removeAll { $0.id == id }
        try persist(state)

        try? await secretVault.deleteSecret(forKey: existing.secretKey)
        if let existingPEM, !existingPEM.isEmpty {
            redactor.unregisterSecret(existingPEM)
        }
    }

    // MARK: - Host CRUD

    @discardableResult
    func upsertHost(
        _ incoming: SSHHostProfile,
        secretValue: String? = nil
    ) async throws -> SSHHostProfile {
        var profile = incoming

        // 1. Validate key reference BEFORE mutating Keychain or state.
        if case .keyReference(let keyID) = profile.authMethod {
            guard broadcaster.currentState.key(for: keyID) != nil else {
                throw SSHConfigStoreError.referencedKeyNotFound(keyID)
            }
        }

        // Capture old per-host password key/value (never touch global SSH keys here).
        let preExisting = broadcaster.currentState.host(for: profile.id)
        let oldPasswordKeyToDelete: String? = {
            guard let oldPasswordKey = preExisting?.authMethod.passwordSecretKey else {
                return nil
            }
            if profile.authMethod.passwordSecretKey == oldPasswordKey {
                return nil
            }
            return oldPasswordKey
        }()

        let previousPasswordValue: String?
        if let oldKey = oldPasswordKeyToDelete {
            previousPasswordValue = try? await secretVault.secret(forKey: oldKey)
        } else if let newPasswordKey = profile.authMethod.passwordSecretKey,
                  let secretValue, !secretValue.isEmpty {
            previousPasswordValue = try? await secretVault.secret(forKey: newPasswordKey)
        } else {
            previousPasswordValue = nil
        }

        // 2. Write new password credential first so failures never destroy an existing working credential.
        if let newPasswordKey = profile.authMethod.passwordSecretKey,
           let secretValue, !secretValue.isEmpty {
            try await secretVault.setSecret(secretValue, forKey: newPasswordKey)
            redactor.registerSecret(secretValue)
        }

        // 3. Re-read latest state AFTER awaits to eliminate actor-reentrancy lost updates.
        var state = broadcaster.currentState
        if case .keyReference(let keyID) = profile.authMethod, state.key(for: keyID) == nil {
            throw SSHConfigStoreError.referencedKeyNotFound(keyID)
        }
        if let existingIndex = state.hosts.firstIndex(where: { $0.id == profile.id }) {
            let existing = state.hosts[existingIndex]
            if existing.hostname.lowercased() != profile.hostname.lowercased() || existing.port != profile.port {
                if profile.trustedHostKey == existing.trustedHostKey {
                    profile.trustedHostKey = nil
                }
            } else if profile.trustedHostKey == nil {
                profile.trustedHostKey = existing.trustedHostKey
            }
            if profile.acpAgents.isEmpty && !existing.acpAgents.isEmpty {
                profile.acpAgents = existing.acpAgents
            }
            state.hosts[existingIndex] = profile
        } else {
            state.hosts.append(profile)
        }

        try persist(state)

        // 4. Clean up superseded password credential after disk persistence succeeds.
        if let oldKey = oldPasswordKeyToDelete {
            try? await secretVault.deleteSecret(forKey: oldKey)
        }
        if let prev = previousPasswordValue, !prev.isEmpty, prev != secretValue {
            redactor.unregisterSecret(prev)
        }
        return profile
    }

    func deleteHost(id: SSHHostID) async throws {
        // Only delete per-host password & host-scoped ACP secrets; NEVER delete a shared global SSHKeyProfile.
        let existingHost = broadcaster.currentState.host(for: id)
        let existingPasswordKey = existingHost?.authMethod.passwordSecretKey
        let existingPasswordValue: String? = if let existingPasswordKey {
            try? await secretVault.secret(forKey: existingPasswordKey)
        } else {
            nil
        }
        let existingACPVaultKeys: [String] = (existingHost?.acpAgents ?? []).flatMap { agent in
            agent.secretEnvKeys.map { SecretVaultNamespace.sshACPVaultKey(profileID: agent.id, name: $0) }
        }

        // Re-read latest state after await to prevent lost updates.
        var state = broadcaster.currentState
        state.hosts.removeAll { $0.id == id }
        state.workspaces.removeAll { $0.hostID == id }
        try persist(state)

        if let existingPasswordKey {
            try? await secretVault.deleteSecret(forKey: existingPasswordKey)
        }
        if let existingPasswordValue, !existingPasswordValue.isEmpty {
            redactor.unregisterSecret(existingPasswordValue)
        }
        for vaultKey in existingACPVaultKeys {
            if let val = try? await secretVault.secret(forKey: vaultKey), !val.isEmpty {
                redactor.unregisterSecret(val)
            }
            try? await secretVault.deleteSecret(forKey: vaultKey)
        }
    }

    func recordTrustedHostKey(
        _ key: SSHTrustedHostKey,
        for hostID: SSHHostID,
        expectedHostname: String? = nil,
        expectedPort: UInt16? = nil
    ) throws {
        var state = broadcaster.currentState
        guard let idx = state.hosts.firstIndex(where: { $0.id == hostID }) else { return }
        if let expectedHostname, state.hosts[idx].hostname.lowercased() != expectedHostname.lowercased() {
            return
        }
        if let expectedPort, state.hosts[idx].port != expectedPort {
            return
        }
        state.hosts[idx].trustedHostKey = key
        try persist(state)
    }

    func clearTrustedHostKey(for hostID: SSHHostID) throws {
        var state = broadcaster.currentState
        guard let idx = state.hosts.firstIndex(where: { $0.id == hostID }) else { return }
        state.hosts[idx].trustedHostKey = nil
        try persist(state)
    }

    func hasCredential(for host: SSHHostProfile) async -> Bool {
        if host.authMethod.isTailscaleSSH {
            return true
        }
        guard let value = try? await readCredential(for: host) else {
            return false
        }
        return !value.isEmpty
    }

    func readCredential(for host: SSHHostProfile) async throws -> String? {
        switch host.authMethod {
        case .password(let secretKey):
            return try await secretVault.secret(forKey: secretKey)
        case .keyReference(let keyID):
            guard let key = broadcaster.currentState.key(for: keyID) else {
                return nil
            }
            return try await secretVault.secret(forKey: key.secretKey)
        case .tailscaleSSH:
            return nil
        }
    }

    // MARK: - Host-Scoped ACP Agent CRUD

    @discardableResult
    func upsertACPAgent(
        _ profile: ACPAgentProfile,
        for hostID: SSHHostID
    ) throws -> ACPAgentProfile {
        let trimmedName = profile.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedCommand = profile.command
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !trimmedName.isEmpty, !cleanedCommand.isEmpty else {
            throw ACPError.invalidCommand("ACP agent display name and command must not be empty.")
        }

        var normalized = profile
        normalized.displayName = trimmedName
        normalized.command = cleanedCommand

        var state = broadcaster.currentState
        guard let hostIdx = state.hosts.firstIndex(where: { $0.id == hostID }) else {
            throw SSHConfigStoreError.hostNotFound(hostID)
        }

        if let existingIdx = state.hosts[hostIdx].acpAgents.firstIndex(where: { $0.id == normalized.id }) {
            state.hosts[hostIdx].acpAgents[existingIdx] = normalized
        } else {
            state.hosts[hostIdx].acpAgents.append(normalized)
        }
        try persist(state)
        return normalized
    }

    func deleteACPAgent(id: UUID, from hostID: SSHHostID) throws {
        var state = broadcaster.currentState
        guard let hostIdx = state.hosts.firstIndex(where: { $0.id == hostID }) else {
            throw SSHConfigStoreError.hostNotFound(hostID)
        }
        let removedAgent = state.hosts[hostIdx].acpAgents.first { $0.id == id }
        state.hosts[hostIdx].acpAgents.removeAll { $0.id == id }
        let removedDriverID = AgentDriverID.acp(profileID: id)
        for idx in state.workspaces.indices where state.workspaces[idx].hostID == hostID {
            if state.workspaces[idx].defaultDriverID == removedDriverID {
                state.workspaces[idx].defaultDriverID = .builtIn
                state.workspaces[idx].modifiedAt = Date()
            }
        }
        try persist(state)
        if let removedAgent, !removedAgent.secretEnvKeys.isEmpty {
            let vaultKeys = removedAgent.secretEnvKeys.map {
                SecretVaultNamespace.sshACPVaultKey(profileID: removedAgent.id, name: $0)
            }
            let vault = secretVault
            let diagRedactor = redactor
            Task {
                for vaultKey in vaultKeys {
                    if let val = try? await vault.secret(forKey: vaultKey), !val.isEmpty {
                        diagRedactor.unregisterSecret(val)
                    }
                    try? await vault.deleteSecret(forKey: vaultKey)
                }
            }
        }
    }

    // MARK: - SSH Workspace CRUD

    @discardableResult
    func upsertWorkspace(_ entry: SSHWorkspaceEntry) throws -> SSHWorkspaceEntry {
        var state = broadcaster.currentState
        var updated = entry
        updated.modifiedAt = Date()
        if let idx = state.workspaces.firstIndex(where: { $0.id == updated.id }) {
            state.workspaces[idx] = updated
        } else {
            state.workspaces.append(updated)
        }
        try persist(state)
        return updated
    }

    func deleteWorkspace(id: UUID) throws {
        var state = broadcaster.currentState
        state.workspaces.removeAll { $0.id == id }
        try persist(state)
    }

    // MARK: - Persistence

    private func persist(_ snapshot: SSHConfigSnapshot) throws {
        let data = try encoder.encode(snapshot)
        try AtomicFileWriter.write(data, to: storageURL, createIntermediateDirectories: true)
        broadcaster.send(snapshot)
    }
}
