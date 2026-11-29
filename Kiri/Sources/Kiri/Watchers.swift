import CoreServices
import Foundation

/// Watches a project folder for saved files (FSEvents) and calls back, debounced.
/// Ignores build output, caches and VCS folders so test runs don't retrigger themselves.
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let onChange: () -> Void
    private var pending: DispatchWorkItem?
    private static let ignoredFolders: Set<String> = [".git", ".build", "node_modules", "__pycache__", ".pytest_cache", "dist",
                                                      "build", "target", ".swiftpm", "DerivedData", ".venv", "venv", ".idea", ".vscode"]

    /// True for build output, caches and editor junk, including the folders themselves.
    static func isIgnored(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        if let last = parts.last, last == ".DS_Store" || last.hasSuffix("~") || last.hasSuffix(".swp") { return true }
        return parts.contains { ignoredFolders.contains($0) }
    }

    private let root: String
    /// FSEvents says /private/var/…, Foundation says /var/…: compare them the same way.
    static func plain(_ path: String) -> String {
        var p = path.hasSuffix("/") ? String(path.dropLast()) : path
        if p.hasPrefix("/private/") { p = String(p.dropFirst("/private".count)) }
        return p
    }

    init?(folder: URL, onChange: @escaping () -> Void) {
        self.onChange = onChange
        self.root = folder.resolvingSymlinksInPath().path
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let cb: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let me = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            // judge only the part inside the project: a project kept in ~/build/… or ~/dist/… still counts
            let root = FolderWatcher.plain(me.root) + "/"
            let relevant = list.prefix(count).contains { p in
                let path = FolderWatcher.plain(p)
                return !FolderWatcher.isIgnored(path.hasPrefix(root) ? String(path.dropFirst(root.count)) : path)
            }
            if relevant { me.schedule() }
        }
        guard let s = FSEventStreamCreate(nil, cb, &ctx, [folder.path] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents)) else { return nil }
        stream = s
        FSEventStreamSetDispatchQueue(s, DispatchQueue.main)
        FSEventStreamStart(s)
    }

    private func schedule() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.onChange() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    deinit {
        pending?.cancel()
        if let s = stream { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s) }
    }
}

/// Failed terminal commands, reported by a small zsh hook that appends lines to a file Kiri watches.
/// Line format: <exit code>\t<working directory>\t<command>
final class TerminalWatcher {
    struct Failure { let code: Int; let dir: String; let command: String }

    static let support: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Kiri")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    static let eventsFile = support.appendingPathComponent("terminal-events.log")
    static let hookFile = support.appendingPathComponent("kiri-hook.zsh")
    static let sourceLine = "[ -f \"$HOME/Library/Application Support/Kiri/kiri-hook.zsh\" ] && source \"$HOME/Library/Application Support/Kiri/kiri-hook.zsh\"  # Kiri terminal watching"

    static let hookScript = """
    # Kiri: tell the owl when a terminal command fails (exit code, folder, command). Nothing else is sent.
    kiri_preexec() { KIRI_LAST_CMD="$1"; }
    kiri_precmd() {
      local kiri_status=$?
      # commands that look like they hold a password or token are never written down
      case "${KIRI_LAST_CMD:l}" in
        *token*|*secret*|*password*|*passwd*|*api_key*|*apikey*|*api-key*|*bearer*|*authorization*|*credential*|*private_key*) KIRI_LAST_CMD="" ;;
      esac
      if [[ -n "$KIRI_LAST_CMD" && $kiri_status -ne 0 && $kiri_status -ne 130 ]]; then
        printf '%s\\t%s\\t%s\\n' "$kiri_status" "$PWD" "${KIRI_LAST_CMD//$'\\n'/ }" >> "$HOME/Library/Application Support/Kiri/terminal-events.log"
      fi
      KIRI_LAST_CMD=""
    }
    autoload -Uz add-zsh-hook
    add-zsh-hook preexec kiri_preexec
    add-zsh-hook precmd kiri_precmd
    """

    static var isInstalled: Bool {
        let rc = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zshrc")
        return (try? String(contentsOf: rc, encoding: .utf8))?.contains("kiri-hook.zsh") ?? false
    }

    /// Writes the hook file and adds one `source` line to ~/.zshrc (only when the user clicks to do so).
    static func install() throws {
        try hookScript.write(to: hookFile, atomically: true, encoding: .utf8)
        let rc = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zshrc")
        var text = (try? String(contentsOf: rc, encoding: .utf8)) ?? ""
        if !text.contains("kiri-hook.zsh") {
            if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
            text += "\n\(sourceLine)\n"
            try text.write(to: rc, atomically: true, encoding: .utf8)
        }
    }

    private var source: DispatchSourceFileSystemObject?
    private var offset: UInt64 = 0
    private let onFailure: (Failure) -> Void

    private let file: URL

    init(file: URL = TerminalWatcher.eventsFile, onFailure: @escaping (Failure) -> Void) {
        self.onFailure = onFailure
        self.file = file
        let fm = FileManager.default
        if !fm.fileExists(atPath: file.path) { fm.createFile(atPath: file.path, contents: nil) }
        // keep an installed hook up to date (it now skips commands that look like they hold secrets)
        if file == Self.eventsFile, Self.isInstalled, (try? String(contentsOf: Self.hookFile, encoding: .utf8)) != Self.hookScript {
            try? Self.hookScript.write(to: Self.hookFile, atomically: true, encoding: .utf8)
        }
        // Failed commands are private: don't keep old ones around, only watch for new ones.
        if let h = try? FileHandle(forWritingTo: file) { try? h.truncate(atOffset: 0); try? h.close() }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        offset = 0
        let fd = open(file.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend], queue: .main)
        src.setEventHandler { [weak self] in self?.readNew() }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
    }

    private func readNew() {
        guard let h = try? FileHandle(forReadingFrom: file) else { return }
        defer { try? h.close() }
        try? h.seek(toOffset: offset)
        let data = h.readDataToEndOfFile()
        offset += UInt64(data.count)
        // Clear what we've read so commands don't pile up on disk (the hook appends, so new lines still land).
        if let wh = try? FileHandle(forWritingTo: file) { try? wh.truncate(atOffset: 0); try? wh.close(); offset = 0 }
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let f = line.split(separator: "\t", maxSplits: 2).map(String.init)
            guard f.count == 3, let code = Int(f[0]) else { continue }
            onFailure(Failure(code: code, dir: f[1], command: Log.redact(f[2])))   // masked before Hoot shows it or sends it to Claude
        }
    }

    deinit { source?.cancel() }
}
