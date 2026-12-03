import CoreGraphics
import Foundation
import IOKit

public enum DisplayError: Error, CustomStringConvertible {
    case privateAPIUnavailable(String)
    case coreGraphics(CGError, String)

    public var description: String {
        switch self {
        case .privateAPIUnavailable(let name):
            "\(name) is not available on this version of macOS"
        case .coreGraphics(let error, let step):
            "\(step) failed (CGError \(error.rawValue))"
        }
    }
}

public enum Displays {
    /// Every display WindowServer knows about this session, with physical presence filled in from
    /// IOKit.
    ///
    /// `known` are displays seen earlier (by the watchdog, or saved as off). Any of them missing from
    /// WindowServer's list is added back as off: when the last switched-on display goes away,
    /// WindowServer swaps in a placeholder and stops listing the real displays at all, but they can
    /// still be switched back on by ID. They also cover the built-in display being recognised as
    /// built-in while it's off.
    public static func current(known: [Display] = []) -> [Display] {
        let hardware = Hardware.scan()
        let lidClosed = Hardware.isLidClosed()
        let knownBuiltin = Set(known.filter(\.isBuiltin).map(\.key))

        func isAttached(_ key: DisplayKey) -> Bool {
            // No framebuffer information (not Apple silicon?): assume anything listed is present.
            hardware?.contains(where: { $0.matches(key) }) ?? true
        }

        var displays: [Display] = []
        for id in allDisplayIDs() {
            let key = DisplayKey(
                vendor: CGDisplayVendorNumber(id),
                model: CGDisplayModelNumber(id),
                serial: CGDisplaySerialNumber(id)
            )
            // A display in display sleep reports itself inactive, but it's still switched on. A
            // switched-off display can report itself asleep too, but it's offline.
            let isActive = CGDisplayIsActive(id) != 0 || (CGDisplayIsAsleep(id) != 0 && CGDisplayIsOnline(id) != 0)
            // Empty slots WindowServer keeps around, the "no display" placeholder, and IDs that went
            // stale between listing and querying.
            if key.vendor == 0, key.model == 0, !isActive { continue }
            if key.isPlaceholder || key.vendor == .max { continue }

            let isBuiltin = CGDisplayIsBuiltin(id) != 0 || knownBuiltin.contains(key)
            displays.append(Display(
                id: id,
                key: key,
                name: isBuiltin
                    ? "Built-in Display"
                    : hardware?.first(where: { $0.matches(key) })?.name ?? "Display \(key)",
                isBuiltin: isBuiltin,
                isActive: isActive,
                isMain: CGDisplayIsMain(id) != 0,
                isConnected: isBuiltin ? !lidClosed : isActive || isAttached(key)
            ))
        }
        displays = deduplicated(displays, hardware: hardware)

        for display in known where !displays.contains(where: { $0.key == display.key }) {
            var missing = display
            missing.isActive = false
            missing.isMain = false
            missing.isConnected = display.isBuiltin ? !lidClosed : isAttached(display.key)
            displays.append(missing)
        }
        return displays
    }

    /// Switches a display on or off until logout (or until switched back).
    public static func setEnabled(_ id: CGDirectDisplayID, _ enabled: Bool) throws {
        guard let configureDisplayEnabled = PrivateAPI.configureDisplayEnabled else {
            throw DisplayError.privateAPIUnavailable("CGSConfigureDisplayEnabled")
        }
        var config: CGDisplayConfigRef?
        var error = CGBeginDisplayConfiguration(&config)
        guard error == .success, let config else {
            throw DisplayError.coreGraphics(error, "CGBeginDisplayConfiguration")
        }
        error = configureDisplayEnabled(config, id, enabled)
        guard error == .success else {
            CGCancelDisplayConfiguration(config)
            throw DisplayError.coreGraphics(error, "CGSConfigureDisplayEnabled")
        }
        // .forSession, not .permanently: a fresh login always starts with every display on, so the
        // login window can never come up dark. The watchdog reapplies saved settings after login.
        error = CGCompleteDisplayConfiguration(config, .forSession)
        guard error == .success else {
            throw DisplayError.coreGraphics(error, "CGCompleteDisplayConfiguration")
        }
    }

    /// Whether this process belongs to the login session that currently owns the screen. Another
    /// user's session (fast user switching) must leave the displays alone.
    public static func isLidClosed() -> Bool { Hardware.isLidClosed() }

    public static func sessionIsOnConsole() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session[kCGSessionOnConsoleKey] as? Bool ?? false
    }

    private static func allDisplayIDs() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 64)
        var count: UInt32 = 0
        if let getDisplayList = PrivateAPI.getDisplayList,
           getDisplayList(UInt32(ids.count), &ids, &count) == .success {
            return Array(ids.prefix(Int(count)))
        }
        // Fallback loses switched-off displays, but still lets the watchdog see what's active.
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// A display replugged within a session can come back under a new ID while the old entry
    /// lingers. Per key, keep the active entries, then the newest inactive ones up to the number
    /// physically attached (at least one, so unplugged displays can still be named).
    private static func deduplicated(_ displays: [Display], hardware: [Hardware.Entry]?) -> [Display] {
        var result: [Display] = []
        for key in displays.map(\.key).uniqued() {
            let group = displays.filter { $0.key == key }
            let active = group.filter(\.isActive)
            let inactive = group.filter { !$0.isActive }.sorted { $0.id > $1.id }
            let attached = hardware?.filter { $0.matches(key) }.count ?? group.count
            let keep = max(attached, active.count, 1)
            result += active + inactive.prefix(keep - active.count)
        }
        return result.sorted { $0.id < $1.id }
    }
}

/// Displays physically attached according to IOKit, independent of whether WindowServer has them
/// switched on.
enum Hardware {
    struct Entry {
        var vendor: UInt64?
        var product: UInt64?
        var serial: UInt64?
        var name: String?
        var isExternal: Bool

        func matches(_ key: DisplayKey) -> Bool {
            guard isExternal, vendor == UInt64(key.vendor), product == UInt64(key.model) else { return false }
            return serial.map { $0 == UInt64(key.serial) } ?? true
        }
    }

    /// nil when this Mac has no IOMobileFramebuffer services at all (i.e. not Apple silicon).
    static func scan() -> [Entry]? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferShim"), &iterator
        ) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        var sawFramebuffer = false
        var entries: [Entry] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            sawFramebuffer = true
            // DisplayAttributes is only present while a display is attached to this framebuffer.
            guard let attributes = property(service, "DisplayAttributes") as? [String: Any],
                  let product = attributes["ProductAttributes"] as? [String: Any] else { continue }
            entries.append(Entry(
                vendor: (product["LegacyManufacturerID"] as? NSNumber)?.uint64Value,
                product: (product["ProductID"] as? NSNumber)?.uint64Value,
                serial: (product["SerialNumber"] as? NSNumber)?.uint64Value,
                name: product["ProductName"] as? String,
                isExternal: property(service, "external") as? Bool ?? false
            ))
        }
        return sawFramebuffer ? entries : nil
    }

    static func isLidClosed() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        return property(root, "AppleClamshellState") as? Bool ?? false
    }

    private static func property(_ entry: io_registry_entry_t, _ name: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}

extension Sequence where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
