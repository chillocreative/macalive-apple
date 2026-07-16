import Foundation

/// The filesystem facts the path resolver and session lister need, behind a
/// protocol so both stay pure and testable without touching the real disk.
/// Mirrors `ProcessSource` in ProcessScanner.swift.
public protocol ClaudeSessionFileSource: Sendable {
    /// True when `path` exists and is a directory. This is the only fact
    /// `ClaudeProjectPathResolver` needs: every step of its resolution is a
    /// yes/no question about one candidate path.
    func directoryExists(atPath path: String) -> Bool

    /// Immediate subdirectory names of `path` — one per Claude Code project,
    /// each still in mangled form. Empty if `path` doesn't exist, and
    /// equally empty if it exists but can't be read (e.g. permission
    /// denied) — the live implementation swallows both cases silently via
    /// `try?`.
    func subdirectories(ofPath path: String) -> [String]

    /// Every `.jsonl` file directly inside `path`, one per session. Empty if
    /// `path` doesn't exist, and equally empty if it exists but can't be
    /// read (e.g. permission denied) — the live implementation swallows
    /// both cases silently via `try?`.
    func sessionFiles(inPath path: String) -> [ClaudeSessionFile]
}

/// One `.jsonl` transcript file: `id` is its name with the extension
/// stripped (the session id Claude Code generated), `modified` is its mtime
/// (when the session was last active).
public struct ClaudeSessionFile: Equatable, Sendable {
    public var id: String
    public var modified: Date

    public init(id: String, modified: Date) {
        self.id = id
        self.modified = modified
    }
}

/// A single Claude Code session: one `.jsonl` file under
/// `~/.claude/projects/<mangled-cwd>/`.
public struct ClaudeSession: Equatable, Sendable, Identifiable {
    public var id: String
    /// Absolute path, already resolved from the mangled directory name by
    /// `ClaudeProjectPathResolver` — never the mangled form itself.
    public var projectPath: String
    public var lastActive: Date

    public init(id: String, projectPath: String, lastActive: Date) {
        self.id = id
        self.projectPath = projectPath
        self.lastActive = lastActive
    }

    /// Abbreviates the home-directory prefix to `~`, Finder/shell style.
    /// Requires an exact directory-boundary match (`home` or `home/...`) so
    /// a sibling that merely shares `home` as a string prefix — e.g.
    /// "/Users/m4-backup" against home "/Users/m4" — is left alone.
    public func displayPath(home: String) -> String {
        if projectPath == home { return "~" }
        guard projectPath.hasPrefix(home + "/") else { return projectPath }
        return "~" + projectPath.dropFirst(home.count)
    }
}

