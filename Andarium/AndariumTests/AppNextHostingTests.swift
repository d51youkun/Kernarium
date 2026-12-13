// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import Andarium

/// Running as a guest inside a LiveContainer-family host (AppNext): the
/// environment the host sets, and Home's JIT words while hosted.
struct AppNextHostingTests {
    @Test func aGuestHomeBesideTheHostsIsHosted() {
        #expect(AppNextHosting.isHosted(environment: [
            "LC_HOME_PATH": "/var/mobile/Containers/Data/Application/HOST",
            "HOME": "/var/mobile/Containers/Data/Application/HOST/Documents/Data/Application/GUEST",
        ]))
    }

    @Test func aStandaloneLaunchIsNotHosted() {
        #expect(!AppNextHosting.isHosted(environment: [
            "HOME": "/var/mobile/Containers/Data/Application/APP",
        ]))
        #expect(!AppNextHosting.isHosted(environment: [:]))
    }

    /// The host itself carries `LC_HOME_PATH` equal to its own home; only a
    /// guest's container home differs from it.
    @Test func theHostItselfIsNotHosted() {
        #expect(!AppNextHosting.isHosted(environment: [
            "LC_HOME_PATH": "/var/mobile/Containers/Data/Application/HOST",
            "HOME": "/var/mobile/Containers/Data/Application/HOST",
        ]))
        #expect(!AppNextHosting.isHosted(environment: [
            "LC_HOME_PATH": "",
            "HOME": "/var/mobile/Containers/Data/Application/APP",
        ]))
    }

    /// Attached and deferred reads as on, with the step naming the first
    /// start; nothing attached names the host's toggle, not StikDebug.
    @Test func theHostedLookNamesTheHost() {
        var attached = JitStatus(available: true)
        attached.read(debuggerAttached: true, guest: nil, memoryFitsGuest: false)
        let attachedLook = AppNextHosting.look(for: attached)
        #expect(attachedLook.tone == .on)
        #expect(attachedLook.step?.contains("AppNext") == true)

        let idle = JitStatus(available: true)
        let idleLook = AppNextHosting.look(for: idle)
        #expect(idleLook.tone == .off)
        #expect(idleLook.step?.contains("AppNext") == true)
        #expect(idleLook.step?.contains("StikDebug") != true)
        #expect(!idleLook.opensGuide)
    }
}
