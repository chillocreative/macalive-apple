import Foundation
import Testing

@testable import MacAliveCore

/// Records every command the installer asked to run as root, so a test can
/// assert on the exact string without ever letting it reach real `osascript`.
private final class FakeSudoersPrivilegedRunner: SudoersPrivilegedRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _commands: [String] = []
    private var _result: SudoersPrivilegedResult = .succeeded
    var commands: [String] { lock.withLock { _commands } }
    var result: SudoersPrivilegedResult {
        get { lock.withLock { _result } }
        set { lock.withLock { _result = newValue } }
    }

    func run(command: String) -> SudoersPrivilegedResult {
        lock.withLock { _commands.append(command) }
        return result
    }
}

private final class FakeSudoersFileSource: SudoersFileSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _writtenContents: [String] = []
    private var _removedPaths: [String] = []
    private var _writeSucceeds = true
    private var _ruleExists = false
    /// Fixed rather than freshly generated -- these tests only need to
    /// assert what path was passed to the privileged runner and what was
    /// cleaned up afterward, not exercise real uniqueness generation (that
    /// lives in `LiveSudoersFileSource`, verified by hand per convention).
    let tempPath = "/fake/tmp/macalive-sudoers-test"

    var writtenContents: [String] { lock.withLock { _writtenContents } }
    var removedPaths: [String] { lock.withLock { _removedPaths } }
    var writeSucceeds: Bool {
        get { lock.withLock { _writeSucceeds } }
        set { lock.withLock { _writeSucceeds = newValue } }
    }
    var ruleExists: Bool {
        get { lock.withLock { _ruleExists } }
        set { lock.withLock { _ruleExists = newValue } }
    }

    func writeTemporaryFile(contents: String) -> String? {
        lock.withLock { _writtenContents.append(contents) }
        return writeSucceeds ? tempPath : nil
    }

    func removeTemporaryFile(atPath path: String) {
        lock.withLock { _removedPaths.append(path) }
    }

    func ruleFileExists() -> Bool { ruleExists }
}

@Suite("SudoersInstaller")
struct SudoersInstallerTests {
    private func makeInstaller(
        username: String = "alice",
        privileged: FakeSudoersPrivilegedRunner? = nil,
        fileSource: FakeSudoersFileSource? = nil
    ) -> (SudoersInstaller, FakeSudoersPrivilegedRunner, FakeSudoersFileSource) {
        let p = privileged ?? FakeSudoersPrivilegedRunner()
        let f = fileSource ?? FakeSudoersFileSource()
        return (
            SudoersInstaller(username: username, privileged: p, fileSource: f), p, f
        )
    }

    // MARK: - Rule text

    @Test("the generated rule text is exactly the expected string, with the absolute binary path and both literal argument vectors")
    func ruleTextIsExact() {
        let expected =
            "alice ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1\n"
        #expect(SudoersInstaller.ruleText(username: "alice") == expected)
    }

    @Test("the rule embeds whatever username it's given, not a hardcoded name")
    func ruleTextEmbedsGivenUsername() {
        #expect(SudoersInstaller.ruleText(username: "bob").hasPrefix("bob ALL=(root)"))
        #expect(!SudoersInstaller.ruleText(username: "bob").contains("m4"))
    }

    // MARK: - Unsafe usernames refuse outright

