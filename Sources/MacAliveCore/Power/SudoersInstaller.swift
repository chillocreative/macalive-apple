import Foundation

/// Outcome of running the single privileged shell command this file ever
/// issues. A plain `Bool` cannot distinguish the user dismissing the
/// standard macOS "administrator privileges" prompt (routine -- the user
/// declining, same as clicking Cancel on any auth dialog) from a genuine
/// failure (a corrupt install, a missing binary, `visudo` rejecting the
/// rule). Conflating those would either alarm the user over nothing or,
/// worse, train them to expect an error dialog every time they simply
/// change their mind.
public enum SudoersPrivilegedResult: Equatable, Sendable {
    case succeeded
    case cancelled
    case failed
}

/// The one privileged operation this file ever performs, behind a protocol so
/// tests never shell out to `osascript` and never see the real auth prompt.
/// Mirrors `PMSetRunning` in SleepOverride.swift.
public protocol SudoersPrivilegedRunning: Sendable {
    /// Runs `command` as root via
    /// `osascript -e 'do shell script "<command>" with administrator
    /// privileges'`, which produces the standard macOS auth prompt.
    /// `SudoersInstaller` only ever builds `command` from static strings and
    /// paths it generated itself (see `install()`/`remove()`) -- never from
    /// the username, which only ever reaches a sudoers *rule line*, not a
    /// shell string. See `SudoersInstaller.isSafeUsername` for why that
    /// split is what actually keeps this safe.
    func run(command: String) -> SudoersPrivilegedResult
}

/// The unprivileged filesystem facts/actions the installer needs, behind a
/// protocol so tests never touch a real temp file or `/etc`. Mirrors
/// `ClaudeSessionFileSource` in ClaudeSessions.swift.
public protocol SudoersFileSource: Sendable {
    /// Writes `contents` to a fresh file somewhere the current user can
    /// already write without escalation (e.g. a temp directory) and returns
    /// its path, or nil on failure. Never near `/etc` -- installing there is
    /// exactly the privileged step this file gates behind `visudo -c`.
    func writeTemporaryFile(contents: String) -> String?
    /// Best-effort cleanup of a path `writeTemporaryFile` returned. Failure
    /// here is not this file's problem to surface: an orphaned temp file is
    /// a minor leak, not a security or correctness issue, and is never
    /// reported as an install/remove failure.
    func removeTemporaryFile(atPath path: String)
    /// Whether `SudoersInstaller.ruleFilePath` currently exists. Reading
    /// this needs no privilege escalation: `/etc/sudoers.d` is
    /// world-readable/searchable (mode 0755) even though only root can
    /// write inside it.
    func ruleFileExists() -> Bool
}

/// Result of `install()`/`remove()`. `unsafeUsername` only ever comes from
/// `install()` -- `remove()` never touches the username at all.
public enum SudoersOperationResult: Equatable, Sendable {
    case succeeded
    case cancelled
    /// The username could not be safely represented as a sudoers rule line
    /// -- see `SudoersInstaller.isSafeUsername`. Nothing was written, not
    /// even a temp file, and the privileged runner was never called.
    case unsafeUsername
    case failed
}

