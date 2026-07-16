import Foundation

public struct ProcessArguments: Equatable, Sendable {
    public var executablePath: String
    /// Full argv, including argv[0].
    public var arguments: [String]

    public init(executablePath: String, arguments: [String]) {
        self.executablePath = executablePath
        self.arguments = arguments
    }
}

/// Decodes the undocumented KERN_PROCARGS2 blob layout:
///
///     int32 argc | exec_path\0 | \0 padding | argv[0]\0 … argv[argc-1]\0 | env…
///
/// Kept pure and byte-oriented so the layout can be tested without spawning
/// processes. Every malformed shape returns nil rather than a partial result —
/// a half-parsed argv would silently mis-identify a process.
public enum ProcArgsParser {
    public static func parse(_ data: Data) -> ProcessArguments? {
        let bytes = [UInt8](data)
        guard bytes.count > 4 else { return nil }

        let argc = Int32(littleEndian: bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard argc >= 0 else { return nil }

        var i = 4
        let pathStart = i
        while i < bytes.count, bytes[i] != 0 { i += 1 }
        guard i < bytes.count else { return nil }  // exec path never terminated
        let executablePath = String(decoding: bytes[pathStart..<i], as: UTF8.self)

        // The kernel pads with a run of NULs of unspecified length before argv[0].
        while i < bytes.count, bytes[i] == 0 { i += 1 }

        var arguments: [String] = []
        arguments.reserveCapacity(Int(argc))
        while arguments.count < Int(argc) {
            guard i < bytes.count else { return nil }  // truncated mid-argv
            let start = i
            while i < bytes.count, bytes[i] != 0 { i += 1 }
            guard i < bytes.count else { return nil }  // argument never terminated
            arguments.append(String(decoding: bytes[start..<i], as: UTF8.self))
            i += 1  // step over the NUL
        }

        return ProcessArguments(executablePath: executablePath, arguments: arguments)
    }
}
