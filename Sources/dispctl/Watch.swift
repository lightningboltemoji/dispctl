import CoreGraphics
import DispctlCore
import Foundation

/// `dispctl watch`: the status `list --json` prints, as one line of JSON on start and another
/// whenever it changes, for a bar to read. Each line is the whole status, so a reader that starts
/// late needs nothing earlier.
///
/// It only reads, and never switches a display: once a process completes a display configuration
/// itself, CoreGraphics stops updating its view of the displays (see `Watchdog.setEnabledInChild`),
/// and this would print the state it set from then on.
@MainActor
final class Watch {
    private static var shared: Watch?
    private var last: Data?
    private var checkPending = false
    private var timer: DispatchSourceTimer?

    func run() -> Never {
        Watch.shared = self
        // Display changes arrive at once. Saved setups (config.json, written by `on`/`off` and by
        // hand) and whether the watchdog is running are checked every second, as the watchdog
        // checks config.json; `launchctl print` takes about 5 ms.
        CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
            guard !flags.contains(.beginConfigurationFlag) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { Watch.shared?.checkSoon() }
            }
        }, nil)

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .seconds(1), leeway: .milliseconds(100))
        timer.setEventHandler { MainActor.assumeIsolated { Watch.shared?.check() } }
        timer.resume()
        self.timer = timer

        Watch.exitWhenReaderCloses()
        CFRunLoopRun()
        exit(0)
    }

    /// A reader that goes away (bario quitting or crashing, `| head -1`) would otherwise end this
    /// only at the next line written, by SIGPIPE, and that can be hours off, with a check every
    /// second until then. kqueue reports EOF on a pipe's or socket's writing end as soon as the
    /// reader closes. Edge-triggered, so an always-writable pipe doesn't spin.
    private static func exitWhenReaderCloses() {
        var info = stat()
        guard fstat(STDOUT_FILENO, &info) == 0,
              info.st_mode & S_IFMT == S_IFIFO || info.st_mode & S_IFMT == S_IFSOCK else { return }
        let queue = kqueue()
        guard queue >= 0 else { return }
        var change = kevent(ident: UInt(STDOUT_FILENO), filter: Int16(EVFILT_WRITE),
                            flags: UInt16(EV_ADD | EV_CLEAR), fflags: 0, data: 0, udata: nil)
        guard kevent(queue, &change, 1, nil, 0, nil) == 0 else { return }
        Thread.detachNewThread {
            var event = kevent()
            while true {
                let count = kevent(queue, nil, 0, &event, 1, nil)
                if count < 0, errno != EINTR { return }
                if count > 0, event.flags & UInt16(EV_EOF) != 0 { exit(0) }
            }
        }
    }

    /// A display change arrives as a burst of callbacks; let it settle, then check once.
    private func checkSoon() {
        guard !checkPending else { return }
        checkPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            MainActor.assumeIsolated {
                self.checkPending = false
                self.check()
            }
        }
    }

    private func check() {
        guard let line = try? currentStatus().json(), line != last else { return }
        last = line
        // write(2), not print: stdout to a pipe is block-buffered, and a line has to go out now.
        FileHandle.standardOutput.write(line + Data("\n".utf8))
    }
}
