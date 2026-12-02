import DispctlCore
import Foundation
import Testing

private let studioKey = DisplayKey(vendor: 0x610, model: 0xAE42, serial: 2_249_073_986)
private let laptopKey = DisplayKey(vendor: 0x610, model: 0xA05C, serial: 4_251_086_178)
private let otherKey = DisplayKey(vendor: 0x1E6D, model: 0x5B11, serial: 12_345)

private func studio(on: Bool = true, connected: Bool = true) -> Display {
    Display(id: 2, key: studioKey, name: "Studio Display XDR", isBuiltin: false,
            isActive: on && connected, isConnected: connected)
}

private func laptop(on: Bool = true, lidOpen: Bool = true) -> Display {
    Display(id: 1, key: laptopKey, name: "Built-in Display", isBuiltin: true,
            isActive: on && lidOpen, isConnected: lidOpen)
}

private func other(on: Bool = true, connected: Bool = true) -> Display {
    Display(id: 3, key: otherKey, name: "Other", isBuiltin: false,
            isActive: on && connected, isConnected: connected)
}

private func summary(_ actions: [Action]) -> [String] {
    actions.map { "\($0.kind == .enable ? "on" : "off") \($0.display.id)" }
}

@Suite struct PolicyTests {
    @Test func unknownSetupHasEverythingOn() {
        #expect(Policy.plan([studio(), laptop()], off: []).isEmpty)
        // Off from an earlier setup (WindowServer keeps that across replugs): switched back on.
        #expect(summary(Policy.plan([studio(on: false), laptop()], off: [])) == ["on 2"])
    }

    @Test func keptOffDisplayIsSwitchedOff() {
        #expect(summary(Policy.plan([studio(), laptop()], off: [studioKey])) == ["off 2"])
        #expect(Policy.plan([studio(on: false), laptop()], off: [studioKey]).isEmpty)
    }

    @Test func builtinComesBackWhenExternalIsUnplugged() {
        // The setup is now just the laptop, which isn't remembered, so it's on.
        #expect(summary(Policy.plan([studio(connected: false), laptop(on: false)], off: [])) == ["on 1"])
    }

    @Test func switchesOnBeforeSwitchingOff() {
        // Going from "laptop off" to "studio off" never passes through nothing on.
        #expect(summary(Policy.plan([studio(), laptop(on: false)], off: [studioKey])) == ["on 1", "off 2"])
    }

    @Test func aSetupKeepingEverythingOffMeansEverythingOn() {
        #expect(summary(Policy.plan([studio(on: false), laptop()], off: [studioKey, laptopKey])) == ["on 2"])
        // Lid closed, so the studio is the whole setup: it stays on.
        #expect(Policy.plan([studio(), laptop(lidOpen: false)], off: [studioKey]).isEmpty)
    }

    /// Two external displays A (studio) and B (other), built-in C: A only with the lid closed,
    /// B + C with it open. One global list of displays to keep off can't say that.
    @Test func differentChoicesPerSetup() {
        let lidClosedOff: Set<DisplayKey> = [otherKey]
        let lidOpenOff: Set<DisplayKey> = [studioKey]

        // Lid closed: B goes off, A stays.
        #expect(summary(Policy.plan([studio(), other(), laptop(lidOpen: false)], off: lidClosedOff)) == ["off 3"])
        // Lid opens (B still off from before): B on, A off.
        #expect(summary(Policy.plan([studio(), other(on: false), laptop()], off: lidOpenOff)) == ["on 3", "off 2"])
        // Lid closes again (A off from before, C gone): A on, B off.
        #expect(summary(Policy.plan([studio(on: false), other(), laptop(lidOpen: false)], off: lidClosedOff)) == ["on 2", "off 3"])
    }

    @Test func closingLidOntoAnOffExternalSwitchesItOn() {
        // Nothing on (lid just closed, studio was off): recovery switches on the setup's displays.
        #expect(summary(Policy.plan([studio(on: false), laptop(lidOpen: false)], off: [])) == ["on 2"])
    }

    @Test func recoveryEscalatesToEveryConnectedDisplay() {
        let displays = [studio(on: false), other(on: false), laptop(lidOpen: false)]
        #expect(summary(Policy.plan(displays, off: [otherKey], recoveryLevel: 0)) == ["on 2"])
        #expect(summary(Policy.plan(displays, off: [otherKey], recoveryLevel: 1)) == ["on 2", "on 3"])
    }

    @Test func lastResortTriesDisplaysThatLookDisconnected() {
        // E.g. the built-in display switched off but no longer recognised as built-in, so it
        // looks like an unplugged external.
        let misdetected = Display(id: 1, key: laptopKey, name: "Display", isBuiltin: false,
                                  isActive: false, isConnected: false)
        // Nothing connected to switch on, so it goes straight to the last resort.
        #expect(summary(Policy.plan([misdetected], off: [], recoveryLevel: 0)) == ["on 1"])
        // With something connected, the last resort waits until level 2.
        let displays = [misdetected, studio(on: false)]
        #expect(summary(Policy.plan(displays, off: [], recoveryLevel: 1)) == ["on 2"])
        #expect(summary(Policy.plan(displays, off: [], recoveryLevel: 2)) == ["on 1", "on 2"])
    }