/// Installs and removes the narrowly-scoped NOPASSWD sudoers rule that lets
/// `SleepOverride` (see that file) run `pmset -a disablesleep` as root
/// without prompting for a password on every agent start.
///
/// The rule this installs is exactly:
///
///     <username> ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1
///
/// Every property below exists because a sudoers rule is a standing local
/// root privilege-escalation grant if it's even slightly wrong:
///
///  - **Absolute paths only** (`/usr/bin/pmset`, `/usr/sbin/visudo`,
///    `/usr/bin/install`, `/bin/rm`) -- a bare command name is
///    `PATH`-dependent and therefore hijackable by anything that can put a
///    malicious binary earlier on the invoking shell's `PATH`.
///  - **Literal argument vectors only.** Both permitted `pmset` invocations
///    are spelled out in full in the rule text; nothing here ever
///    constructs a rule that lets the granted user pass arbitrary arguments
///    to `pmset` (which can do far more than toggle `disablesleep`) as root.
///  - **`visudo -c` is a hard gate before anything reaches
///    `/etc/sudoers.d`.** A malformed file there can break `sudo` for the
///    whole machine, including the `sudo` that would be needed to repair
///    it. See `install()` for how the gate is enforced structurally, not
///    just by convention.
///  - **The username is never interpolated into a shell string.** It only
///    ever appears inside the sudoers rule *file content*, which this
///    process writes directly via `SudoersFileSource` (no shell involved).
///    The one shell command this file does construct (`visudo -c -f ... &&
///    install ...`, or `rm -f ...`) is built entirely from a static rule
///    path and a self-generated temp-file path -- never from the username.
///    A username that can't be trusted even inside a plain sudoers rule
///    LINE (whitespace, a newline that could start a second directive,
///    quotes) is refused outright by `isSafeUsername` before anything is
///    written -- see its doc comment.
public struct SudoersInstaller: Sendable {
    /// The one file this installer ever writes to or removes from
    /// `/etc/sudoers.d`.
    public static let ruleFilePath = "/etc/sudoers.d/macalive"

    private let username: String
    private let privileged: any SudoersPrivilegedRunning
    private let fileSource: any SudoersFileSource

    public init(
        username: String = NSUserName(),
        privileged: any SudoersPrivilegedRunning = LiveSudoersPrivilegedRunner(),
        fileSource: any SudoersFileSource = LiveSudoersFileSource()
    ) {
        self.username = username
        self.privileged = privileged
        self.fileSource = fileSource
    }

    /// Whether the sudoers rule is currently installed.
    public func isInstalled() -> Bool {
        fileSource.ruleFileExists()
    }

    /// The exact sudoers rule line this installer would write for
    /// `username`, trailing newline included (every rule in a sudoers file
    /// ends its own line). Exposed as a pure function so its exact text can
    /// be asserted on directly, independent of the install machinery.
    public static func ruleText(username: String) -> String {
        "\(username) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1\n"
    }

    /// Reserved words / accounts that must never become the subject of the
    /// generated sudoers rule line, even though every character in them
    /// individually passes the allowlist below. Checked case-insensitively:
    /// nothing about the risk these two names carry depends on case, and
    /// there is no legitimate reason a real interactive macOS user account
    /// would be named either one.
    ///
    ///  - `ALL` is a built-in sudoers keyword (see `man sudoers`, "Other
    ///    special characters and reserved words"): in the user-spec
    ///    position it means "every user on the system", not a literal
    ///    username. `<username> ALL=(root) NOPASSWD: ...` with
    ///    `username == "ALL"` would install
    ///    `ALL ALL=(root) NOPASSWD: /usr/bin/pmset ...` -- a global
    ///    NOPASSWD grant to every account on the machine, not a
    ///    user-scoped one. This is the catastrophic case the brief for
    ///    this file calls out by name.
    ///  - `root` isn't a sudoers keyword and granting it this rule isn't a
    ///    privilege escalation (root can already run anything). It's
    ///    refused anyway as defense in depth: this installer only ever
    ///    expects to run as the interactive GUI user, so a `username` of
    ///    "root" reaching here would itself be a sign something upstream
    ///    (an environment lookup, a future caller) already went wrong, and
    ///    there's no legitimate reason to write a rule naming it.
    private static let reservedUsernames: Set<String> = ["all", "root"]

