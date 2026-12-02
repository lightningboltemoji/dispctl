/// What the watchdog should change, given the current displays and what the setup keeps off.
/// Pure, so the safety rules can be tested without touching real hardware.
public struct Action: Equatable, Sendable, CustomStringConvertible {
    public enum Kind: Sendable { case enable, disable }

    public var kind: Kind
    public var display: Display
    public var reason: String

    public var description: String {
        "turn \(kind == .enable ? "on" : "off") \(display.name) [\(display.id)]: \(reason)"
    }
}

/// Why a display can't be switched off.
public enum Refusal: Equatable, Sendable {
    /// The built-in display, with no watchdog to switch it back on if the other displays go away.
    case needsWatchdog
    /// Nothing else in the setup would be left on.
    case lastDisplayOn
}

public enum Policy {
    /// Why `dispctl off` won't switch `display` off, or nil if it will. `off` is what the current
    /// setup keeps off; pass `watchdogRunning: true` under `--force`, which skips that check.
    public static func refusal(
        toSwitchOff display: Display, in displays: [Display], off: Set<DisplayKey>, watchdogRunning: Bool
    ) -> Refusal? {
        if display.isBuiltin, !watchdogRunning { return .needsWatchdog }
        // What's left on afterwards: the rest of the setup that isn't kept off, on now or not, since
        // switching one off switches those on first.
        let staysOn = displays.filter { $0.isConnected && $0.key != display.key && !off.contains($0.key) }
        return staysOn.isEmpty ? .lastDisplayOn : nil
    }

    /// `off` is what the current setup (`Setup(of: displays)`) keeps off: empty for a setup that
    /// isn't remembered. Rules, in priority order:
    /// 1. At least one display must be on. If none is, switch displays back on, escalating with
    ///    `recoveryLevel` (how many checks in a row have found every display off):
    ///    - 0: the setup's displays that aren't kept off.
    ///    - 1: every display in the setup.
    ///    - 2+, or sooner if the setup has nothing to switch on: every display WindowServer knows of
    ///      except a closed lid, in case presence detection is wrong. Ones that aren't there just fail.
    /// 2. Otherwise, make the setup match: switch on its displays that aren't kept off (everything,
    ///    in a setup that isn't remembered), then switch off the ones that are, never the last one on.
    public static func plan(
        _ displays: [Display], off: Set<DisplayKey>, recoveryLevel: Int = 0
    ) -> [Action] {
        // ID 0: remembered before its ID was known; nothing to act on.
        let displays = displays.filter { $0.id != 0 }
        let available = displays.filter(\.isConnected)
        // Saving never keeps a whole setup off, but if that's what it says, everything goes on.
        let off = available.allSatisfy { off.contains($0.key) } ? [] : off

        let active = displays.filter(\.isActive)
        if active.isEmpty {
            return recover(displays, off: off, level: recoveryLevel)
        }

        var actions = available
            .filter { $0.isOff && !off.contains($0.key) }
            .map { Action(kind: .enable, display: $0, reason: "on in this setup") }
        var stillOn = active.count + actions.count
        let keptOff = active
            .filter { off.contains($0.key) }
            .sorted { ($0.isBuiltin ? 1 : 0, $0.id) < ($1.isBuiltin ? 1 : 0, $1.id) }
        for display in keptOff where stillOn > 1 {
            actions.append(Action(kind: .disable, display: display, reason: "off in this setup"))
            stillOn -= 1
        }
        return actions
    }

    /// Whether closing the lid should be kept from sleeping the Mac. With an external display
    /// plugged in but switched off and no external display on, closing the lid leaves no display, so
    /// macOS would sleep (and lock) instead of switching to the external one. With lid sleep
    /// disabled, the watchdog switches the external display on instead.
    ///
    /// Once that has happened, it stays disabled until the lid opens: turning lid sleep back on with
    /// the lid closed makes macOS start a clamshell sleep right there, even with the external
    /// display now on. Either way, it's never disabled with no external display plugged in, so a
    /// closed Mac unplugged from its display still sleeps. The caller also requires AC power, as
    /// macOS does for clamshell mode.
    public static func shouldDisableLidSleep(
        _ displays: [Display], lidClosed: Bool, currentlyDisabled: Bool
    ) -> Bool {
        let externals = displays.filter { !$0.isBuiltin }
        guard externals.contains(where: \.isConnected) else { return false }
        if externals.contains(where: \.isOff), !externals.contains(where: \.isActive) { return true }
        return lidClosed && currentlyDisabled
    }

    private static func recover(_ displays: [Display], off: Set<DisplayKey>, level: Int) -> [Action] {
        let connected = displays.filter(\.isOff)
        func enable(_ list: [Display], _ reason: String) -> [Action] {
            list.map { Action(kind: .enable, display: $0, reason: reason) }
        }

        if level == 0 {
            let wanted = connected.filter { !off.contains($0.key) }
            if !wanted.isEmpty { return enable(wanted, "no display is on") }
        }
        if level <= 1, !connected.isEmpty {
            return enable(connected, "no display is on")
        }
        let lastResort = displays.filter { !$0.isActive && !($0.isBuiltin && !$0.isConnected) }
        return enable(lastResort, "still no display on; trying every known display")
    }
}
