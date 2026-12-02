import DispctlCore
import Foundation

struct CLIError: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

let usage = """
    usage: dispctl [command]

      list                 show the displays in the current setup (the default)
      list --json          the same, as JSON, for scripts (fields in the README)
      watch                that JSON as one line, then a line whenever it changes
      off <display>        switch a display off, and keep it off whenever you're in this setup
      on <display>         switch it back on in this setup
      toggle <display>     off if it's on, on if it's off
      setups               list the setups with displays kept off
      forget               forget the current setup (everything in it back on)
      reset                forget every setup, switch every display on, re-enable lid sleep
      check                show what the watchdog sees and would change right now
      install              install and start the watchdog (LaunchAgent)
      uninstall            stop and remove the watchdog, switching the built-in display back on
      watchdog             run the watchdog in the foreground (what the LaunchAgent runs)

    A setup is the displays you could use right now: every external display plugged in, plus the
    built-in display while the lid is open. Which are on is remembered per setup, and a setup you
    haven't changed has everything on. Setups are saved in $XDG_CONFIG_HOME/dispctl/config.json
    (~/.config/dispctl/config.json by default), which you can commit or edit by hand.

    <display> is `internal`, `external`, a display ID from `dispctl list`, or part of a name
    (e.g. `studio`). Switching the built-in display off needs the watchdog running, so it can bring
    the screen back when nothing else is connected; pass --force to skip that check.
    """

let store = MemoryStore.standard

struct Snapshot {
    var displays: [Display]
    var memory: Memory
    var setup: Setup
    /// What the current setup keeps off.
    var off: Set<DisplayKey>

    init() {
        memory = store.load()
        displays = Displays.current(known: KnownDisplaysStore.standard.load())
        setup = Setup(of: displays)
        off = memory.off(in: setup)
    }

    /// The displays in the current setup.
    var available: [Display] { displays.filter(\.isConnected) }

    var setupName: String { Setup.name(of: displays) }
}

/// What `list --json` and `watch` print. Unlike `Snapshot`, a config.json that can't be read is
/// reported rather than passed over.
func currentStatus() -> Status {
    var memory = Memory()
    var configError: String?
    do { memory = try store.read() } catch { configError = "\(error)" }
    return Status(
        displays: Displays.current(known: KnownDisplaysStore.standard.load()),
        memory: memory,
        watchdog: LaunchAgent.isRunning,
        lidClosed: Displays.isLidClosed(),
        configError: configError
    )
}

/// A display in the current setup.
func resolve(_ query: String, in snapshot: Snapshot) throws -> Display {
    let lowered = query.lowercased()
    let candidates = snapshot.displays
    let matches: [Display]
    switch lowered {
    case "internal", "builtin", "built-in", "laptop":
        matches = candidates.filter(\.isBuiltin)
    case "external":
        matches = snapshot.available.filter { !$0.isBuiltin }
    default:
        if let id = UInt32(query), id != 0 {
            matches = candidates.filter { $0.id == id }
        } else {
            matches = candidates.filter { $0.name.lowercased().contains(lowered) }
        }
    }
    let inSetup = matches.filter(\.isConnected)
    guard inSetup.count <= 1 else {
        let names = inSetup.map { "\($0.name) [\($0.id)]" }.joined(separator: ", ")
        throw CLIError("\"\(query)\" matches more than one display (\(names)); use its ID")
    }
    if let display = inSetup.first { return display }
    if let display = matches.first {
        let why = display.isBuiltin ? "the lid is closed" : "it isn't plugged in"
        throw CLIError("\(display.name) isn't part of the current setup (\(why))")
    }
    throw CLIError("no display matches \"\(query)\"; see `dispctl list`")
}

func describeState(_ display: Display, in snapshot: Snapshot) -> String {
    let keptOff = snapshot.off.contains(display.key)
    if display.isActive {
        let state = display.isMain ? "on, main" : "on"
        guard keptOff else { return state }
        let othersOn = snapshot.displays.contains { $0.isActive && $0.id != display.id }
        return state + (othersOn ? " (kept off in this setup; switching off)" : " (kept off, but it's the only display on)")
    }
    if display.isBuiltin, !display.isConnected { return "lid closed" }
    return keptOff ? "off" : "off (on in this setup; switching on)"
}

