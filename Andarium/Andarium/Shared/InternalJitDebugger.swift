// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import Darwin
import Foundation
import Network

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

    /// Engine-independent JIT probe shared by the Android and Windows paths:
    /// allocate one MAP_JIT page, write a two-instruction ARM64 function
    /// (`mov w0, #42; ret`), flip it executable and call it. Passing proves
    /// only that this process may execute generated code right now; it does
    /// not prove either guest engine used JIT for a workload.
    func runExecutableMemorySelfTest() {
        memoryTestStatus = .running
        memoryTestStatus = Self.probeExecutableMemory()
            ? .passed("共通JITテスト成功: 生成した ARM64 コードを実行できました (戻り値 42)。")
            : .interpreterOnly("共通JITテスト: 実行可能メモリを使えませんでした。デバッガ未接続時は想定内です (P_TRACED=\(Self.isProcessTraced() ? 1 : 0))。")
    }

    nonisolated private static func runtimeSymbol<T>(_ name: String, as type: T.Type) -> T? {
        // RTLD_DEFAULT is ((void *)-2) on Darwin.
        guard let raw = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
        return unsafeBitCast(raw, to: T.self)
    }

    nonisolated private static func probeExecutableMemory() -> Bool {
        // Executing a freshly written page on an untraced device process
        // would fault instead of failing cleanly, so the call is made only
        // where JIT is permitted: a traced process, the Simulator or macOS.
        #if !targetEnvironment(simulator) && os(iOS)
        guard isProcessTraced() else { return false }
        #endif
        let size = Int(getpagesize())
        // MAP_JIT (0x0800) is not exposed to Swift as a named constant.
        let mapJit: Int32 = 0x0800
        let addr = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | mapJit, -1, 0)
        guard addr != MAP_FAILED, let addr else { return false }
        defer { munmap(addr, size) }

        // pthread_jit_write_protect_np is marked unavailable to Swift on
        // iOS and sys_icache_invalidate is not exposed in Swift's Darwin
        // overlay, so both are resolved at runtime instead of being
        // referenced directly.
        typealias WriteProtectFn = @convention(c) (Int32) -> Void
        typealias ICacheInvalidateFn = @convention(c) (UnsafeMutableRawPointer?, Int) -> Void
        guard let writeProtect = Self.runtimeSymbol("pthread_jit_write_protect_np", as: WriteProtectFn.self),
              let icacheInvalidate = Self.runtimeSymbol("sys_icache_invalidate", as: ICacheInvalidateFn.self)
        else { return false }

        writeProtect(0)
        let words: [UInt32] = [0x5280_0540, 0xD65F_03C0]
        words.withUnsafeBytes { memcpy(addr, $0.baseAddress, $0.count) }
        writeProtect(1)
        icacheInvalidate(addr, size)

        typealias ProbeFn = @convention(c) () -> Int32
        return unsafeBitCast(addr, to: ProbeFn.self)() == 42
    }

}