    /// Whether `name` can be trusted as the subject of a sudoers rule line.
    ///
    /// Real macOS account names are restricted by Directory Services to a
    /// conservative character set; this mirrors that rather than trying to
    /// quote or escape an arbitrary string into sudoers grammar, which has
    /// no quoting mechanism of its own for the user-spec field. In
    /// particular a newline could terminate the intended rule and start an
    /// entirely new directive on the next line -- `visudo -c` would
    /// happily accept that as two syntactically valid lines, so the gate
    /// against that has to live here, before the file is even written, not
    /// only in the syntax checker. Refusing is deliberately the answer for
    /// anything outside the safe set, per the brief for this file: a
    /// best-effort escape here is exactly the kind of "should be fine"
    /// reasoning that turns into a privilege-escalation hole.
    ///
    /// Passing the character allowlist below is necessary but not
    /// sufficient -- two further things have to be checked, because the
    /// allowlist only rules out *characters* sudoers gives special meaning
    /// to at arbitrary positions, not meaning that attaches to a whole
    /// token or to a token's first character:
    ///
    ///  1. **Reserved words.** The user-spec grammar (`man sudoers`, the
    ///     `User_List`/"reserved words" sections) gives special meaning to
    ///     a handful of *prefix* characters -- `!` (negation), `%`
    ///     (group), `%#`/`#` (uid, "followed by one or more digits"), `+`
    ///     (netgroup) -- and every one of them is already excluded by the
    ///     character allowlist, so `%group`/`#uid`/`+netgroup` syntax
    ///     can't be smuggled through no matter where in the string it
    ///     appears. But `ALL` is different: it's a reserved *word*, not a
    ///     prefixed form, and every one of its characters (`A`, `L`) is a
    ///     plain letter that the allowlist happily accepts. See
    ///     `reservedUsernames` above for why `ALL` and `root` are refused
    ///     by name.
    ///  2. **A leading character that isn't a letter.** The sudoers
    ///     grammar itself gives no special meaning to a leading `-` in the
    ///     user-spec position (verified against `man sudoers`: the only
    ///     prefix-significant characters there are `!`, `%`, `%#`/`#`, and
    ///     `+`, all already excluded above) -- so this isn't gated on a
    ///     sudoers-syntax risk the way (1) is. It's here because real
    ///     macOS account names always start with a letter, so requiring
    ///     that here is a legitimate narrowing of the safe set to match
    ///     what this function already claims to mirror, and it closes off
    ///     a leading `-`/digit/`_`/`.` as pure defense in depth against
    ///     `username` ever being passed as a bare argument to some other
    ///     command-line tool in the future (a leading `-` being read as an
    ///     option flag is a real, well-known bug class elsewhere in Unix
    ///     tooling, even though nothing in *this* file does that today).
    static func isSafeUsername(_ name: String) -> Bool {
        guard let first = name.first, first.isASCII, first.isLetter else { return false }
        guard
            name.allSatisfy({
                $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == ".")
            })
        else {
            return false
        }
        return !reservedUsernames.contains(name.lowercased())
    }

    /// Installs the sudoers rule, prompting once for administrator
    /// privileges. Order matters and must not be reshuffled:
    ///
    ///  1. Refuse outright if `username` isn't safe (see
    ///     `isSafeUsername`) -- before writing anything at all.
    ///  2. Write the rule to a temp file this user can already write
    ///     without escalation.
    ///  3. Run `visudo -c -f <temp>` and `install -m 0440 <temp>
    ///     <ruleFilePath>` as ONE privileged shell command, joined by `&&`.
    ///     That `&&` is the hard gate: if `visudo` rejects the file, the
    ///     shell never reaches `install`, so nothing lands in
    ///     `/etc/sudoers.d` -- structurally, not just by convention. Both
    ///     steps run inside the same `osascript` call (not two separate
    ///     escalations) so there is exactly one auth prompt and the
    ///     smallest possible window between validating the file's content
    ///     and installing that same file.
    ///  4. Always clean up the temp file, success or failure.
    @discardableResult
    public func install() -> SudoersOperationResult {
        guard Self.isSafeUsername(username) else { return .unsafeUsername }

        guard let tempPath = fileSource.writeTemporaryFile(contents: Self.ruleText(username: username))
        else {
            return .failed
        }
        defer { fileSource.removeTemporaryFile(atPath: tempPath) }

        let command =
            "/usr/sbin/visudo -c -f \(Self.shellQuoted(tempPath)) && /usr/bin/install -m 0440 \(Self.shellQuoted(tempPath)) \(Self.shellQuoted(Self.ruleFilePath))"

        switch privileged.run(command: command) {
        case .succeeded: return .succeeded
        case .cancelled: return .cancelled
        case .failed: return .failed
        }
    }

    /// Removes the sudoers rule file, prompting once for administrator
    /// privileges. Required so the rule doesn't outlive the app being
    /// deleted -- Phase 5 wires this to an Uninstall button in Settings.
    @discardableResult
    public func remove() -> SudoersOperationResult {
        let command = "/bin/rm -f \(Self.shellQuoted(Self.ruleFilePath))"
        switch privileged.run(command: command) {
        case .succeeded: return .succeeded
        case .cancelled: return .cancelled
        case .failed: return .failed
        }
    }

    /// Single-quotes `value` for safe embedding in the one shell command
    /// this file builds, via the standard `'...'` + `'\''`-escape
    /// technique. Every value passed through this is a path this file
    /// generated itself (a temp-file path or the static `ruleFilePath`) --
    /// never the username -- but quoting stays in place as defense in
    /// depth against a future caller passing something less trusted.
    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// The real privileged operation, via `osascript`. Thin by design: verified