func list() {
    let snapshot = Snapshot()
    let shown = snapshot.displays.filter { $0.isConnected || $0.isBuiltin }
    let rows = shown.map { display in
        [
            display.isConnected ? String(display.id) : "-",
            display.name,
            display.isBuiltin ? "internal" : "external",
            describeState(display, in: snapshot),
        ]
    }
    let header = ["ID", "DISPLAY", "TYPE", "STATE"]
    let widths = (0..<header.count).map { column in
        ([header] + rows).map { $0[column].count }.max() ?? 0
    }
    for row in [header] + rows {
        print(zip(row, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }
            .joined(separator: "  ").trimmingCharacters(in: .whitespaces))
    }
    print()
    print("setup: \(snapshot.setupName)\(snapshot.off.isEmpty ? " (everything on)" : "")")
    let others = snapshot.memory.setups.filter { !$0.matches(snapshot.setup) }.count
    if others > 0 { print("       \(others) other setup\(others == 1 ? "" : "s") remembered: `dispctl setups`") }
    print(LaunchAgent.isRunning
        ? "watchdog: running"
        : "watchdog: NOT running (run `dispctl install`)")
    warnIfConfigUnreadable()
}

func warnIfConfigUnreadable() {
    do { _ = try store.read() } catch { print("warning: \(error)") }
}

func switchOff(_ query: String, force: Bool) throws {
    let snapshot = Snapshot()
    let display = try resolve(query, in: snapshot)

    switch Policy.refusal(toSwitchOff: display, in: snapshot.displays, off: snapshot.off,
                          watchdogRunning: force || LaunchAgent.isRunning) {
    case .needsWatchdog:
        throw CLIError("""
            the watchdog isn't running, so nothing would switch the built-in display back on if \
            the other displays went away. Run `dispctl install` first (or pass --force).
            """)
    case .lastDisplayOn:
        throw CLIError("\(display.name) is the only display left on in this setup; switching it off would leave you with no screen")
    case nil:
        break
    }
    let staysOn = snapshot.available.filter { $0.key != display.key && !snapshot.off.contains($0.key) }

    // Save first, then switch: the watchdog enforces what's saved, so this order can't race it.
    try store.update { $0.setOff(snapshot.off.union([display.key]), in: snapshot.displays) }
    // Whatever should stay on goes on first, so there's never a moment with nothing on.
    for other in staysOn where other.isOff {
        try Displays.setEnabled(other.id, true)
    }
    if display.isActive {
        try Displays.setEnabled(display.id, false)
    }
    print("\(display.name) is off, and stays off whenever your setup is \(snapshot.setupName).")
}

func switchOn(_ query: String) throws {
    let snapshot = Snapshot()
    let display = try resolve(query, in: snapshot)
    try store.update { $0.setOff(snapshot.off.subtracting([display.key]), in: snapshot.displays) }
    if display.isOff {
        try Displays.setEnabled(display.id, true)
    }
    print("\(display.name) is on in this setup (\(snapshot.setupName)).")
}

func toggle(_ query: String, force: Bool) throws {
    let snapshot = Snapshot()
    let display = try resolve(query, in: snapshot)
    if display.isActive && !snapshot.off.contains(display.key) {
        try switchOff(query, force: force)
    } else {
        try switchOn(query)
    }
}

func setups() {
    let snapshot = Snapshot()
    defer {
        print("\nSaved in \(store.url.path)")
        warnIfConfigUnreadable()
    }
    guard !snapshot.memory.setups.isEmpty else {
        print("No setups remembered: every setup has everything on.")
        return
    }
    for saved in snapshot.memory.setups {
        let off = saved.displays.filter { !$0.on }.map(\.name).joined(separator: ", ")
        let current = saved.matches(snapshot.setup) ? "  (current)" : ""
        print("\(saved.name): \(off) off\(current)")
    }
}

/// Switches on whatever in the current setup is off.
func switchEverythingOn(_ snapshot: Snapshot) throws {
    for display in snapshot.available where display.isOff {
        try Displays.setEnabled(display.id, true)
        print("\(display.name) is on.")
    }
}

func forget() throws {
    let snapshot = Snapshot()
    try store.update { $0.forget(snapshot.setup) }
    try switchEverythingOn(snapshot)
    print("Forgot this setup (\(snapshot.setupName)): everything in it is on.")
}

