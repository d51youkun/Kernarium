// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GuestHostCore

/// Whether Andarium runs as a guest inside a LiveContainer-family host
/// (AppNext), and what that changes about the JIT.
///
/// The host runs the guest in its own process and, for a guest launched
/// with JIT, attaches a debugger running the universal script to that
/// process before the guest's code runs. The script serves the same
/// `brk #0xf00d` requests the runtime makes for StikDebug, so the JIT
/// itself needs nothing new; what differs is everything around it:
///
/// - The bundle ships `LCAppInfo.plist` with `isJITNeeded`, so the host
///   launches Andarium with JIT by default instead of waiting for the
///   person to find the per-app toggle.
/// - The external StikDebug call ("Turn on JIT") must not be offered: it
///   would open another app to attach to a bundle identifier that is not
///   installed standalone, while the host is the one that attaches.
/// - The built-in debugger's relaunch must not run: it relaunches by
///   bundle identifier, which a guest does not have as an installed app,
///   and a second attach would fight the host's.
/// - The automatic preparation at open is deferred to the first start.
///   Preparing at open answers the script and sends the detach command,
///   which ends the host's JIT session before Windows (QEMU) can make
///   its own request of the same script; starting Android or Windows
///   first lets that engine be the one the session serves.
///
/// Detection is the environment the host sets for a guest: `LC_HOME_PATH`
/// is the host's home, `HOME` is the guest container's. A standalone
/// launch has no `LC_HOME_PATH`; the host itself has both equal.
nonisolated enum AppNextHosting {
    /// The guest runs inside a LiveContainer-family host.
    static var isHosted: Bool {
        isHosted(environment: ProcessInfo.processInfo.environment)
    }

    static func isHosted(environment: [String: String]) -> Bool {
        guard let hostHome = environment["LC_HOME_PATH"], !hostHome.isEmpty,
            let home = environment["HOME"], !home.isEmpty
        else { return false }
        return home != hostHome
    }

    /// Home's JIT status while hosted: the same states, with the step
    /// naming the host's toggle instead of StikDebug, and the attached
    /// state saying the session is ready for the first start rather than
    /// preparation being under way (it is deferred on purpose, above).
    static func look(for status: JitStatus) -> JitStatusLook {
        switch status.state {
        case .active:
            return .active
        case .preparing:
            return JitStatusLook(
                symbol: "bolt.fill", tone: .on, title: JitStatusLook.onTitle,
                step: String(
                    localized: "Launched with AppNext JIT. It turns on when Android or Windows starts.",
                    table: "JIT",
                    comment: "Under JIT is on on Home while Andarium runs inside AppNext with its JIT session attached; the memory is prepared at the first start so the same session can serve Windows. AppNext and JIT are names and stay as they are."))
        case .off, .timedOut, .waiting:
            return JitStatusLook(
                symbol: "bolt.slash.fill", tone: .off, title: JitStatusLook.offTitle,
                step: String(
                    localized: "In AppNext, turn on Launch with JIT for Andarium, then reopen it.",
                    table: "JIT",
                    comment: "Under JIT is off on Home while Andarium runs inside AppNext without a JIT session. Launch with JIT is the name of AppNext's per-app toggle. AppNext and JIT are names and stay as they are."))
        case .needsReopen, .failed:
            return JitStatusLook(
                symbol: "exclamationmark.triangle.fill", tone: .attention,
                title: JitStatusLook.offTitle,
                step: String(
                    localized: "Close Andarium, then reopen it in AppNext with Launch with JIT on.",
                    table: "JIT",
                    comment: "Under JIT is off on Home while Andarium runs inside AppNext and this process cannot prepare JIT again. Launch with JIT is the name of AppNext's per-app toggle. AppNext and JIT are names and stay as they are."))
        }
    }
}
