import Foundation

/// Anything else on the Mac: Claude writes a short AppleScript or shell script, Kiri checks it, shows it
/// to you word for word and runs it only after you press Run. Scripts that only look things up run
/// straight away (Kiri decides that itself; it doesn't take Claude's word for it), and a few things are
/// never run at all: admin rights, passwords and the keychain, erasing disks, piping downloads into a shell.
///   KIRI_ACTION {"action":"mac_script","lang":"applescript","script":"…","does":"Turn on dark mode","report":false}
enum MacScript {
    enum Verdict: Equatable { case runNow, ask(warning: String?), blocked(String) }

    nonisolated static func review(lang: String, script: String) -> Verdict {
        guard !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .blocked("The script was empty.") }
        guard script.count <= 4000 else { return .blocked("That script is too long for me to check safely.") }
        // tabs, runs of spaces and line breaks can't be used to slip past the checks
        let s = script.lowercased().replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
        // ...and neither can quotes or backslashes ("Application\ Support", s"u"do, r'm')
        let bare = s.replacingOccurrences(of: #"[\\"']"#, with: "", options: .regularExpression)
        if let why = forbidden.first(where: { rule in [s, bare].contains { $0.range(of: rule.0, options: .regularExpression) != nil } })?.1 { return .blocked(why) }
        let readOnly = lang == "shell" ? shellReadsOnly(script) : appleScriptReadsOnly(s)
        if readOnly { return .runNow }
        return .ask(warning: warning(for: s))
    }