/// Reconstructs a project's absolute path from Claude Code's mangled
/// directory name, e.g. `-Volumes-SSD-Projects-MacAlive`.
///
/// The mangling (path separators replaced with dashes) is lossy: a dash in
/// the mangled name may be a literal separator, or it may be a literal dash
/// that was already in the folder's real name. Naive replacement gets
/// `-Volumes-SSD-Projects-taekwondo-management-system` wrong — it would
/// split "taekwondo-management-system" into three folders that don't exist.
/// The only way to disambiguate is to ask the filesystem, so this resolver
/// walks the dash-separated tokens from the root and, at each step, prefers
/// the longest run of remaining tokens whose joined name exists on disk as
/// the next path component before trying a shorter one.
public enum ClaudeProjectPathResolver {
    public static func resolve(mangled: String, fileSystem: any ClaudeSessionFileSource) -> String {
        // Every mangled name observed on this machine starts with a dash
        // standing in for the leading "/" of an absolute path.
        let withoutLeadingDash = mangled.hasPrefix("-") ? mangled.dropFirst() : Substring(mangled)
        // omittingEmptySubsequences must be false: a literal double dash or
        // a trailing dash in a real folder name produces an empty token
        // between/after the delimiters. Dropping those empty tokens (the
        // default) would fold "a--b" and "a-b" into the same token list,
        // making them indistinguishable — exactly the information loss this
        // resolver exists to avoid. Keeping the empty tokens lets
        // `joined(separator: "-")` below reconstruct the original dash
        // count for both the existence check and the fallback.
        var remaining = withoutLeadingDash.split(separator: "-", omittingEmptySubsequences: false)
            .map(String.init)
        var resolved = ""

        while !remaining.isEmpty {
            // Worst case this is O(n^2) filesystem calls (n tokens, and for
            // each of the up-to-n remaining positions we probe up to n
            // candidate lengths). That's fine in practice: n is the number
            // of dash-separated components in a real filesystem path, which
            // stays small (tens, not thousands) for anything a developer
            // would `cd` into, so the absolute call count never gets large
            // enough to matter.
            guard
                let matchLength = stride(from: remaining.count, through: 1, by: -1)
                    .first(where: { length in
                        fileSystem.directoryExists(
                            atPath: resolved + "/" + remaining.prefix(length).joined(separator: "-"))
                    })
            else {
                // Nothing under `resolved` matches any prefix of what's left:
                // the project was deleted, or it lives on a volume that
                // isn't mounted right now — routine on this machine, since
                // MacAlive itself lives on an external SSD. A dash here is
                // indistinguishable from a separator without disk evidence,
                // so fall back to one token per path segment for the rest.
                // That's only a guess, but it keeps the path plausible
                // instead of losing the remainder entirely.
                resolved += "/" + remaining.joined(separator: "/")
                remaining = []
                break
            }
            resolved += "/" + remaining.prefix(matchLength).joined(separator: "-")
            remaining.removeFirst(matchLength)
        }

        return resolved.isEmpty ? "/" : resolved
    }
}

/// Lists Claude Code sessions from `~/.claude/projects`, most recently
/// active first. Read-only and on-demand: no file watching, no parsing of
/// `.jsonl` contents (those files reach 1.4 MB; the filename and mtime are
/// all this needs).
public struct ClaudeSessionScanner: Sendable {
    private let source: any ClaudeSessionFileSource
    private let projectsRoot: String

    public init(
        source: any ClaudeSessionFileSource = LiveClaudeSessionFileSource(),
        projectsRoot: String = NSHomeDirectory() + "/.claude/projects"
    ) {
        self.source = source
        self.projectsRoot = projectsRoot
    }

    public func scan() -> [ClaudeSession] {
        source.subdirectories(ofPath: projectsRoot)
            .flatMap { mangled -> [ClaudeSession] in
                let projectPath = ClaudeProjectPathResolver.resolve(
                    mangled: mangled, fileSystem: source)
                return source.sessionFiles(inPath: projectsRoot + "/" + mangled)
                    .map { file in
                        ClaudeSession(
                            id: file.id, projectPath: projectPath, lastActive: file.modified)
                    }
            }
            .sorted { $0.lastActive > $1.lastActive }
    }
}

/// The real filesystem, via `FileManager`. Thin by design: verified by hand,
/// not unit tested, per project convention for OS wrappers (see
/// `DarwinProcessSource`).
public struct LiveClaudeSessionFileSource: ClaudeSessionFileSource {
    public init() {}

    public func directoryExists(atPath path: String) -> Bool {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        return exists && isDirectory.boolValue
    }

    public func subdirectories(ofPath path: String) -> [String] {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: path) else {
            return []
        }
        return entries.filter { directoryExists(atPath: path + "/" + $0) }
    }

    public func sessionFiles(inPath path: String) -> [ClaudeSessionFile] {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: path) else {
            return []
        }
        return entries.compactMap { entry in
            guard entry.hasSuffix(".jsonl") else { return nil }
            let fullPath = path + "/" + entry
            guard
                let attributes = try? FileManager.default.attributesOfItem(atPath: fullPath),
                let modified = attributes[.modificationDate] as? Date
            else { return nil }
            return ClaudeSessionFile(id: String(entry.dropLast(".jsonl".count)), modified: modified)
        }
    }
}