func reset() throws {
    let snapshot = Snapshot()
    // Overwrites even a config.json that can't be read: everything in it is being forgotten anyway.
    try store.write(Memory())
    // Also the escape hatch if lid sleep is ever left disabled.
    Power.setLidSleepDisabled(false)
    try switchEverythingOn(snapshot)
    print("No setups remembered, and closing the lid sleeps the Mac as usual.")
}

/// What the watchdog would do right now, and why.
func check() {
    let snapshot = Snapshot()
    for display in snapshot.displays {
        print("\(display.id) \(display.name) key=\(display.key) builtin=\(display.isBuiltin) active=\(display.isActive) connected=\(display.isConnected) keptOff=\(snapshot.off.contains(display.key))")
    }
    print("setup: \(snapshot.setupName)")
    let plan = Policy.plan(snapshot.displays, off: snapshot.off)
    print(plan.isEmpty ? "plan: nothing to do" : plan.map { "plan: \($0)" }.joined(separator: "\n"))
}

func install() throws {
    // The path this was run by, not where it leads: Homebrew's `bin/dispctl` is a symlink into a
    // versioned directory that `brew upgrade` deletes, so the LaunchAgent has to name the symlink.
    // That way the plist also stays the same across upgrades, and the watchdog follows the
    // replaced binary by itself (see `Watchdog.restartIfReplaced`).
    guard let executable = Bundle.main.executableURL?.path else {
        throw CLIError("couldn't work out where this dispctl binary is")
    }
    if try LaunchAgent.install(executable: executable) {
        print("Watchdog installed and started: \(executable)")
        print("Logs: \(LaunchAgent.logURL.path)")
    } else {
        print("Watchdog restarted: \(executable)")
    }
    if URL(fileURLWithPath: executable).resolvingSymlinksInPath().path.contains("/.build/") {
        print("Note: it runs straight from the build directory, so `swift package clean` will uninstall it.")
    }
}

func uninstall() throws {
    LaunchAgent.uninstall()
    // The watchdog re-enables lid sleep when stopped; make sure, since the setting outlives it.
    Power.setLidSleepDisabled(false)
    print("Watchdog stopped and removed.")
    if let name = try keepBuiltinOn() { print("\(name) is back on.") }
}

/// Without the watchdog nothing can rescue a dark built-in display, so no setup keeps it off.
/// Returns the display's name if it had to be switched back on.
func keepBuiltinOn() throws -> String? {
    let snapshot = Snapshot()
    guard let builtin = snapshot.displays.first(where: { $0.isBuiltin }) else { return nil }
    try store.update { $0.keepOn(builtin.key) }
    guard builtin.isOff else { return nil }
    try Displays.setEnabled(builtin.id, true)
    return builtin.name
}

var arguments = Array(CommandLine.arguments.dropFirst())
let force = arguments.contains("--force")
let json = arguments.contains("--json")
arguments.removeAll { $0 == "--force" || $0 == "--json" }

do {
    switch (arguments.first, arguments.count) {
    case (nil, _), ("list", 1), ("ls", 1), ("status", 1):
        if json {
            FileHandle.standardOutput.write(try currentStatus().json(pretty: true) + Data("\n".utf8))
        } else {
            list()
        }
    case _ where json:
        FileHandle.standardError.write(Data("dispctl: --json only goes with list\n".utf8))
        exit(2)
    case ("watch", 1): MainActor.assumeIsolated { Watch().run() }
    case ("off", 2): try switchOff(arguments[1], force: force)
    case ("on", 2): try switchOn(arguments[1])
    case ("toggle", 2): try toggle(arguments[1], force: force)
    case ("setups", 1): setups()
    case ("forget", 1): try forget()
    case ("reset", 1): try reset()
    case ("check", 1): check()
    case ("install", 1): try install()
    case ("uninstall", 1): try uninstall()
    case ("_set", 3):
        // Used by the watchdog; see Watchdog.setEnabledInChild.
        guard let id = UInt32(arguments[1]), ["on", "off"].contains(arguments[2]) else { exit(2) }
        try Displays.setEnabled(id, arguments[2] == "on")
    case ("watchdog", 1), ("daemon", 1): MainActor.assumeIsolated { Watchdog().run() }
    case ("help", _), ("-h", _), ("--help", _):
        print(usage)
    default:
        FileHandle.standardError.write(Data((usage + "\n").utf8))
        exit(2)
    }
} catch {
    FileHandle.standardError.write(Data("dispctl: \(error)\n".utf8))
    exit(1)
}
