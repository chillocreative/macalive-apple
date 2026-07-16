import Foundation
import Testing

@testable import MacAliveCore

/// Builds a synthetic KERN_PROCARGS2 blob with the layout the kernel emits:
///   int32 argc | exec_path\0 | \0 padding | argv[0]\0 … argv[argc-1]\0 | env…
private func makeBlob(
    argc: Int32,
    execPath: String,
    argv: [String],
    padding: Int = 3,
    env: [String] = []
) -> Data {
    var data = Data()
    withUnsafeBytes(of: argc.littleEndian) { data.append(contentsOf: $0) }
    data.append(contentsOf: Array(execPath.utf8))
    data.append(0)
    data.append(contentsOf: [UInt8](repeating: 0, count: padding))
    for arg in argv {
        data.append(contentsOf: Array(arg.utf8))
        data.append(0)
    }
    for entry in env {
        data.append(contentsOf: Array(entry.utf8))
        data.append(0)
    }
    return data
}

@Suite("ProcArgsParser")
struct ProcArgsParserTests {
    @Test("reads the executable path and full argv")
    func parsesPathAndArgv() {
        let blob = makeBlob(
            argc: 3,
            execPath: "/usr/local/bin/node",
            argv: ["node", "/opt/claude/cli.js", "--resume"])

        let parsed = ProcArgsParser.parse(blob)

        #expect(parsed?.executablePath == "/usr/local/bin/node")
        #expect(parsed?.arguments == ["node", "/opt/claude/cli.js", "--resume"])
    }

    @Test("stops at argc and does not leak environment variables into argv")
    func stopsAtArgcIgnoringEnvironment() {
        let blob = makeBlob(
            argc: 1,
            execPath: "/usr/bin/claude",
            argv: ["claude"],
            env: ["PATH=/usr/bin", "ANTHROPIC_API_KEY=secret"])

        let parsed = ProcArgsParser.parse(blob)

        #expect(parsed?.arguments == ["claude"])
    }

    @Test("handles a blob with no padding between exec path and argv[0]")
    func handlesZeroPadding() {
        let blob = makeBlob(argc: 1, execPath: "/usr/bin/claude", argv: ["claude"], padding: 0)

        let parsed = ProcArgsParser.parse(blob)

        #expect(parsed?.executablePath == "/usr/bin/claude")
        #expect(parsed?.arguments == ["claude"])
    }

    @Test("handles arbitrarily long NUL padding")
    func handlesLongPadding() {
        let blob = makeBlob(argc: 1, execPath: "/usr/bin/claude", argv: ["claude"], padding: 15)

        #expect(ProcArgsParser.parse(blob)?.arguments == ["claude"])
    }

    @Test("argc of zero yields an empty argv rather than nil")
    func zeroArgc() {
        let blob = makeBlob(argc: 0, execPath: "/usr/bin/claude", argv: [])

        let parsed = ProcArgsParser.parse(blob)

        #expect(parsed?.executablePath == "/usr/bin/claude")
        #expect(parsed?.arguments == [])
    }

    @Test("rejects a blob too short to hold argc")
    func rejectsTruncatedHeader() {
        #expect(ProcArgsParser.parse(Data([1, 0])) == nil)
    }

    @Test("rejects a blob that is truncated mid-argv")
    func rejectsTruncatedArgv() {
        var blob = makeBlob(argc: 3, execPath: "/usr/bin/claude", argv: ["claude", "--resume"])
        blob = blob.prefix(blob.count - 1)

        #expect(ProcArgsParser.parse(blob) == nil)
    }

    @Test("rejects a blob whose exec path is never NUL-terminated")
    func rejectsUnterminatedExecPath() {
        var data = Data()
        withUnsafeBytes(of: Int32(1).littleEndian) { data.append(contentsOf: $0) }
        data.append(contentsOf: Array("/usr/bin/claude".utf8))

        #expect(ProcArgsParser.parse(data) == nil)
    }

    @Test("rejects a negative argc")
    func rejectsNegativeArgc() {
        let blob = makeBlob(argc: -1, execPath: "/usr/bin/claude", argv: ["claude"])

        #expect(ProcArgsParser.parse(blob) == nil)
    }
}
