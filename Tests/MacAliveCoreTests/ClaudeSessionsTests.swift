import Foundation
import Testing

@testable import MacAliveCore

/// Drives the resolver and scanner without touching the real disk, mirroring
/// `FakeProcessSource` in ProcessScannerTests.swift.
private struct FakeClaudeSessionFileSource: ClaudeSessionFileSource {
    var existingDirectories: Set<String> = []
    var subdirectoriesByPath: [String: [String]] = [:]
    var sessionFilesByPath: [String: [ClaudeSessionFile]] = [:]

    func directoryExists(atPath path: String) -> Bool {
        existingDirectories.contains(path)
    }

    func subdirectories(ofPath path: String) -> [String] {
        subdirectoriesByPath[path] ?? []
    }

    func sessionFiles(inPath path: String) -> [ClaudeSessionFile] {
        sessionFilesByPath[path] ?? []
    }
}

@Suite("ClaudeProjectPathResolver")
struct ClaudeProjectPathResolverTests {
    // The case named in the brief: a literal dash inside a real folder name
    // is indistinguishable from a path separator by string shape alone. The
    // naive replacement (dash -> "/") gives
    // /Volumes/SSD/Projects/taekwondo/management/system, which is wrong —
    // only consulting the filesystem for the longest existing segment at
    // each step recovers the real directory.
    @Test("prefers the longest existing segment over the naive dash split")
    func resolvesLiteralDashInFolderName() {
        let source = FakeClaudeSessionFileSource(existingDirectories: [
            "/Volumes",
            "/Volumes/SSD",
            "/Volumes/SSD/Projects",
            "/Volumes/SSD/Projects/taekwondo-management-system",
        ])

        let resolved = ClaudeProjectPathResolver.resolve(
            mangled: "-Volumes-SSD-Projects-taekwondo-management-system", fileSystem: source)

        #expect(resolved == "/Volumes/SSD/Projects/taekwondo-management-system")
    }

    @Test("resolves a plain path with no literal dashes")
    func resolvesPlainPath() {
        let source = FakeClaudeSessionFileSource(existingDirectories: [
            "/Users",
            "/Users/m4",
        ])

        let resolved = ClaudeProjectPathResolver.resolve(mangled: "-Users-m4", fileSystem: source)

        #expect(resolved == "/Users/m4")
    }

    // Deleted project, or a project on a volume that isn't mounted right
    // now — routine on this machine, since MacAlive itself lives on an
    // external SSD. Nothing on disk matches at all, so the resolver must
    // still produce a plausible path rather than crash or return nothing.
    @Test("falls back to a best-effort naive path when nothing on disk matches")
    func fallsBackWhenNothingExists() {
        let source = FakeClaudeSessionFileSource(existingDirectories: [])

        let resolved = ClaudeProjectPathResolver.resolve(
            mangled: "-Volumes-SSD-Projects-MacAlive", fileSystem: source)

        #expect(resolved == "/Volumes/SSD/Projects/MacAlive")
    }

    // The realistic version of the above: /Volumes always exists (it's a
    // standing macOS mount point), but the external SSD under it does not
    // when unmounted. Resolution must succeed as far as the disk agrees,
    // then fall back to the naive split only for the unresolvable remainder.
    @Test("falls back only for the remainder once resolution runs out of disk evidence")
    func fallsBackPartway() {
        let source = FakeClaudeSessionFileSource(existingDirectories: [
            "/Volumes"
        ])

        let resolved = ClaudeProjectPathResolver.resolve(
            mangled: "-Volumes-SSD-Projects-MacAlive", fileSystem: source)

        #expect(resolved == "/Volumes/SSD/Projects/MacAlive")
    }

    // A literal double dash in a folder name (e.g. "a--b") must not collapse
    // during tokenization. `split(separator:)` with the default
    // omittingEmptySubsequences: true would fold the two dashes into one
    // token boundary and lose the fact that there were two of them, so the
    // resolver would probe for "a-b" (a different, wrong directory) instead
    // of "a--b".
    @Test("preserves a literal double dash in a folder name")
    func resolvesLiteralDoubleDashInFolderName() {
        let source = FakeClaudeSessionFileSource(existingDirectories: [
            "/Users",
            "/Users/m4",
            "/Users/m4/a--b",
        ])

        let resolved = ClaudeProjectPathResolver.resolve(
            mangled: "-Users-m4-a--b", fileSystem: source)

        #expect(resolved == "/Users/m4/a--b")
    }