    @Test func lastResortNeverTouchesAClosedLid() {
        #expect(Policy.plan([laptop(lidOpen: false)], off: [], recoveryLevel: 5).isEmpty)
    }

    private func disablesLidSleep(_ displays: [Display], lidClosed: Bool = false, disabled: Bool = false) -> Bool {
        Policy.shouldDisableLidSleep(displays, lidClosed: lidClosed, currentlyDisabled: disabled)
    }

    @Test func disablesLidSleepWhileAnExternalIsPluggedInButOff() {
        #expect(disablesLidSleep([studio(on: false), laptop()]))
        #expect(!disablesLidSleep([studio(), laptop()]))
        #expect(!disablesLidSleep([studio(), laptop(on: false)]))
        #expect(!disablesLidSleep([studio(connected: false), laptop()]))
        // Another external display being on already keeps macOS in clamshell mode.
        #expect(!disablesLidSleep([studio(on: false), laptop(), other()]))
    }

    @Test func lidSleepStaysDisabledUntilTheLidOpens() {
        // Lid just closed, external not switched on yet.
        #expect(disablesLidSleep([studio(on: false), laptop(lidOpen: false)], lidClosed: true, disabled: true))
        // External now on with the lid still closed: keep it, or macOS starts a clamshell sleep.
        #expect(disablesLidSleep([studio(), laptop(lidOpen: false)], lidClosed: true, disabled: true))
        // ...but don't start disabling it for an ordinary lid close onto a display that was on.
        #expect(!disablesLidSleep([studio(), laptop(lidOpen: false)], lidClosed: true, disabled: false))
        // Lid open again with the external on: back on.
        #expect(!disablesLidSleep([studio(), laptop()], lidClosed: false, disabled: true))
        // External unplugged with the lid closed: back on, so the Mac sleeps.
        #expect(!disablesLidSleep([studio(connected: false), laptop(lidOpen: false)], lidClosed: true, disabled: true))
    }
}

@Suite struct MemoryTests {
    @Test func remembersPerSetup() {
        var memory = Memory()
        let open = [studio(), laptop()]
        memory.setOff([studioKey], in: open)
        #expect(memory.off(in: Setup(of: open)) == [studioKey])
        // Lid closed, or studio unplugged: different setups, nothing kept off.
        #expect(memory.off(in: Setup(of: [studio(), laptop(lidOpen: false)])).isEmpty)
        #expect(memory.off(in: Setup(of: [studio(connected: false), laptop()])).isEmpty)
    }

    @Test func setupIdentityIgnoresOnOffAndOrder() {
        var memory = Memory()
        memory.setOff([studioKey], in: [studio(), laptop()])
        #expect(memory.off(in: Setup(of: [laptop(on: false), studio(on: false)])) == [studioKey])
    }

    @Test func keepingNothingOffForgetsTheSetup() {
        var memory = Memory()
        memory.setOff([studioKey], in: [studio(), laptop()])
        memory.setOff([], in: [studio(), laptop()])
        #expect(memory.setups.isEmpty)
    }

    @Test func keepOnClearsADisplayFromEverySetup() {
        var memory = Memory()
        memory.setOff([laptopKey], in: [studio(), laptop()])
        memory.setOff([laptopKey], in: [other(), laptop()])
        memory.setOff([otherKey], in: [studio(), other(), laptop()])
        memory.keepOn(laptopKey)
        #expect(memory.setups.count == 1)
        #expect(memory.off(in: Setup(of: [studio(), other(), laptop()])) == [otherKey])
    }

    @Test func hashIsStableAndShort() {
        #expect(studioKey.hashed == studioKey.hashed)
        #expect(studioKey.hashed != laptopKey.hashed)
        #expect(studioKey.hashed.count == 12)
    }
}

