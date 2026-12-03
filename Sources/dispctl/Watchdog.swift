import CoreGraphics
import DispctlCore
import Foundation
import IOKit.pwr_mgt
import os

/// Checks the displays every second, and right after any display change, and applies `Policy`:
/// never leave every display off, and keep displays saved as off switched off.
@MainActor
final class Watchdog {
    private static var shared: Watchdog?

    private let store: MemoryStore
    private let knownDisplays = KnownDisplaysStore.standard
    /// The last config.json error logged, so a broken file is reported once rather than every check.
    private var configError: String?
    private var timer: DispatchSourceTimer?
    private var checkPending = false
    /// Consecutive checks that found no display on; drives Policy's recovery escalation.
    private var checksWithNothingOn = 0
    /// Every real display seen since starting, so they can still be switched on while WindowServer
    /// has swapped them all out for its placeholder.
    private var seen: [DisplayKey: Display] = [:]
    /// The setup at the last check, to log when it changes.
    private var lastSetup: Setup?
    /// Failures already logged in this setup, and anything already logged during the current
    /// stretch with no display on, so repeats don't fill the log every second.
    private var alreadyLogged: Set<String> = []
    /// Whether this watchdog has lid sleep disabled (see `Policy.shouldDisableLidSleep`).
    private var lidSleepDisabled = false
    private var hangMonitor: DispatchSourceTimer?
    /// Uptime (which doesn't count system sleep) of the last check, for the hang monitor.
    private nonisolated let lastCheck = OSAllocatedUnfairLock(initialState: DispatchTime.now().uptimeNanoseconds)
    /// The UserIsActive assertion that lights up a display switched on with the lid closed.
    /// Released once a display is on, rather than after its default 10 minutes, so display sleep
    /// works normally.
    private var wakeAssertion: IOPMAssertionID?
    /// The file this was started from, as found through the path launchd ran (a symlink, under
    /// Homebrew), so a binary replaced by an upgrade can be noticed.
    private var startedFrom: FileID?
    /// Uptime when that path was first found missing, while it still is.
    private var missingSince: UInt64?
    /// How long the path can be missing before it counts as uninstalled. An upgrade puts the new
    /// binary in place within a second or two.
    private static let uninstalledAfter: UInt64 = 30 * NSEC_PER_SEC
    private let timestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    init(store: MemoryStore = .standard) {
        self.store = store
        for display in knownDisplays.load() {
            seen[display.key] = display
        }
    }