    /// Things Kiri never runs, whatever Claude says (regexes over the lowercased script, spaces squeezed).
    /// A second line of defence: anything that changes the Mac is shown to you and needs Run anyway.
    static let cmdStart = #"(?:^|[\s;|&(`'"/=])"#
    static let shells = #"(?:sh|bash|zsh|dash|ksh|fish|csh|tcsh|python[0-9.]*|perl|ruby|node|php|osascript|source|eval)"#
    static let wholeFolders = #"(?:/|/\*|~|~/|~/\*|\$\{?home\}?/?\*?|\.\.?/?\*?|\*|/(?:users(?:/[^/\s"']+)?|system|library|applications|private|usr|bin|sbin|etc|var|volumes(?:/[^/\s"']+)?)/?\*?)"#
    static let forbidden: [(String, String)] = [
        (cmdStart + #"(?:sudo|doas|su|pkexec|dscl|visudo)(?:\s|$)"#, "It needs administrator rights."),
        (#"administrator privileges"#, "It needs administrator rights."),
        (#"\|\s*(?:\S*/)?(?:env\s+)?"# + shells + #"\b"#, "It pipes something into a program that runs code."),
        (#"<\(|\$\(\s*(?:curl|wget)|`\s*(?:curl|wget)"#, "It runs downloaded code."),
        (cmdStart + #"(?:sh|bash|zsh|dash|ksh)\s+(?:-\w+\s+)*(?:/tmp/|/private/tmp/|https?:)"#, "It runs a downloaded script."),
        (cmdStart + #"rm\s+(?:(?:-{1,2}[a-z-]+|--)\s+)*["']?"# + wholeFolders + #"["']?(?:\s|$|;|&|\|)"#, "That would delete a whole folder like your home folder or the disk."),
        (#"csrutil|spctl|nvram|tccutil|bless\s|systemsetup|kextload|launchctl\s+(?:bootout|unload|disable)\s+system"#, "It changes macOS security or system settings."),
        (#"diskutil\s+(?:erase|partition|apfs\s+delete|zerodisk|secureerase|reformat)|mkfs|newfs|\bdd\s+(?:if|of)=|asr\s+restore"#, "It would erase or overwrite a disk."),
        (#"security\s+(?:find|dump|delete|export|unlock|set)|keychain|login\.keychain"#, "It touches your saved passwords."),
        (#"\.ssh|id_rsa|id_ed25519|id_ecdsa|\.gnupg|\.aws|\.netrc|\.npmrc|\.pypirc|\.docker/config|\.kube/config|\.config/gh|\.git-credentials|credentials|\.env\b|_history|\.claude|application support/kiri|cookies|login data|keychains"#,
         "It touches passwords, keys, tokens or private history."),
        (#":\(\)\s*\{|chmod\s+(?:-r\s+)?[0-7]*777\s+/"#, "It could freeze or open up the whole Mac."),
    ]

    /// A highlighted line in the approval for the things that matter most.
    nonisolated static func warning(for s: String) -> String? {
        let sends = s.range(of: #"\bsend\b"#, options: .regularExpression) != nil
            && (s.contains("\"mail\"") || s.contains("\"messages\"") || s.contains("imessage"))
        if sends { return "✉️ This SENDS a message for real." }
        if s.range(of: #"(^|[\s;|&(])rm\s"#, options: .regularExpression) != nil || s.contains("-delete") { return "⚠️ This deletes files for good (not to the Trash)." }
        if s.contains("empty trash") { return "⚠️ This empties the Trash for good." }
        if s.range(of: #"\b(shut down|restart|log out)\b"#, options: .regularExpression) != nil { return "⚠️ This restarts, shuts down or logs out of the Mac." }
        if s.contains("curl") || s.contains("wget") || s.contains("http://") || s.contains("https://") { return "🌐 This talks to the internet." }
        if s.contains("killall") || s.range(of: #"\bkill\s"#, options: .regularExpression) != nil { return "⚠️ This force-quits apps (unsaved work is lost)." }
        if s.range(of: #"\b(mail|messages|notes|contacts|calendar|reminders|photos)\b"#, options: .regularExpression) != nil { return "🔒 This reads or changes your personal data." }
        return nil
    }

    // MARK: What runs without asking (deliberately small; when unsure, ask)

    /// AppleScript runs without asking only when it just looks at apps whose answers aren't private
    /// (which apps are open, the track playing, how many tabs) and reads no content: no mail, messages,
    /// notes, page text, files, clipboard or system variables.
    static let quietApps: Set<String> = ["system events", "finder", "music", "spotify", "safari", "google chrome"]
    static let appleScriptChanges = [
        #"\bset\s+(?!\w+\s+to\b)"#, #"\b(delete|make|move|duplicate|quit|close|open|send|reply|forward|save|empty|eject|mount|reveal|select|activate|launch|run|load|print|import|export|convert|create|add|remove|restart|play|pause|stop|start|write|paste|update|reload|refresh|execute|click|perform|keystroke|display|say|beep|log out|shut down|sleep)\b"#,
        #"\bkey code\b"#, #"\bdo (shell script|javascript)\b"#, #"\bnext track\b"#, #"\bprevious track\b"#, #"\bopen location\b"#,
        // reading content, not just state
        #"\b(read|clipboard|source|text|contents?|value|values|properties|password|body|html|selection|attribute|framework|use|current application|path to)\b"#,
        #"«"#, #"application id"#, #"\bapp id\b"#, #"\bscript\b"#,
    ]

    nonisolated static func appleScriptReadsOnly(_ s: String) -> Bool {
        if appleScriptChanges.contains(where: { s.range(of: $0, options: .regularExpression) != nil }) { return false }
        guard let re = try? NSRegularExpression(pattern: #"\b(?:application|app)\s+"([^"]*)""#) else { return false }
        let apps = re.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { Range($0.range(at: 1), in: s).map { String(s[$0]) } }
        return apps.allSatisfy { quietApps.contains($0) }
    }

    /// Shell runs without asking only for one plain pipeline that starts with a system-info command
    /// (battery, disk space, Wi-Fi name, macOS version…) and filters it with grep/head/sort and the like.
    /// Nothing that opens files, no globs, variables, substitutions, redirects or separators.
    static let infoCommands: Set<String> = [
        "pmset", "networksetup", "system_profiler", "sw_vers", "uptime", "whoami", "hostname", "uname", "date", "cal",
        "vm_stat", "users", "w", "pwd", "df", "du", "ls", "sysctl", "top", "ipconfig", "scutil", "diskutil", "pgrep", "shortcuts", "ioreg",
    ]
    static let filterCommands: Set<String> = ["grep", "egrep", "head", "tail", "wc", "sort", "uniq", "cut", "tr"]

    nonisolated static func shellReadsOnly(_ script: String) -> Bool {
        guard let segments = plainPipeline(script), !segments.isEmpty else { return false }
        for (i, words) in segments.enumerated() {
            guard let cmd = words.first, !cmd.contains("/") else { return false }
            let rest = Array(words.dropFirst())
            if i == 0 || !filterCommands.contains(cmd) {
                guard infoCommands.contains(cmd), infoArgsOK(cmd, rest) else { return false }
            } else {
                guard filterArgsOK(cmd, rest) else { return false }
            }
        }
        return true
    }

    nonisolated static func infoArgsOK(_ cmd: String, _ a: [String]) -> Bool {
        let first = a.first ?? ""
        switch cmd {
        case "pmset": return first == "-g"
        case "networksetup": return first.hasPrefix("-get") || first.hasPrefix("-list")
        case "sysctl": return !a.contains("-w") && !a.contains { $0.contains("=") }
        case "top": return a.contains { $0.hasPrefix("-l") }
        case "ipconfig": return first.hasPrefix("get")
        case "scutil": return ["--get", "--dns", "--nwi", "--proxy"].contains(first)
        case "diskutil": return first == "list" || first == "info"
        case "shortcuts": return first == "list"
        case "pgrep": return a.allSatisfy { !$0.hasPrefix("-") || $0 == "-x" || $0 == "-i" }   // no -a / -l / -f: never other apps' arguments
        case "ls", "du", "df": return a.allSatisfy { !$0.lowercased().contains("library") && !$0.hasPrefix("~/.") && !$0.contains("/.") }
        default: return true
        }
    }

    /// Filters only read what's piped in: flags, at most one pattern, never a file name.
    nonisolated static func filterArgsOK(_ cmd: String, _ a: [String]) -> Bool {
        let valueFlags: [String: Set<String>] = ["grep": ["-m", "-e", "-A", "-B", "-C"], "egrep": ["-m", "-e", "-A", "-B", "-C"],
                                                 "head": ["-n", "-c"], "tail": ["-n", "-c"], "cut": ["-d", "-f", "-c"], "sort": ["-k", "-t"]]
        var plain = 0, i = 0
        while i < a.count {
            let w = a[i]
            if w.contains("/") || w.hasPrefix("~") { return false }          // looks like a file
            if w.hasPrefix("-") {
                if ["grep", "egrep"].contains(cmd), w.hasPrefix("-f") || w.hasPrefix("--file") || w.hasPrefix("-r") || w.hasPrefix("-R") { return false }
                if cmd == "sort", w.hasPrefix("-o") { return false }
                if ["head", "tail"].contains(cmd), w.hasPrefix("-f") || w.hasPrefix("-F") { return false }
                if valueFlags[cmd]?.contains(w) == true { i += 1 }
            } else { plain += 1 }
            i += 1
        }
        switch cmd {
        case "grep", "egrep": return plain <= 1
        case "tr": return plain <= 2
        default: return plain == 0
        }
    }

    /// Splits `a | b && c` into words, honouring quotes. Returns nil if anything zsh would expand or run
    /// sits outside single quotes ($ ` * ? [ ] ( ) { } < > ; & ! # \ and glob qualifiers).
    nonisolated static func plainPipeline(_ script: String) -> [[String]]? {
        var segments: [[String]] = [], words: [String] = [], word = "", inWord = false
        var quote: Character? = nil
        let chars = Array(script)
        var i = 0
        func endWord() { if inWord { words.append(word) }; word = ""; inWord = false }
        func endSegment() -> Bool { endWord(); guard !words.isEmpty else { return false }; segments.append(words); words = []; return true }
        while i < chars.count {
            let c = chars[i]
            if let q = quote {
                if c == q { quote = nil }
                else if q == "\"", "$`\\!".contains(c) { return nil }
                else { word.append(c) }
                i += 1; continue
            }
            switch c {
            case "'", "\"": quote = c; inWord = true
            case " ", "\t": endWord()
            case "\n": if !words.isEmpty || inWord { guard endSegment() else { return nil } }
            case "|":
                if i + 1 < chars.count, chars[i + 1] == "|" { i += 1 }
                guard endSegment() else { return nil }
            case "&":
                guard i + 1 < chars.count, chars[i + 1] == "&" else { return nil }
                i += 1
                guard endSegment() else { return nil }
            case "~":
                // ~ or ~/folder only (no ~user, no ~+ tricks)
                guard !inWord, i + 1 >= chars.count || " \t\n/".contains(chars[i + 1]) else { return nil }
                word.append(c); inWord = true
            default:
                if "$`*?[](){}<>;!#\\=^%".contains(c) { return nil }
                word.append(c); inWord = true
            }
            i += 1
        }
        guard quote == nil else { return nil }
        endWord()
        if !words.isEmpty { segments.append(words) }
        return segments
    }

    // MARK: Running

    /// Runs off the main thread, gives up after `timeout` seconds. Returns what it printed (or the error).
    nonisolated static func run(lang: String, script: String, timeout: TimeInterval = 30) async -> (ok: Bool, output: String) {
        await Task.detached {
            // Each script starts in a fresh empty folder, so a stray "rm -rf ." or "*" can't reach your files.
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("kiri-run-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: scratch) }
            let p = Process()
            let input = Pipe(), out = Pipe(), err = Pipe()
            if lang == "shell" {
                p.executableURL = URL(fileURLWithPath: "/bin/zsh")
                p.arguments = ["-c", script]
                p.environment = ClaudeRunner.environment
                p.currentDirectoryURL = scratch
            } else {
                p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                p.arguments = ["-"]
                p.standardInput = input
                p.currentDirectoryURL = scratch
            }
            p.standardOutput = out
            p.standardError = err
            do { try p.run() } catch { return (false, "couldn't start: \(error.localizedDescription)") }
            if lang != "shell" {
                input.fileHandleForWriting.write(Data(script.utf8))
                try? input.fileHandleForWriting.close()
            }
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
            let o = out.fileHandleForReading.readDataToEndOfFile()
            let e = err.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            killer.cancel()
            let text = String(decoding: o, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let problem = String(decoding: e, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if p.terminationReason == .uncaughtSignal { return (false, "it took longer than \(Int(timeout)) seconds, so I stopped it") }
            let ok = p.terminationStatus == 0
            let all = ok ? text : [text, problem].filter { !$0.isEmpty }.joined(separator: "\n")
            return (ok, String(all.prefix(3000)))
        }.value
    }

    /// The plain-English reason macOS refused, if it's a permission problem.
    nonisolated static func permissionHint(_ output: String) -> String? {
        let o = output.lowercased()
        if o.contains("-1743") || o.contains("not authorized to send apple events") {
            return "macOS blocked it: allow Kiri in System Settings → Privacy & Security → Automation, then ask again."
        }
        if o.contains("-1719") || o.contains("assistive access") || o.contains("not allowed assistive") {
            return "macOS blocked it: allow Kiri in System Settings → Privacy & Security → Accessibility, then ask again."
        }
        if o.contains("operation not permitted") {
            return "macOS blocked it: allow Kiri in System Settings → Privacy & Security → Full Disk Access (or Files and Folders), then ask again."
        }
        return nil
    }
}
