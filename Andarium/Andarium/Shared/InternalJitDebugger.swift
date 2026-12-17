// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import Darwin
import Foundation
import GuestHostCore
import Network
#if canImport(JitBridgeFFI)
import JitBridgeFFI
#endif

/// Built-in JIT debugger and JIT self-test utility.
@MainActor
final class InternalJitDebugger: ObservableObject {
    static let shared = InternalJitDebugger()

    @Published private(set) var isPreparing: Bool = false
    @Published private(set) var lastResult: String?
    @Published private(set) var isReady: Bool = false
    @Published private(set) var testStatus: JitTestResult = .notTested
    /// Result of the engine-independent executable-memory probe below.
    @Published private(set) var memoryTestStatus: JitTestResult = .notTested
    /// Result of the most recent built-in JIT enablement attempt below.
    @Published private(set) var jitEnableStatus: JitTestResult = .notTested

    enum JitTestResult: Equatable {
        case notTested
        case running
        case passed(String)
        case interpreterOnly(String)
        case failed(String)
    }

    private init() {}

    /// Whether the built-in debugger is available (pairing file exists).
    var isAvailable: Bool {
        JitPairingManager.shared.activePairing?.isValid ?? false
    }

    /// Checks via sysctl if P_TRACED is currently set on this process.
    nonisolated static func isProcessTraced() -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        let rc = sysctl(&mib, 4, &info, &size, nil, 0)
        guard rc == 0 else { return false }
        return (info.kp_proc.p_flag & P_TRACED) != 0
    }

    /// Runs a safe JIT diagnostic test and reports whether JIT execution is active.
    func runJitSelfTest(runtimeTest: (() async -> JitAnswer)? = nil) async {
        testStatus = .running
        let traced = Self.isProcessTraced()
        let hasPairing = isAvailable

        if let runtimeTest {
            let answer = await runtimeTest()
            switch answer {
            case .ready:
                isReady = true
                testStatus = .passed("JIT テスト成功: 実行可能メモリの書き込みとネイティブ ARM64 命令の実行を確認しました。")
            case .noDebugger:
                isReady = false
                if hasPairing {
                    testStatus = .interpreterOnly("ペアリングファイルは検出済みですが、現在デバッガがプロセスにアタッチされていません (P_TRACED=0)。LocalDevVPN / StikDebug 等でアタッチするか、インタープリタモードで動作します。")
                } else {
                    testStatus = .interpreterOnly("デバッガ未接続 (P_TRACED=0): 現在はインタープリタモードで動作します。")
                }
            case .failed:
                isReady = false
                testStatus = .failed("JIT テスト失敗: 実行可能ページの作成またはテスト実行に失敗しました。")
            case .unsupported:
                isReady = false
                testStatus = .interpreterOnly("この環境（シミュレータ等）ではハードウェア JIT はサポートされていません。")
            case .otherSettings:
                isReady = false
                testStatus = .interpreterOnly("別のCPUまたはメモリ設定でJITが準備されています。アプリを開き直してください。")
            case .disabled:
                isReady = false
                testStatus = .interpreterOnly("JIT は現在オフに設定されています。")
            }
            return
        }

        // Fallback check when invoked without runtimeTest closure
        if traced {
            testStatus = .interpreterOnly("デバッガの接続のみ確認しました。JITコードの実行は未確認です。")
        } else if hasPairing {
            testStatus = .interpreterOnly("ペアリングファイル検出済み (P_TRACED=0): JIT を使うにはデバッガアタッチが必要です。")
        } else {
            testStatus = .interpreterOnly("デバッガ未接続・ペアリングファイル未設定 (インタープリタ動作)。")
        }
    }

    /// Enables JIT with the built-in debugger: the device relaunches this
    /// app suspended through its own DVT process-control service, the
    /// debug proxy attaches and detaches, and the relaunched process keeps
    /// running traced (P_TRACED), which is what permits JIT execution.
    /// Pairing alone never does this; this call is the missing attach step.
    func enableBuiltInJit() async {
        jitEnableStatus = .running
        // A debugger is already attached (AppNext's JIT session, StikDebug):
        // JIT is on for this process and a relaunch would only fight it.
        if Self.isProcessTraced() {
            isReady = true
            jitEnableStatus = .passed("既にデバッガが接続されています（AppNext の JIT / StikDebug 等）。この起動中は JIT が有効です。内蔵JITの再起動は不要です。")
            return
        }
        // Inside AppNext there is no standalone app to relaunch by bundle
        // identifier; the host's per-app toggle is the way in.
        if AppNextHosting.isHosted {
            jitEnableStatus = .failed("AppNext 内では内蔵JITの再起動は使えません。AppNext で Andarium の「JITで起動」をオンにして開き直してください（このビルドでは既定でオンです）。")
            return
        }
        guard let pairing = JitPairingManager.shared.activePairing, pairing.isValid else {
            jitEnableStatus = .failed("有効なペアリングファイルが登録されていません。先にペアリングファイルを取り込んでください。")
            return
        }
        guard let deviceIP = Self.wifiIPv4Address() else {
            jitEnableStatus = .failed("Wi-Fi の IPv4 アドレスを取得できませんでした。Wi-Fi に接続してから再試行してください。")
            return
        }
        guard let bundleID = Bundle.main.bundleIdentifier else {
            jitEnableStatus = .failed("このアプリの Bundle ID を取得できませんでした。")
            return
        }
        #if canImport(JitBridgeFFI)
        let pairingPath = pairing.fileURL.path
        let outcome: (rc: Int32, pid: UInt64, error: String) = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var result = JitBridgeJitResult()
                let rc = pairingPath.withCString { pathC in
                    deviceIP.withCString { ipC in
                        bundleID.withCString { bundleC in
                            jit_bridge_enable_jit(pathC, ipC, bundleC, &result)
                        }
                    }
                }
                let error = result.error.map { String(cString: $0) } ?? ""
                let pid = result.pid
                jit_bridge_jit_result_free(&result)
                continuation.resume(returning: (rc: rc, pid: pid, error: error))
            }
        }
        if outcome.rc == 0 {
            isReady = true
            jitEnableStatus = .passed("内蔵JITを有効化しました: デバイスが Andarium をデバッガ付きで再起動しました (PID \(outcome.pid))。この起動中は JIT が有効なはずです。共通 JIT テストで確認してください。")
        } else {
            jitEnableStatus = .failed(outcome.error.isEmpty ? "内蔵JITの有効化に失敗しました (\(outcome.rc))。" : outcome.error)
        }
        #else
        jitEnableStatus = .failed("このビルドには内蔵JIT有効化 (JitBridgeFFI) が含まれていません。")
        #endif
    }

    /// This device's Wi-Fi (en0) IPv4 address, used to reach the device's
    /// own lockdown/CoreDeviceProxy endpoint over the local network.
    nonisolated private static func wifiIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            guard let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            guard String(cString: interface.ifa_name) == "en0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let address = String(cString: host)
            if !address.isEmpty { return address }
        }
        return nil
    }

    /// Engine-independent JIT probe shared by the Android and Windows paths:
    /// allocate one MAP_JIT page, write a two-instruction ARM64 function
    /// (`mov w0, #42; ret`), flip it executable and call it. Passing proves
    /// only that this process may execute generated code right now; it does
    /// not prove either guest engine used JIT for a workload.
    ///
    /// The probe deliberately does not gate on `P_TRACED`: after the host's
    /// universal script has allocated the JIT region and detached (the
    /// AppNext launch flow), no debugger is attached any more, yet the
    /// allocated executable memory stays usable, and that is the state the
    /// Windows start has to judge. Where no JIT was ever granted, the
    /// executable `mmap` itself is refused and the probe reports that
    /// refusal instead of executing anything, so it fails cleanly rather
    /// than faulting.
    func runExecutableMemorySelfTest() {
        memoryTestStatus = .running
        let result = Self.probeExecutableMemory()
        memoryTestStatus = result.passed
            ? .passed("共通JITテスト成功: 生成した ARM64 コードを実行できました (戻り値 42)。")
            : .interpreterOnly("共通JITテスト: 実行可能メモリを使えませんでした（\(result.reason)）。")
    }

    nonisolated private static func runtimeSymbol<T>(_ name: String, as type: T.Type) -> T? {
        // RTLD_DEFAULT is ((void *)-2) on Darwin.
        guard let raw = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
        return unsafeBitCast(raw, to: T.self)
    }

    /// The probe's outcome: whether generated code ran, and when it did
    /// not, the step that refused and its errno, for the screens that gate
    /// on it (the Windows start, the JIT sheet's diagnosis).
    struct ExecutableMemoryProbe: Equatable, Sendable {
        var passed: Bool
        var reason: String
    }

    nonisolated static func probeExecutableMemory() -> ExecutableMemoryProbe {
        let size = Int(getpagesize())
        // MAP_JIT (0x0800) is not exposed to Swift as a named constant.
        let mapJit: Int32 = 0x0800
        // Ask for the executable mapping up front: a process that was
        // never granted JIT is refused here with an errno, which is the
        // clean failure. A process whose JIT region the script already
        // allocated (attached or since detached) is granted it, and the
        // write-protect toggle below is what makes the page writable.
        let addr = mmap(
            nil, size, PROT_READ | PROT_WRITE | PROT_EXEC,
            MAP_PRIVATE | MAP_ANON | mapJit, -1, 0)
        guard addr != MAP_FAILED, let addr else {
            return ExecutableMemoryProbe(
                passed: false,
                reason: "実行可能メモリの確保を拒否されました (errno \(errno))")
        }
        defer { munmap(addr, size) }

        // pthread_jit_write_protect_np is marked unavailable to Swift on
        // iOS and sys_icache_invalidate is not exposed in Swift's Darwin
        // overlay, so both are resolved at runtime instead of being
        // referenced directly.
        typealias WriteProtectFn = @convention(c) (Int32) -> Void
        typealias ICacheInvalidateFn = @convention(c) (UnsafeMutableRawPointer?, Int) -> Void
        guard let writeProtect = Self.runtimeSymbol("pthread_jit_write_protect_np", as: WriteProtectFn.self),
              let icacheInvalidate = Self.runtimeSymbol("sys_icache_invalidate", as: ICacheInvalidateFn.self)
        else {
            return ExecutableMemoryProbe(
                passed: false, reason: "JIT書き込み保護の切り替えを使えませんでした")
        }

        writeProtect(0)
        let words: [UInt32] = [0x5280_0540, 0xD65F_03C0]
        words.withUnsafeBytes { memcpy(addr, $0.baseAddress, $0.count) }
        writeProtect(1)
        icacheInvalidate(addr, size)

        typealias ProbeFn = @convention(c) () -> Int32
        let ran = unsafeBitCast(addr, to: ProbeFn.self)() == 42
        return ExecutableMemoryProbe(
            passed: ran,
            reason: ran ? "" : "生成したコードの実行結果が一致しませんでした")
    }

}