    // A trailing dash in a folder name is the same information-loss hazard
    // at the end of a token instead of the middle: omitting empty
    // subsequences would silently drop it.
    @Test("preserves a trailing dash in a folder name")
    func resolvesTrailingDashInFolderName() {
        let source = FakeClaudeSessionFileSource(existingDirectories: [
            "/Users",
            "/Users/m4",
            "/Users/m4/foo-",
        ])

        let resolved = ClaudeProjectPathResolver.resolve(
            mangled: "-Users-m4-foo-", fileSystem: source)

        #expect(resolved == "/Users/m4/foo-")
    }

    // Nothing on disk matches at all, and the tail contains consecutive
    // dashes. The fallback still must not silently collapse the double dash
    // the way `omittingEmptySubsequences: true` would: joining the
    // preserved empty token back in reproduces the doubled separator
    // ("a//b") rather than folding it to a single one ("a/b"), which would
    // be indistinguishable from a differently-named directory.
    @Test("falls back gracefully for a name with consecutive dashes when nothing on disk matches")
    func fallsBackWithConsecutiveDashes() {
        let source = FakeClaudeSessionFileSource(existingDirectories: [])

        let resolved = ClaudeProjectPathResolver.resolve(
            mangled: "-Users-m4-a--b", fileSystem: source)

        #expect(resolved == "/Users/m4/a//b")
    }
}

@Suite("ClaudeSession display path")
struct ClaudeSessionDisplayPathTests {
    @Test("abbreviates the home directory prefix to ~")
    func abbreviatesHomePrefix() {
        let session = ClaudeSession(
            id: "abc", projectPath: "/Users/m4/MacAlive", lastActive: Date())

        #expect(session.displayPath(home: "/Users/m4") == "~/MacAlive")
    }

    @Test("abbreviates the home directory itself to just ~")
    func abbreviatesHomeItself() {
        let session = ClaudeSession(id: "abc", projectPath: "/Users/m4", lastActive: Date())

        #expect(session.displayPath(home: "/Users/m4") == "~")
    }

    @Test("leaves a path outside the home directory unchanged")
    func leavesOutsidePathUnchanged() {
        let session = ClaudeSession(
            id: "abc", projectPath: "/Volumes/SSD/Projects/MacAlive", lastActive: Date())

        #expect(session.displayPath(home: "/Users/m4") == "/Volumes/SSD/Projects/MacAlive")
    }

    // Guards against a naive `hasPrefix(home)` check, which would wrongly
    // abbreviate a sibling directory that merely starts with the same
    // characters as home (e.g. "/Users/m4-backup").
    @Test("does not abbreviate a sibling path that only shares home as a string prefix")
    func doesNotAbbreviateStringPrefixSibling() {
        let session = ClaudeSession(id: "abc", projectPath: "/Users/m4-backup", lastActive: Date())

        #expect(session.displayPath(home: "/Users/m4") == "/Users/m4-backup")
    }
}

@Suite("ClaudeSessionScanner")
struct ClaudeSessionScannerTests {
    @Test("lists sessions from every project directory, most recently active first")
    func listsSessionsSortedByRecency() {
        let root = "/home/.claude/projects"
        let older = Date(timeIntervalSince1970: 1_000)
        let newer = Date(timeIntervalSince1970: 2_000)
        let newest = Date(timeIntervalSince1970: 3_000)

        let source = FakeClaudeSessionFileSource(
            existingDirectories: [],
            subdirectoriesByPath: [
                root: ["-Users-m4-MacAlive", "-Volumes-SSD-Projects-Test"]
            ],
            sessionFilesByPath: [
                "\(root)/-Users-m4-MacAlive": [
                    ClaudeSessionFile(id: "session-a", modified: older),
                    ClaudeSessionFile(id: "session-b", modified: newest),
                ],
                "\(root)/-Volumes-SSD-Projects-Test": [
                    ClaudeSessionFile(id: "session-c", modified: newer)
                ],
            ])

        let scanner = ClaudeSessionScanner(source: source, projectsRoot: root)

        let sessions = scanner.scan()

        #expect(sessions.map(\.id) == ["session-b", "session-c", "session-a"])
    }

    @Test("returns nothing when the projects directory has no subdirectories")
    func emptyWhenNoProjects() {
        let scanner = ClaudeSessionScanner(
            source: FakeClaudeSessionFileSource(), projectsRoot: "/home/.claude/projects")

        #expect(scanner.scan().isEmpty)
    }
}
