import CoreGraphics
import CryptoKit
import Foundation

/// The displays that could show something right now: every external display plugged in (on or
/// off), plus the built-in display while the lid is open. What's on and off is remembered per setup.
public struct Setup: Hashable, Sendable, CustomStringConvertible {
    public var keys: Set<DisplayKey>

    public init(_ keys: Set<DisplayKey>) { self.keys = keys }

    public init(of displays: [Display]) {
        keys = Set(displays.filter(\.isConnected).map(\.key))
    }

    /// The displays in the setup, built-in first, then by name.
    public static func ordered(_ displays: [Display]) -> [Display] {
        displays.filter(\.isConnected)
            .sorted { ($0.isBuiltin ? 0 : 1, $0.name, $0.id) < ($1.isBuiltin ? 0 : 1, $1.name, $1.id) }
    }

    /// "Built-in Display + Studio Display XDR", or "no displays".
    public static func name(of displays: [Display]) -> String {
        let names = ordered(displays).map(\.name)
        return names.isEmpty ? "no displays" : names.joined(separator: " + ")
    }

    public var description: String {
        keys.map(\.description).sorted().joined(separator: " + ")
    }
}

extension DisplayKey {
    /// How config.json refers to a display: the first 12 hex digits of the SHA-256 of
    /// vendor:model:serial. The same display gets the same hash on every Mac, so a config shared
    /// between Macs still matches. It keeps serial numbers out of a file that may be committed, but
    /// isn't real privacy: a serial is only 32 bits, so the hash can be brute-forced.
    public var hashed: String {
        SHA256.hash(data: Data("\(vendor):\(model):\(serial)".utf8))
            .prefix(6).map { String(format: "%02x", $0) }.joined()
    }
}

/// A display in a remembered setup, as written to config.json.
public struct SavedDisplay: Codable, Hashable, Sendable {
    /// `DisplayKey.hashed`.
    public var key: String
    /// Just for reading the file; matching goes by `key`.
    public var name: String
    public var on: Bool
}

public struct SavedSetup: Codable, Sendable {
    /// Every display in the setup, built-in first.
    public var displays: [SavedDisplay]

    public var keys: Set<String> { Set(displays.map(\.key)) }

    /// "Built-in Display + Studio Display XDR".
    public var name: String { displays.map(\.name).joined(separator: " + ") }

    public func matches(_ setup: Setup) -> Bool {
        keys == Set(setup.keys.map(\.hashed))
    }
}

/// Which displays are on, per setup: the contents of config.json. A setup that isn't here has
/// everything on.
public struct Memory: Codable, Sendable {
    public var setups: [SavedSetup] = []

    public init() {}

    public func saved(_ setup: Setup) -> SavedSetup? {
        setups.first { $0.matches(setup) }
    }

    public func off(in setup: Setup) -> Set<DisplayKey> {
        guard let saved = saved(setup) else { return [] }
        let off = Set(saved.displays.filter { !$0.on }.map(\.key))
        return setup.keys.filter { off.contains($0.hashed) }
    }

    /// Remembers which of `displays` (the current setup) to keep off. Keeping none off forgets the
    /// setup, since everything on is what an unknown setup gets anyway.
    public mutating func setOff(_ off: Set<DisplayKey>, in displays: [Display]) {
        let available = displays.filter(\.isConnected)
        forget(Setup(of: available))
        guard !off.isDisjoint(with: available.map(\.key)) else { return }
        setups.append(SavedSetup(displays: available
            .sorted { ($0.isBuiltin ? 0 : 1, $0.name, $0.key.hashed) < ($1.isBuiltin ? 0 : 1, $1.name, $1.key.hashed) }
            .map { SavedDisplay(key: $0.key.hashed, name: $0.name, on: !off.contains($0.key)) }
        ))
        // A stable order, so a committed config only changes where something did.
        setups.sort { ($0.name, $0.keys.sorted().joined()) < ($1.name, $1.keys.sorted().joined()) }
    }

    public mutating func forget(_ setup: Setup) {
        setups.removeAll { $0.matches(setup) }
    }