/// by hand, not unit tested, per project convention for OS wrappers (see
/// `LivePMSetRunner`).
public struct LiveSudoersPrivilegedRunner: SudoersPrivilegedRunning {
    public init() {}

    public func run(command: String) -> SudoersPrivilegedResult {
        // AppleScript string-literal escaping for embedding `command`
        // inside `do shell script "..."`: backslash first, then quote --
        // reversing the order would double-escape the backslashes just
        // introduced for the quotes.
        let escaped =
            command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        process.standardInput = FileHandle.nullDevice
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = FileHandle.nullDevice

        do {
            try process.run()
            // Read before waiting: the pipe's fixed-size buffer can fill
            // and deadlock the child process against this one otherwise.
            let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus != 0 else { return .succeeded }

            // macOS reports a dismissed administrator-privileges prompt as
            // AppleEvent error -128 ("User canceled."), which `do shell
            // script` always surfaces on stderr with that exact number in
            // parentheses. Anything else reaching this branch is a genuine
            // failure (bad command, missing binary, `visudo` rejecting the
            // rule, ...).
            //
            // This check is a string match against `osascript`'s CLI error
            // text, not a structured, contractual API -- the numeric
            // AppleEvent code is locale-stable (unlike the surrounding
            // English error message, which `osascript` does not promise to
            // keep byte-for-byte across OS versions), and shell exit codes
            // are 0-255 so they can never collide with -128, which is what
            // makes matching on "(-128)" safe today. But it is still
            // fragile in the sense that it depends on `osascript` continuing
            // to format this text the same way. If that ever breaks, the
            // structured alternative is to run the AppleScript via
            // `NSAppleScript` instead of shelling out to the `osascript`
            // binary: its `executeAndReturnError` gives back an error
            // dictionary with `NSAppleScript.errorNumber`, which is -128 on
            // cancellation as a typed value rather than text to be parsed
            // out of stderr.
            let stderr = String(data: stderrData, encoding: .utf8) ?? ""
            return stderr.contains("(-128)") ? .cancelled : .failed
        } catch {
            return .failed
        }
    }
}

/// The real filesystem, via `FileManager`. Thin by design: verified by hand,
/// not unit tested, per project convention (see `LiveSleepOverrideFileSource`).
public struct LiveSudoersFileSource: SudoersFileSource {
    public init() {}

    public func writeTemporaryFile(contents: String) -> String? {
        // A fresh, unpredictable name per call rather than a fixed one:
        // a fixed, guessable temp path in a world-writable directory
        // would let another local process pre-create it (e.g. as a
        // symlink) before this one writes to it.
        let path = NSTemporaryDirectory() + "macalive-sudoers-" + UUID().uuidString
        guard let data = contents.data(using: .utf8) else { return nil }
        // `createFile(atPath:contents:attributes:)` applies the 0600 mode
        // as part of creating the file, not as a second chmod afterward --
        // the latter would leave a brief window where the file exists at
        // the default (more permissive) umask before being tightened. Not
        // a security boundary against root itself (which reads it next,
        // via the privileged step) -- just keeps other local users from
        // reading the rule while it briefly sits in a shared temp directory.
        let created = FileManager.default.createFile(
            atPath: path, contents: data, attributes: [.posixPermissions: 0o600])
        return created ? path : nil
    }

    public func removeTemporaryFile(atPath path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }

    public func ruleFileExists() -> Bool {
        FileManager.default.fileExists(atPath: SudoersInstaller.ruleFilePath)
    }
}
