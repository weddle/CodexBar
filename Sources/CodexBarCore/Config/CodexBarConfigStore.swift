import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if os(macOS) || os(Linux)
import Darwin
#endif

public struct CodexBarConfigRevision: Sendable, Equatable, Hashable {
    fileprivate let rawValue: String
}

public struct CodexBarCredentialNamespace: Sendable, Hashable {
    fileprivate let rawValue: String
}

public struct CodexBarConfigSnapshot: Sendable {
    public let config: CodexBarConfig
    public let encodedData: Data
    public let revision: CodexBarConfigRevision

    fileprivate init(config: CodexBarConfig, encodedData: Data, revision: CodexBarConfigRevision) {
        self.config = config
        self.encodedData = encodedData
        self.revision = revision
    }
}

public enum CodexBarConfigMutationResult<Value: Sendable>: Sendable {
    case durable(snapshot: CodexBarConfigSnapshot, value: Value)
    case stale
}

public enum CodexBarConfigStoreError: LocalizedError {
    case invalidURL
    case decodeFailed(String)
    case encodeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            "Invalid CodexBar config path."
        case let .decodeFailed(details):
            "Failed to decode CodexBar config: \(details)"
        case let .encodeFailed(details):
            "Failed to encode CodexBar config: \(details)"
        }
    }
}

public struct CodexBarConfigStore: @unchecked Sendable {
    public static let pathEnvironmentKey = "CODEXBAR_CONFIG"
    public static let xdgConfigHomeEnvironmentKey = "XDG_CONFIG_HOME"

    public let fileURL: URL
    private let fileManager: FileManager

    public init(fileURL: URL = Self.defaultURL(), fileManager: FileManager = .default) {
        self.fileURL = fileURL
        self.fileManager = fileManager
    }

    public func load() throws -> CodexBarConfig? {
        guard self.fileManager.fileExists(atPath: self.fileURL.path) else { return nil }
        let data = try Data(contentsOf: self.fileURL)
        let decoder = JSONDecoder()
        do {
            let decoded = try decoder.decode(CodexBarConfig.self, from: data)
            return decoded.normalized()
        } catch {
            throw CodexBarConfigStoreError.decodeFailed(error.localizedDescription)
        }
    }

    public func loadOrCreateDefault() throws -> CodexBarConfig {
        if let existing = try self.load() {
            return existing
        }
        let config = CodexBarConfig.makeDefault()
        try self.save(config)
        return config
    }

    public var credentialNamespace: CodexBarCredentialNamespace {
        let canonical = self.fileURL.standardizedFileURL.path
        return CodexBarCredentialNamespace(rawValue: Self.sha256Hex(
            "codexbar:credential-namespace:v1\0" + canonical))
    }

    public func snapshotForMutation() throws -> CodexBarConfigSnapshot {
        try self.withFileLock {
            try self.snapshotUnlocked()
        }
    }

    public func mutateLatest<Value: Sendable>(
        _ mutate: (inout CodexBarConfig) throws -> Value) throws -> CodexBarConfigMutationResult<Value>
    {
        try self.withFileLock {
            var config = try self.load() ?? CodexBarConfig.makeDefault()
            let value = try mutate(&config)
            let data = try self.encodedData(for: config)
            try self.saveEncodedData(data)
            return .durable(
                snapshot: self.snapshot(config: config, encodedData: data),
                value: value)
        }
    }

    public func mutateIfCurrent<Value: Sendable>(
        expected: CodexBarConfigRevision,
        _ mutate: (inout CodexBarConfig) throws -> Value) throws -> CodexBarConfigMutationResult<Value>
    {
        try self.withFileLock {
            guard let current = try self.load(), try self.snapshotUnlocked().revision == expected else {
                return .stale
            }
            var config = current
            let value = try mutate(&config)
            let data = try self.encodedData(for: config)
            try self.saveEncodedData(data)
            return .durable(
                snapshot: self.snapshot(config: config, encodedData: data),
                value: value)
        }
    }

    private func snapshotUnlocked() throws -> CodexBarConfigSnapshot {
        guard let config = try self.load() else {
            let config = CodexBarConfig.makeDefault()
            let data = try self.encodedData(for: config)
            return self.snapshot(config: config, encodedData: data)
        }
        let data = try Data(contentsOf: self.fileURL)
        return self.snapshot(config: config, encodedData: data)
    }

    private func snapshot(config: CodexBarConfig, encodedData: Data) -> CodexBarConfigSnapshot {
        CodexBarConfigSnapshot(
            config: config,
            encodedData: encodedData,
            revision: CodexBarConfigRevision(rawValue: Self.sha256Hex(
                Data("codexbar:config-revision:v1\0present\0".utf8) + encodedData)))
    }

    private func withFileLock<Value>(_ body: () throws -> Value) throws -> Value {
        let lockURL = self.fileURL.appendingPathExtension("lock")
        let directory = lockURL.deletingLastPathComponent()
        try self.fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        if !self.fileManager.fileExists(atPath: lockURL.path) {
            self.fileManager.createFile(atPath: lockURL.path, contents: nil)
        }
        let handle = try FileHandle(forUpdating: lockURL)
        defer { try? handle.close() }
        #if os(macOS) || os(Linux)
        guard flock(handle.fileDescriptor, LOCK_EX) == 0 else {
            throw CodexBarConfigStoreError.invalidURL
        }
        defer { _ = flock(handle.fileDescriptor, LOCK_UN) }
        #endif
        return try body()
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256Hex(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func save(_ config: CodexBarConfig) throws {
        let data = try self.encodedData(for: config)
        try self.saveEncodedData(data)
    }

    public func encodedData(for config: CodexBarConfig) throws -> Data {
        let normalized = config.normalized()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            return try encoder.encode(normalized)
        } catch {
            throw CodexBarConfigStoreError.encodeFailed(error.localizedDescription)
        }
    }

    public func saveEncodedData(_ data: Data) throws {
        let directory = self.fileURL.deletingLastPathComponent()
        if !self.fileManager.fileExists(atPath: directory.path) {
            try self.fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try data.write(to: self.fileURL, options: [.atomic])
        try self.applySecurePermissionsIfNeeded()
    }

    public func deleteIfPresent() throws {
        guard self.fileManager.fileExists(atPath: self.fileURL.path) else { return }
        try self.fileManager.removeItem(at: self.fileURL)
    }

    public static func defaultURL(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default) -> URL
    {
        if let override = environment[pathEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty
        {
            let expanded = (override as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded)
        }

        if let xdgConfigHome = environment[xdgConfigHomeEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !xdgConfigHome.isEmpty
        {
            let expanded = (xdgConfigHome as NSString).expandingTildeInPath
            if (expanded as NSString).isAbsolutePath {
                return URL(fileURLWithPath: expanded, isDirectory: true)
                    .appendingPathComponent("codexbar", isDirectory: true)
                    .appendingPathComponent("config.json")
            }
        }

        let xdgDefault = home
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("codexbar", isDirectory: true)
            .appendingPathComponent("config.json")
        if fileManager.fileExists(atPath: xdgDefault.path) {
            return xdgDefault
        }

        let legacy = home
            .appendingPathComponent(".codexbar", isDirectory: true)
            .appendingPathComponent("config.json")
        if fileManager.fileExists(atPath: legacy.path) {
            return legacy
        }

        return xdgDefault
    }

    private func applySecurePermissionsIfNeeded() throws {
        #if os(macOS) || os(Linux)
        try self.fileManager.setAttributes([
            .posixPermissions: NSNumber(value: Int16(0o600)),
        ], ofItemAtPath: self.fileURL.path)
        #endif
    }
}
