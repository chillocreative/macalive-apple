import Darwin
import Foundation

/// The OS facts the scanner needs, behind a protocol so the staging logic can be
/// tested without spawning processes.
public protocol ProcessSource: Sendable {
    func pids() -> [pid_t]
    func uid(of pid: pid_t) -> uid_t?
    /// nil when argv is unreadable — another user's process, or one that exited
    /// between the listing and now. Both are routine.
    func arguments(of pid: pid_t) -> ProcessArguments?
}

/// Finds running agents by reading argv for every process this user owns.
///
/// It deliberately does NOT pre-filter on the kernel's command name, tempting as
/// that is. `p_comm` is the basename of the *executed file*, which for Claude Code
/// is its version number ("2.1.210") because ~/.local/bin/claude execs a
/// version-named binary. Only argv still carries "claude". Any name-based gate
/// silently misses the very agents this app exists for.
///
/// Measured cost of reading argv for all ~440 processes: ~8 ms, once every 5 s.
/// That is the price of correctness here, and it is small.
public struct ProcessScanner: ProcessScanning {
    private let registry: AgentRegistry
    private let source: any ProcessSource
    private let uid: uid_t
    private let selfPID: pid_t

    public init(
        registry: AgentRegistry = AgentRegistry(),
        source: any ProcessSource = DarwinProcessSource(),
        uid: uid_t = getuid(),
        selfPID: pid_t = getpid()
    ) {
        self.registry = registry
        self.source = source
        self.uid = uid
        self.selfPID = selfPID
    }

    public func scan() -> [DetectedAgent] {
        source.pids()
            .filter { $0 > 0 && $0 != selfPID }
            .compactMap { pid -> DetectedAgent? in
                // The uid check is not just a filter: KERN_PROCARGS2 only ever
                // succeeds for our own processes anyway.
                guard source.uid(of: pid) == uid,
                    let arguments = source.arguments(of: pid),
                    let rule = registry.match(
                        executablePath: arguments.executablePath, argv: arguments.arguments)
                else { return nil }

                let invoked = arguments.arguments.first ?? arguments.executablePath
                return DetectedAgent(
                    pid: pid, ruleID: rule.id, name: rule.name,
                    command: (invoked as NSString).lastPathComponent)
            }
    }
}

/// The real syscalls. Thin by design: verified by hand, not unit tested.
public struct DarwinProcessSource: ProcessSource {
    public init() {}

    public func pids() -> [pid_t] {
        let byteCount = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard byteCount > 0 else { return [] }

        // Headroom: processes can appear between sizing and reading.
        let capacity = Int(byteCount) / MemoryLayout<pid_t>.stride + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let written = pids.withUnsafeMutableBufferPointer {
            proc_listpids(
                UInt32(PROC_ALL_PIDS), 0, $0.baseAddress,
                Int32($0.count * MemoryLayout<pid_t>.stride))
        }
        guard written > 0 else { return [] }
        return Array(pids.prefix(Int(written) / MemoryLayout<pid_t>.stride))
    }

    public func uid(of pid: pid_t) -> uid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_uid
    }

    public func arguments(of pid: pid_t) -> ProcessArguments? {
        guard let blob = Self.procArgs(pid: pid) else { return nil }
        return ProcArgsParser.parse(blob)
    }

    /// `kern.argmax` is fixed for the life of the boot.
    static let argMax: Int32? = {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&mib, 2, &value, &size, nil, 0) == 0, value > 0 else { return nil }
        return value
    }()

    static func procArgs(pid: pid_t) -> Data? {
        guard let argMax else { return nil }

        // +32 bytes of slack: the kernel can over-read past argmax. Real bug,
        // and cheaper to pad around than to argue with.
        var buffer = [UInt8](repeating: 0, count: Int(argMax) + 32)
        var length = Int(argMax)
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]

        // Fails with EINVAL (not EPERM) for other users' processes and for
        // processes that exited between the listing and now — both expected.
        let ok = buffer.withUnsafeMutableBytes { raw in
            sysctl(&mib, 3, raw.baseAddress, &length, nil, 0) == 0
        }
        guard ok, length > 0 else { return nil }
        return Data(buffer.prefix(length))
    }
}
