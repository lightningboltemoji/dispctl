import CoreGraphics
import Darwin

/// Private CoreGraphics (SkyLight) entry points, resolved at runtime so a future macOS that drops
/// them makes dispctl report an error instead of failing to launch.
enum PrivateAPI {
    /// Same shape as `CGGetOnlineDisplayList`, but also returns displays that are switched off,
    /// plus displays unplugged earlier in this login session.
    typealias GetDisplayList = @convention(c) (
        UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?
    ) -> CGError

    /// Adds "switch this display on/off" to a display configuration transaction.
    typealias ConfigureDisplayEnabled = @convention(c) (
        CGDisplayConfigRef?, CGDirectDisplayID, Bool
    ) -> CGError

    static let getDisplayList: GetDisplayList? = symbol("CGSGetDisplayList")
    static let configureDisplayEnabled: ConfigureDisplayEnabled? = symbol("CGSConfigureDisplayEnabled")

    private static func symbol<T>(_ name: String) -> T? {
        // RTLD_DEFAULT: search every loaded image. CoreGraphics is linked, and re-exports these from SkyLight.
        guard let pointer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }
}
