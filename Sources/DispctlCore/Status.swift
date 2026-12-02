import Foundation

/// The current setup as `dispctl list --json` and `dispctl watch` print it, for a bar or a script
/// to read. Pure, so it can be tested without real displays.
///
/// Every key is written every time, `null` included: a reader that merges each line into what it
/// already has (as bario's store does) would otherwise keep a value that has since gone away.
public struct Status: Encodable, Equatable, Sendable {
    public struct Entry: Encodable, Equatable, Sendable {
        /// The CoreGraphics display ID, which `on`, `off` and `toggle` take. Current, not stable:
        /// it can change when the display is replugged or the Mac restarts.
        public var id: UInt32
        /// `DisplayKey.hashed`, as in config.json: stable, and the same on every Mac.
        public var key: String
        public var name: String
        public var builtin: Bool
        public var main: Bool
        /// Switched on right now.
        public var on: Bool
        /// `on` as a word, "on" or "off", for a reader that turns values into class names.
        public var state: String
        /// This setup keeps it off. A display can be on and kept off for the moment it takes the
        /// watchdog to switch it off, or for good while it's the only display on.
        public var keptOff: Bool
        /// `dispctl toggle` would refuse it: switching it off would leave no display on, or it's
        /// the built-in display and the watchdog isn't running. Only ever true while it's on.
        public var locked: Bool

        enum CodingKeys: String, CodingKey {
            case id, key, name, builtin, main, on, state, locked
            case keptOff = "kept-off"
        }
    }

    /// `Setup.name(of:)`.
    public var setup: String
    public var watchdog: Bool
    public var lidClosed: Bool
    /// More than one display in the setup, so there's something to switch.
    public var switchable: Bool
    /// Why config.json can't be read, while it can't. Until it's fixed every setup has everything
    /// on, and `on`, `off` and `toggle` refuse to overwrite it.
    public var configError: String?
    /// The displays in the current setup, built-in first, then by name.
    public var displays: [Entry]

    public init(displays all: [Display], memory: Memory, watchdog: Bool, lidClosed: Bool, configError: String? = nil) {
        let setup = Setup(of: all)
        let off = memory.off(in: setup)
        let available = Setup.ordered(all)
        self.setup = Setup.name(of: all)
        self.watchdog = watchdog
        self.lidClosed = lidClosed
        self.configError = configError
        switchable = available.count > 1
        displays = available.map { display in
            // What `toggle` does: off if it's on and not kept off, otherwise on, which never fails.
            let togglesOff = display.isActive && !off.contains(display.key)
            let refusal = Policy.refusal(toSwitchOff: display, in: all, off: off, watchdogRunning: watchdog)
            return Entry(
                id: display.id,
                key: display.key.hashed,
                name: display.name,
                builtin: display.isBuiltin,
                main: display.isMain,
                on: display.isActive,
                state: display.isActive ? "on" : "off",
                keptOff: off.contains(display.key),
                locked: togglesOff && refusal != nil
            )
        }
    }

    enum CodingKeys: String, CodingKey {
        case setup, watchdog, switchable, displays
        case lidClosed = "lid-closed"
        case configError = "config-error"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(setup, forKey: .setup)
        try container.encode(watchdog, forKey: .watchdog)
        try container.encode(lidClosed, forKey: .lidClosed)
        try container.encode(switchable, forKey: .switchable)
        // `encode`, not the synthesized `encodeIfPresent`: written as null rather than left out.
        try container.encode(configError, forKey: .configError)
        try container.encode(displays, forKey: .displays)
    }

    /// One line of JSON with sorted keys, or indented for a person to read.
    public func json(pretty: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty
            ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            : [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}