    /// Stops every setup keeping `key` off.
    public mutating func keepOn(_ key: DisplayKey) {
        let hashed = key.hashed
        for index in setups.indices {
            for display in setups[index].displays.indices where setups[index].displays[display].key == hashed {
                setups[index].displays[display].on = true
            }
        }
        setups.removeAll { $0.displays.allSatisfy(\.on) }
    }
}

public enum MemoryError: Error, CustomStringConvertible {
    case unreadable(URL, Error)

    public var description: String {
        switch self {
        case .unreadable(let url, let error):
            "\(url.path) can't be read (\(Self.explain(error))); fix it or delete it"
        }
    }

    /// One line a person editing the file can act on, rather than DecodingError's dump.
    private static func explain(_ error: Error) -> String {
        func path(_ context: DecodingError.Context) -> String {
            let path = context.codingPath.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
            return path.isEmpty ? "" : " at \(path)"
        }
        switch error {
        case DecodingError.dataCorrupted(let context):
            let underlying = (context.underlyingError as NSError?)?.userInfo[NSDebugDescriptionErrorKey] as? String
            return (underlying ?? context.debugDescription) + path(context)
        case DecodingError.keyNotFound(let key, let context):
            return "missing \"\(key.stringValue)\"\(path(context))"
        case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context):
            return context.debugDescription + path(context)
        default:
            return error.localizedDescription
        }
    }
}

/// config.json, in $XDG_CONFIG_HOME/dispctl (~/.config/dispctl by default), so it can be committed
/// with the rest of a dotfiles repo. The CLI writes it; the watchdog reads it every check, so hand
/// edits apply straight away.
public struct MemoryStore: Sendable {
    public let url: URL

    public init(url: URL) { self.url = url }

    public static let standard = MemoryStore(url: configDirectory.appending(components: "dispctl", "config.json"))

    /// $XDG_CONFIG_HOME, or ~/.config.
    public static var configDirectory: URL {
        if let path = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(component: ".config", directoryHint: .isDirectory)
    }

    /// A missing file means nothing is remembered. A file that can't be parsed is an error, so
    /// nothing overwrites it.
    public func read() throws -> Memory {
        guard let data = try? Data(contentsOf: url) else { return Memory() }
        do {
            return try JSONDecoder().decode(Memory.self, from: data)
        } catch {
            throw MemoryError.unreadable(url, error)
        }
    }

    /// For the watchdog: anything unreadable counts as nothing remembered, which is the safe
    /// default (every display on).
    public func load() -> Memory {
        (try? read()) ?? Memory()
    }

    public func update(_ change: (inout Memory) -> Void) throws {
        var memory = try read()
        change(&memory)
        try write(memory)
    }

    /// Replaces the file outright, readable or not.
    public func write(_ memory: Memory) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(memory) + Data("\n".utf8)
        // An atomic write renames a new file into place, which would replace a symlink (as dotfiles
        // managers make) with a plain file. Write where the link points instead.
        let target = url.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: target, options: .atomic)
    }
}

/// The display IDs last seen, so the watchdog can switch a display back on while WindowServer isn't
/// listing it (see `Displays.current(known:)`), even right after it restarts. That's machine
/// state, so it lives in Application Support rather than in config.json.
public struct KnownDisplaysStore: Sendable {
    public let url: URL

    public init(url: URL) { self.url = url }

    public static let standard = KnownDisplaysStore(url: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(components: "dispctl", "known-displays.json"))

    private struct Entry: Codable {
        var key: DisplayKey
        var id: CGDirectDisplayID
        var name: String
        var builtin: Bool
    }

    public func load() -> [Display] {
        guard let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return entries.map {
            Display(id: $0.id, key: $0.key, name: $0.name, isBuiltin: $0.builtin, isActive: false, isConnected: false)
        }
    }

    public func save(_ displays: [Display]) throws {
        let entries = displays
            .filter { $0.id != 0 }
            .map { Entry(key: $0.key, id: $0.id, name: $0.name, builtin: $0.isBuiltin) }
            .sorted { $0.id < $1.id }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(entries).write(to: url, options: .atomic)
    }
}
