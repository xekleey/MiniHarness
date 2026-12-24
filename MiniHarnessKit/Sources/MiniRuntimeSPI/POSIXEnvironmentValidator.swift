import Foundation

/// Validation error for POSIX environment variable names and values.
public enum POSIXEnvironmentError: Error, Sendable, Equatable, LocalizedError {
    case invalidName(String)
    case blockedName(String)
    case nulByteInValue(name: String)

    public var errorDescription: String? {
        switch self {
        case .invalidName(let name):
            return "Invalid environment variable name '\(name)'. Use letters, digits, and underscores (starting with a letter or underscore)."
        case .blockedName(let name):
            return "Environment variable '\(name)' is reserved by the runtime and cannot be overridden."
        case .nulByteInValue(let name):
            return "Environment variable '\(name)' contains an invalid NUL byte."
        }
    }
}

/// Shared POSIX environment variable validator used across `MiniRuntimeSPI`, `MiniAgentCore`,
/// `RuntimeMicroterm`, and `RuntimeSSH`.
public enum POSIXEnvironmentValidator {
    /// Dangerous loader / shell-injection environment variable names blocked from user or tool override.
    public static let blockedKeys: Set<String> = [
        "LD_PRELOAD",
        "LD_LIBRARY_PATH",
        "DYLD_INSERT_LIBRARIES",
        "DYLD_LIBRARY_PATH",
        "DYLD_FRAMEWORK_PATH",
        "IFS",
        "ENV",
        "BASH_ENV",
        "SHELLOPTS",
        "BASHOPTS",
    ]

    /// Strict POSIX environment variable identifier (`^[A-Za-z_][A-Za-z0-9_]*$`).
    public static func isValidKey(_ key: String) -> Bool {
        guard let first = key.unicodeScalars.first else { return false }
        let isFirstValid = (first.value >= 65 && first.value <= 90)
            || (first.value >= 97 && first.value <= 122)
            || first == "_"
        guard isFirstValid else { return false }
        return key.unicodeScalars.allSatisfy { s in
            (s.value >= 65 && s.value <= 90)
                || (s.value >= 97 && s.value <= 122)
                || (s.value >= 48 && s.value <= 57)
                || s == "_"
        }
    }

    public static func isBlockedKey(_ key: String) -> Bool {
        blockedKeys.contains(key)
    }

    /// Validates both key and value for safe POSIX process injection.
    public static func validate(name: String, value: String) throws {
        guard isValidKey(name) else {
            throw POSIXEnvironmentError.invalidName(name)
        }
        guard !isBlockedKey(name) else {
            throw POSIXEnvironmentError.blockedName(name)
        }
        guard !value.contains("\0") else {
            throw POSIXEnvironmentError.nulByteInValue(name: name)
        }
    }
}