    @Test(
        "usernames containing whitespace, shell metacharacters, or newlines are refused before anything is written or run",
        arguments: [
            "ali ce", "ali\nce", "ali;rm -rf /", "ali$(whoami)", "ali`whoami`", "ali\"ce",
            "ali'ce", "ali\\ce", "", "ali/ce", "ali\tce",
        ])
    func unsafeUsernamesAreRefused(username: String) {
        let (installer, privileged, fileSource) = makeInstaller(username: username)

        let result = installer.install()

        #expect(result == .unsafeUsername)
        #expect(privileged.commands.isEmpty, "an unsafe username must never reach the privileged runner")
        #expect(
            fileSource.writtenContents.isEmpty,
            "an unsafe username must never even be written to a temp file")
    }

    @Test(
        "sudoers reserved words and structurally risky usernames are refused before anything is written or run, even though every individual character passes the allowlist",
        arguments: [
            // "ALL" in the user-spec position is the sudoers reserved word
            // meaning "every user on the system" -- checked
            // case-insensitively since the risk doesn't depend on case.
            "ALL", "all", "All",
            // Not a sudoers-syntax hole (root already has full privileges),
            // but refused as defense in depth: this installer only expects
            // to run as the interactive GUI user.
            "root", "Root",
            // A leading character that isn't a letter -- real macOS
            // account names always start with a letter, so this narrows
            // the safe set to match, and incidentally forecloses a
            // leading "-" ever being read as a CLI option flag by some
            // future caller.
            "-alice", "-", "1alice", "_alice", ".alice",
        ])
    func reservedAndStructurallyRiskyUsernamesAreRefused(username: String) {
        let (installer, privileged, fileSource) = makeInstaller(username: username)

        let result = installer.install()

        #expect(result == .unsafeUsername)
        #expect(privileged.commands.isEmpty, "an unsafe username must never reach the privileged runner")
        #expect(
            fileSource.writtenContents.isEmpty,
            "an unsafe username must never even be written to a temp file")
    }

    @Test(
        "usernames using only the characters real macOS account names allow are accepted",
        arguments: ["alice", "john.doe", "john_doe", "john-doe", "user123"])
    func safeUsernamesAreAccepted(username: String) {
        let (installer, privileged, _) = makeInstaller(username: username)

        let result = installer.install()

        #expect(result == .succeeded)
        #expect(privileged.commands.count == 1)
    }

    // MARK: - Install: the visudo gate

    @Test("install builds one shell command with an absolute visudo path gating an absolute install path via &&")
    func installCommandShapeGatesInstallBehindVisudo() {
        let (installer, privileged, fileSource) = makeInstaller(username: "alice")

        _ = installer.install()

        let expected =
            "/usr/sbin/visudo -c -f '\(fileSource.tempPath)' && /usr/bin/install -m 0440 '\(fileSource.tempPath)' '/etc/sudoers.d/macalive'"
        #expect(privileged.commands == [expected])
    }

    @Test("the rule is written to the temp file before the privileged command runs")
    func ruleContentsAreWhatGetsWritten() {
        let (installer, _, fileSource) = makeInstaller(username: "alice")

        _ = installer.install()

        #expect(fileSource.writtenContents == [SudoersInstaller.ruleText(username: "alice")])
    }

    @Test(
        "visudo failing (surfaced as the privileged command failing) aborts the install -- nothing is written to /etc/sudoers.d"
    )
    func visudoFailureAbortsInstall() {
        let (installer, privileged, fileSource) = makeInstaller(username: "alice")
        privileged.result = .failed
        fileSource.ruleExists = false

        let result = installer.install()

        #expect(result == .failed)
        #expect(!fileSource.ruleExists, "nothing must have been installed to /etc/sudoers.d")
    }

    @Test("a temp-file write failure aborts before ever calling the privileged runner")
    func writeFailureNeverReachesPrivilegedRunner() {
        let (installer, privileged, fileSource) = makeInstaller(username: "alice")
        fileSource.writeSucceeds = false

        let result = installer.install()

        #expect(result == .failed)
        #expect(privileged.commands.isEmpty)
    }

    @Test("the temp file is cleaned up after a successful install")
    func tempFileCleanedUpAfterSuccess() {
        let (installer, _, fileSource) = makeInstaller(username: "alice")

        _ = installer.install()

        #expect(fileSource.removedPaths == [fileSource.tempPath])
    }

    @Test("the temp file is cleaned up even after a failed install")
    func tempFileCleanedUpAfterFailure() {
        let (installer, privileged, fileSource) = makeInstaller(username: "alice")
        privileged.result = .failed

        _ = installer.install()

        #expect(fileSource.removedPaths == [fileSource.tempPath])
    }

    // MARK: - Cancellation is distinct from failure

    @Test("the user cancelling the auth prompt during install is reported distinctly from a failure")
    func installCancellationIsDistinctFromFailure() {
        let (installer, privileged, _) = makeInstaller(username: "alice")
        privileged.result = .cancelled

        let result = installer.install()

        #expect(result == .cancelled)
        #expect(result != .failed)
    }

    @Test("the user cancelling the auth prompt during remove is reported distinctly from a failure")
    func removeCancellationIsDistinctFromFailure() {
        let (installer, privileged, _) = makeInstaller(username: "alice")
        privileged.result = .cancelled

        let result = installer.remove()

        #expect(result == .cancelled)
        #expect(result != .failed)
    }

    // MARK: - Remove

    @Test("remove runs an absolute-path rm against exactly the sudoers rule file")
    func removeCommandShape() {
        let (installer, privileged, _) = makeInstaller(username: "alice")

        _ = installer.remove()

        #expect(privileged.commands == ["/bin/rm -f '/etc/sudoers.d/macalive'"])
    }

    @Test("remove reports success when the privileged command succeeds")
    func removeSucceeds() {
        let (installer, _, _) = makeInstaller(username: "alice")

        #expect(installer.remove() == .succeeded)
    }

    @Test("remove reports failure honestly when the privileged command fails")
    func removeReportsFailure() {
        let (installer, privileged, _) = makeInstaller(username: "alice")
        privileged.result = .failed

        #expect(installer.remove() == .failed)
    }

    // MARK: - is-installed

    @Test("isInstalled reports true when the rule file is present")
    func isInstalledTrue() {
        let (installer, _, fileSource) = makeInstaller(username: "alice")
        fileSource.ruleExists = true

        #expect(installer.isInstalled())
    }

    @Test("isInstalled reports false when the rule file is absent")
    func isInstalledFalse() {
        let (installer, _, fileSource) = makeInstaller(username: "alice")
        fileSource.ruleExists = false

        #expect(!installer.isInstalled())
    }
}