@Suite struct MemoryStoreTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(component: "dispctl-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func writesReadableJSONWithoutSerials() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MemoryStore(url: directory.appending(components: "dispctl", "config.json"))
        try store.update { $0.setOff([studioKey], in: [studio(), laptop()]) }

        let text = try String(contentsOf: store.url, encoding: .utf8)
        #expect(text.contains("\"name\" : \"Studio Display XDR\""))
        #expect(text.contains("\"on\" : false"))
        #expect(text.contains(studioKey.hashed))
        #expect(!text.contains(String(studioKey.serial)))
        #expect(try store.read().off(in: Setup(of: [studio(), laptop()])) == [studioKey])
    }

    @Test func writesThroughASymlink() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let real = directory.appending(component: "dotfiles-config.json")
        let link = directory.appending(component: "config.json")
        try Data("{\"setups\":[]}".utf8).write(to: real)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        try MemoryStore(url: link).update { $0.setOff([studioKey], in: [studio(), laptop()]) }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == real.path)
        #expect(try MemoryStore(url: real).read().setups.count == 1)
    }

    @Test func refusesToOverwriteAnUnreadableFile() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(component: "config.json")
        try Data("{ not json".utf8).write(to: url)
        let store = MemoryStore(url: url)

        #expect(throws: MemoryError.self) { try store.update { $0 = Memory() } }
        #expect(try String(contentsOf: url, encoding: .utf8) == "{ not json")
        // The watchdog's view: nothing remembered, so everything on.
        #expect(store.load().setups.isEmpty)
    }
}

@Suite struct RefusalTests {
    @Test func theLastDisplayOnStaysOn() {
        #expect(Policy.refusal(toSwitchOff: studio(), in: [studio(), laptop(lidOpen: false)], off: [],
                               watchdogRunning: true) == .lastDisplayOn)
        // The other display is kept off, so it wouldn't come on to take over.
        #expect(Policy.refusal(toSwitchOff: studio(), in: [studio(), laptop(on: false)], off: [laptopKey],
                               watchdogRunning: true) == .lastDisplayOn)
    }

    @Test func anotherDisplayThatWouldComeOnIsEnough() {
        // Off right now, but not kept off: switching the studio off switches it on first.
        #expect(Policy.refusal(toSwitchOff: studio(), in: [studio(), other(on: false)], off: [],
                               watchdogRunning: false) == nil)
    }

    @Test func theBuiltinNeedsTheWatchdog() {
        #expect(Policy.refusal(toSwitchOff: laptop(), in: [studio(), laptop()], off: [],
                               watchdogRunning: false) == .needsWatchdog)
        #expect(Policy.refusal(toSwitchOff: laptop(), in: [studio(), laptop()], off: [],
                               watchdogRunning: true) == nil)
    }
}

@Suite struct StatusTests {
    private func status(_ displays: [Display], off: Set<DisplayKey> = [], watchdog: Bool = true,
                        configError: String? = nil) -> Status {
        var memory = Memory()
        memory.setOff(off, in: displays)
        return Status(displays: displays, memory: memory, watchdog: watchdog, lidClosed: false,
                      configError: configError)
    }

    @Test func listsTheSetupBuiltinFirst() {
        let status = status([other(), studio(connected: false), laptop()])
        #expect(status.displays.map(\.id) == [1, 3])
        #expect(status.setup == "Built-in Display + Other")
        #expect(status.switchable)
        #expect(!self.status([studio(), laptop(lidOpen: false)]).switchable)
    }

    @Test func describesEachDisplay() {
        let status = status([studio(on: false), laptop()], off: [studioKey])
        let studio = status.displays[1]
        #expect(studio.key == studioKey.hashed)
        #expect(!studio.on && studio.state == "off" && studio.keptOff && !studio.locked)
        let laptop = status.displays[0]
        #expect(laptop.builtin && laptop.on && laptop.state == "on" && !laptop.keptOff)
        // The studio is kept off, so the built-in display is the last one on.
        #expect(laptop.locked)
    }

    @Test func lockedIsWhatToggleWouldRefuse() {
        #expect(status([studio(), laptop()], watchdog: true).displays.map(\.locked) == [false, false])
        #expect(status([studio(), laptop()], watchdog: false).displays.map(\.locked) == [true, false])
        // On but kept off, while the watchdog switches the laptop on and it off: toggle switches
        // it on in this setup, which always works.
        #expect(status([studio(), laptop(on: false)], off: [studioKey]).displays.map(\.locked) == [false, false])
        // The only display in the setup.
        #expect(status([studio(), laptop(lidOpen: false)]).displays.map(\.locked) == [true])
    }

    @Test func writesEveryKeyNullIncluded() throws {
        let json = try JSONSerialization.jsonObject(with: status([studio(), laptop()]).json()) as! [String: Any]
        #expect(Set(json.keys) == ["setup", "watchdog", "lid-closed", "switchable", "config-error", "displays"])
        #expect(json["config-error"] is NSNull)
        let display = (json["displays"] as! [[String: Any]])[0]
        #expect(Set(display.keys) == ["id", "key", "name", "builtin", "main", "on", "state", "kept-off", "locked"])

        let broken = try JSONSerialization.jsonObject(with: status([studio()], configError: "bad").json()) as! [String: Any]
        #expect(broken["config-error"] as? String == "bad")
    }

    @Test func oneLineUnlessPretty() throws {
        let status = status([studio(), laptop()])
        #expect(!String(decoding: try status.json(), as: UTF8.self).contains("\n"))
        #expect(String(decoding: try status.json(pretty: true), as: UTF8.self).contains("\n"))
    }
}
