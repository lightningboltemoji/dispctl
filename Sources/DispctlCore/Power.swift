import IOKit
import IOKit.ps

public enum Power {
    /// IOPMrootDomain user client, opened on first use and kept, so a signal handler can use it
    /// without allocating anything.
    nonisolated(unsafe) private static var connection: io_connect_t = 0

    /// RootDomainUserClient's kPMSetClamshellSleepState (xnu iokit/IOKit/pwr_mgt/IOPMLibDefs.h).
    private static let setClamshellSleepState: UInt32 = 12

    /// Whether closing the lid puts the Mac to sleep. With it disabled, closing the lid only switches
    /// the built-in display off, so the Mac stays awake and unlocked while the watchdog switches an
    /// external display on.
    ///
    /// This is kernel state (IOPMrootDomain's clamshell sleep mask), the same switch powerd uses. It
    /// outlives the process that set it, and can't be read back: whoever disables lid sleep must
    /// enable it again. Only a reboot resets it otherwise.
    @discardableResult
    public static func setLidSleepDisabled(_ disabled: Bool) -> IOReturn {
        if connection == 0 {
            let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
            guard root != 0 else { return kIOReturnNotFound }
            defer { IOObjectRelease(root) }
            let opened = IOServiceOpen(root, mach_task_self_, 0, &connection)
            guard opened == kIOReturnSuccess else { return opened }
        }
        var input: UInt64 = disabled ? 1 : 0
        return IOConnectCallScalarMethod(connection, setClamshellSleepState, &input, 1, nil, nil)
    }

    /// `setLidSleepDisabled(false)` for signal handlers: a single Mach message on the connection
    /// opened earlier, no allocation. Does nothing if lid sleep was never touched.
    public static func enableLidSleepFromSignalHandler() -> Bool {
        guard connection != 0 else { return false }
        var input: UInt64 = 0
        return IOConnectCallScalarMethod(connection, setClamshellSleepState, &input, 1, nil, nil) == kIOReturnSuccess
    }

    public static var isOnACPower: Bool {
        IOPSGetTimeRemainingEstimate() == kIOPSTimeRemainingUnlimited
    }
}