    func run() -> Never {
        Watchdog.shared = self
        log("watchdog started (pid \(getpid()), \(Bundle.main.executablePath ?? "?"))")
        startedFrom = Bundle.main.executablePath.flatMap(FileID.init(path:))

        // Lid sleep being disabled outlives this process (see Power.setLidSleepDisabled), so undo
        // whatever an earlier run may have left, and make sure every way out of this one undoes it.
        let reset = Power.setLidSleepDisabled(false)
        if reset != kIOReturnSuccess { log("couldn't reset lid sleep (\(reset))") }
        Watchdog.installSignalHandlers()
        startHangMonitor()

        CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
            guard !flags.contains(.beginConfigurationFlag) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { Watchdog.shared?.checkSoon() }
            }
        }, nil)

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .seconds(1), leeway: .milliseconds(100))
        timer.setEventHandler { MainActor.assumeIsolated { Watchdog.shared?.check() } }
        timer.resume()
        self.timer = timer

        CFRunLoopRun()
        Power.setLidSleepDisabled(false)
        exit(0)
    }

    /// Handled right in the signal handler, on whichever thread gets the signal, so this works even
    /// with the main thread stuck. Only a Mach message and write(2): nothing that allocates.
    private static func installSignalHandlers() {
        // Being stopped: launchd's SIGTERM (bootout, logout, `dispctl install` restarting it), ^C.
        for signo in [SIGTERM, SIGINT, SIGHUP] {
            signal(signo) { _ in
                if Power.enableLidSleepFromSignalHandler() {
                    let message: StaticString = "stopping: lid sleep back on\n"
                    write(STDERR_FILENO, message.utf8Start, message.utf8CodeUnitCount)
                }
                _exit(0)
            }
        }
        // Crashing (a Swift trap is SIGTRAP): lid sleep back on, then crash as usual, so there's
        // still a crash report and launchd still restarts it.
        for signo in [SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGFPE, SIGSYS] {
            signal(signo) { signo in
                if Power.enableLidSleepFromSignalHandler() {
                    let message: StaticString = "crashing: lid sleep back on\n"
                    write(STDERR_FILENO, message.utf8Start, message.utf8CodeUnitCount)
                }
                signal(signo, SIG_DFL)
                raise(signo)
            }
        }
    }

    /// A stuck main thread would leave lid sleep however it was, and launchd only restarts a
    /// watchdog that exits. So if no check has finished in a minute of awake time (well past the
    /// 10 s a `dispctl _set` child gets), turn lid sleep back on and exit to be restarted.
    private func startHangMonitor() {
        hangMonitor = Watchdog.makeHangMonitor(lastCheck: lastCheck)
    }

    /// Nonisolated, so the handler isn't treated as main-actor code: it runs on a background queue,
    /// precisely because the main thread may be stuck.
    private nonisolated static func makeHangMonitor(lastCheck: OSAllocatedUnfairLock<UInt64>) -> DispatchSourceTimer {
        let limit: UInt64 = 60 * NSEC_PER_SEC
        let monitor = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        monitor.schedule(deadline: .now() + 10, repeating: .seconds(10))
        monitor.setEventHandler {
            let stalled = DispatchTime.now().uptimeNanoseconds - lastCheck.withLock { $0 }
            guard stalled > limit else { return }
            let result = Power.setLidSleepDisabled(false)
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            FileHandle.standardError.write(Data(
                "\(formatter.string(from: Date())) no check in \(stalled / NSEC_PER_SEC) s; lid sleep back on (\(result)), exiting to be restarted\n".utf8
            ))
            _exit(1)
        }
        monitor.resume()
        return monitor
    }

    /// Display changes arrive as a burst of callbacks; let it settle, then check once.
    private func checkSoon() {
        guard !checkPending else { return }
        checkPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            MainActor.assumeIsolated {
                self.checkPending = false
                self.check()
            }
        }
    }

    func check() {
        lastCheck.withLock { $0 = DispatchTime.now().uptimeNanoseconds }
        uninstallIfDeleted()
        restartIfReplaced()
        guard Displays.sessionIsOnConsole() else {
            checksWithNothingOn = 0
            setLidSleepDisabled(false)
            return
        }
        let memory = loadMemory()
        let displays = Displays.current(known: Array(seen.values))
        rememberIDs(of: displays)
        setLidSleepDisabled(Power.isOnACPower && Policy.shouldDisableLidSleep(
            displays, lidClosed: Displays.isLidClosed(), currentlyDisabled: lidSleepDisabled
        ))

        let setup = Setup(of: displays)
        if setup != lastSetup {
            let names = displays.filter(\.isConnected).map(\.name)
            log("setup: \(names.isEmpty ? "no displays" : names.joined(separator: " + "))")
            lastSetup = setup
            alreadyLogged = []
        }

        let level: Int
        let recovering: Bool
        if displays.contains(where: \.isActive) {
            if checksWithNothingOn > 0 { alreadyLogged = [] }
            checksWithNothingOn = 0
            level = 0
            recovering = false
            if let id = wakeAssertion {
                IOPMAssertionRelease(id)
                wakeAssertion = nil
            }
        } else {
            level = checksWithNothingOn
            checksWithNothingOn += 1
            recovering = true
            // Past the first escalations, retry every 5 s rather than every second.
            if level > 2, level % 5 != 0 { return }
        }

        let off = memory.off(in: setup)
        let actions = Policy.plan(displays, off: off, recoveryLevel: level)
        var enableFailed = false
        for action in actions {
            // `dispctl on`/`off` saves first, then switches. If that happened since this check read
            // the file, the plan is stale: leave it to the next check rather than undo it. Getting
            // a display back on when none is takes priority.
            if !recovering, store.load().off(in: setup) != off { break }
            // The plan switches displays on before any off, counting on them; if one didn't come
            // on, switching others off could leave nothing on.
            if action.kind == .disable, enableFailed { break }
            if !perform(action, quietRepeats: recovering), action.kind == .enable { enableFailed = true }
        }
        // A display switched on while the lid is closed doesn't necessarily light up (the displays
        // may be asleep, or the Mac in DarkWake). Declaring user activity wakes them, the same way
        // opening the lid would, and macOS settles into clamshell mode on the display now on.
        if Displays.isLidClosed(), actions.contains(where: { $0.kind == .enable && $0.display.isConnected }) {
            // Passing the previous ID back in just extends it.
            var id = wakeAssertion ?? 0
            let result = IOPMAssertionDeclareUserActivity(
                "dispctl: lid closed, waking onto the external display" as CFString, kIOPMUserActiveLocal, &id
            )
            if result == kIOReturnSuccess {
                wakeAssertion = id
                log("declared user activity so it lights up")
            } else {
                log("declaring user activity failed (\(result))")
            }
        }
    }

    /// `brew upgrade` (or `make install`) puts a new binary where launchd runs this one from. Exit,
    /// and launchd's KeepAlive starts the new one, rather than running old code until the next
    /// login. Only while things are settled: with lid sleep disabled, turning it back on on the way
    /// out would start a clamshell sleep if the lid is closed, and with no display on, this is busy
    /// getting one back. Until then the old watchdog carries on, and its `_set` children already
    /// run the new binary, since they go through the same path.
    private func restartIfReplaced() {
        guard let startedFrom, let path = Bundle.main.executablePath,
              let current = FileID(path: path), current != startedFrom,
              !lidSleepDisabled, checksWithNothingOn == 0
        else { return }
        log("\(path) has been replaced; exiting to be restarted onto it")
        exit(0)
    }

    /// The binary going missing is either an upgrade, which `restartIfReplaced` follows, or an
    /// uninstall: `brew uninstall`, or deleting it. Homebrew runs a cask's uninstall script on
    /// every upgrade too, so the cask leaves the watchdog alone, and this cleans up instead, doing
    /// what `dispctl uninstall` would. Otherwise this would carry on until logout, and launchd
    /// would keep trying to start a binary that isn't there.
    private func uninstallIfDeleted() {
        guard let path = Bundle.main.executablePath else { return }
        guard FileID(path: path) == nil else {
            if missingSince != nil { log("\(path) is back") }
            missingSince = nil
            return
        }
        let now = DispatchTime.now().uptimeNanoseconds
        guard let since = missingSince else {
            missingSince = now
            log("\(path) is gone; the watchdog removes itself if it's still gone in \(Self.uninstalledAfter / NSEC_PER_SEC) s")
            return
        }
        guard now - since >= Self.uninstalledAfter else { return }

        setLidSleepDisabled(false)
        // A watchdog run by hand from a deleted build isn't the installed one, so it leaves that be.
        if let program = LaunchAgent.program, program != path {
            log("\(path) is still gone; exiting (the installed watchdog is \(program))")
            exit(0)
        }
        log("\(path) is still gone, so dispctl was uninstalled; removing the watchdog")
        // In this process, since there's no binary left to run a `_set` child; it's exiting anyway.
        do {
            if let name = try keepBuiltinOn() { log("\(name) is back on") }
        } catch {
            log("couldn't keep the built-in display on: \(error)")
        }
        LaunchAgent.uninstall()
        exit(0)
    }

    /// Re-applied on every check while wanted, in case something else resets it; logged only when
    /// it changes.
    private func loadMemory() -> Memory {
        do {
            let memory = try store.read()
            if configError != nil { log("\(store.url.path) is readable again") }
            configError = nil
            return memory
        } catch {
            let message = "\(error); meanwhile every setup has everything on"
            if message != configError { log(message) }
            configError = message
            return Memory()
        }
    }

    /// Keeps `seen` up to date, and saved, when a display's ID or name changes.
    private func rememberIDs(of displays: [Display]) {
        var changed = false
        for display in displays where display.id != 0 {
            let previous = seen[display.key]
            if previous?.id != display.id || previous?.name != display.name || previous?.isBuiltin != display.isBuiltin {
                changed = true
            }
            seen[display.key] = display
        }
        guard changed else { return }
        do {
            try knownDisplays.save(Array(seen.values))
        } catch {
            log("couldn't save \(knownDisplays.url.path): \(error)")
        }
    }

    private func setLidSleepDisabled(_ disabled: Bool) {
        guard disabled || lidSleepDisabled else { return }
        let result = Power.setLidSleepDisabled(disabled)
        guard result == kIOReturnSuccess else {
            log("couldn't \(disabled ? "disable" : "re-enable") lid sleep (\(result))")
            return
        }
        if disabled != lidSleepDisabled {
            log(disabled
                ? "lid sleep off: an external display is plugged in but off, so closing the lid switches to it"
                : "lid sleep back on")
        }
        lidSleepDisabled = disabled
    }

    /// Returns whether it worked.
    @discardableResult
    private func perform(_ action: Action, quietRepeats: Bool) -> Bool {
        let message: String
        let failed: Bool
        do {
            try Watchdog.setEnabledInChild(action.display.id, action.kind == .enable)
            message = action.description
            failed = false
        } catch {
            message = "failed to \(action): \(error)"
            failed = true
        }
        // Retrying a failure every second, or everything every few seconds during an outage (say,
        // lid closed with nothing plugged in while kept awake), would fill the log.
        if !(failed || quietRepeats) || alreadyLogged.insert(message).inserted {
            log(message)
        }
        return !failed
    }

    /// Makes the change from a short-lived `dispctl _set` process. Once a process completes a display
    /// configuration itself, CoreGraphics stops updating that process's view of the displays (it
    /// keeps reporting the state it set), so a watchdog doing it in-process would go blind after its
    /// first change.
    private static func setEnabledInChild(_ id: CGDirectDisplayID, _ enabled: Bool) throws {
        guard let executable = Bundle.main.executableURL else {
            throw CLIError("can't find own executable")
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["_set", String(id), enabled ? "on" : "off"]
        let errors = Pipe()
        process.standardError = errors
        defer { try? errors.fileHandleForReading.close() }
        try process.run()
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
            throw CLIError("dispctl _set timed out")
        }
        // Even after it has exited: until then Foundation holds on to the pipe, leaking a descriptor.
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let output = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw CLIError(output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func log(_ message: String) {
        FileHandle.standardError.write(Data("\(timestamp.string(from: Date())) \(message)\n".utf8))
    }
}

/// Which file a path leads to, following symlinks. A path that's missing, as it briefly is in the
/// middle of an upgrade, has none.
struct FileID: Equatable {
    var device: dev_t
    var inode: ino_t

    init?(path: String) {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
    }
}
