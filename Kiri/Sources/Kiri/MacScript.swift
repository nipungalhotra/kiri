import Foundation

/// Anything else on the Mac: Claude writes a short AppleScript or shell script, Kiri checks it, shows it
/// to you word for word and runs it only after you press Run. Scripts that only look things up run
/// straight away (Kiri decides that itself; it doesn't take Claude's word for it), and a few things are
/// never run at all: admin rights, passwords and the keychain, erasing disks, piping downloads into a shell.
///   KIRI_ACTION {"action":"mac_script","lang":"applescript","script":"…","does":"Turn on dark mode","report":false}
enum MacScript {
    enum Verdict: Equatable { case runNow, ask(warning: String?), blocked(String) }

    nonisolated static func review(lang: String, script: String) -> Verdict {
        let s = script.lowercased()
        guard !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .blocked("The script was empty.") }
        guard script.count <= 4000 else { return .blocked("That script is too long for me to check safely.") }
        if let why = forbidden.first(where: { s.contains($0.0) })?.1 { return .blocked(why) }
        if s.range(of: #"\brm\s+(-[a-z]*\s+)*(/|~/?|\$home/?|\*)(\s|$|")"#, options: .regularExpression) != nil {
            return .blocked("That would delete a whole folder like your home folder or the disk.")
        }
        let readOnly = lang == "shell" ? shellReadsOnly(s) : appleScriptReadsOnly(s)
        if readOnly { return .runNow }
        return .ask(warning: warning(for: s))
    }

    /// Things Kiri never runs, whatever Claude says.
    static let forbidden: [(String, String)] = [
        ("sudo ", "It needs administrator rights."), ("with administrator privileges", "It needs administrator rights."),
        ("csrutil", "It changes macOS security protection."), ("spctl", "It changes macOS security protection."),
        ("nvram", "It changes the Mac's firmware settings."), ("diskutil erase", "It would erase a disk."),
        ("diskutil partition", "It would repartition a disk."), ("diskutil apfs delete", "It would delete a volume."),
        ("mkfs", "It would format a disk."), ("dd if=", "It writes raw data to a disk."), ("dd of=", "It writes raw data to a disk."),
        ("security find-", "It reads saved passwords."), ("dump-keychain", "It reads saved passwords."),
        ("security delete", "It changes your keychain."), ("keychain", "It touches your saved passwords."),
        ("/.ssh", "It touches your SSH keys."), ("id_rsa", "It touches your SSH keys."), ("id_ed25519", "It touches your SSH keys."),
        ("| sh", "It runs downloaded code."), ("|sh", "It runs downloaded code."), ("| bash", "It runs downloaded code."),
        ("|bash", "It runs downloaded code."), ("| zsh", "It runs downloaded code."), ("|zsh", "It runs downloaded code."),
        (":(){", "It would freeze the Mac."), ("launchctl bootout system", "It stops system services."),
        ("tccutil", "It changes privacy permissions."), ("chmod -r 777 /", "It would open up the whole disk."),
    ]

    /// A highlighted line in the approval for the things that matter most.
    nonisolated static func warning(for s: String) -> String? {
        let sends = s.range(of: #"\bsend\b"#, options: .regularExpression) != nil
            && (s.contains("\"mail\"") || s.contains("\"messages\"") || s.contains("imessage"))
        if sends { return "✉️ This SENDS a message for real." }
        if s.range(of: #"(^|[\s;|&(])rm\s"#, options: .regularExpression) != nil { return "⚠️ This deletes files for good (not to the Trash)." }
        if s.contains("empty trash") { return "⚠️ This empties the Trash for good." }
        if s.range(of: #"\b(shut down|restart|log out)\b"#, options: .regularExpression) != nil { return "⚠️ This restarts, shuts down or logs out of the Mac." }
        if s.contains("curl ") || s.contains("wget ") { return "🌐 This downloads from the internet." }
        if s.contains("killall") || s.range(of: #"\bkill\s"#, options: .regularExpression) != nil { return "⚠️ This force-quits apps (unsaved work is lost)." }
        return nil
    }

    // MARK: Read-only checks (strict: when unsure, ask)

    static let appleScriptChanges = [
        #"\bset\s+(?!\w+\s+to\b)"#, #"\b(delete|make|move|duplicate|quit|close|open|send|reply|forward|save|empty|eject|mount|reveal|select|activate|launch|run|print|import|export|convert|create|add|remove|restart|play|pause|stop|start|write|paste|update|reload|refresh|execute|click|perform|keystroke|display|say|beep|log out|shut down|sleep)\b"#,
        #"\bkey code\b"#, #"\bdo (shell script|javascript)\b"#, #"\bnext track\b"#, #"\bprevious track\b"#, #"\bopen location\b"#,
    ]

    nonisolated static func appleScriptReadsOnly(_ s: String) -> Bool {
        !appleScriptChanges.contains { s.range(of: $0, options: .regularExpression) != nil }
    }

    /// Programs that only look things up; a few need their "look only" option.
    static let readCommands: Set<String> = [
        "ls", "cat", "head", "tail", "wc", "grep", "egrep", "sort", "uniq", "cut", "tr", "echo", "date", "cal", "uptime", "whoami",
        "id", "hostname", "sw_vers", "uname", "df", "du", "pwd", "which", "file", "stat", "mdls", "mdfind", "ps", "pgrep",
        "vm_stat", "ioreg", "system_profiler", "pmset", "networksetup", "defaults", "sysctl", "top", "ipconfig", "scutil",
        "shortcuts", "diskutil", "find", "log", "lsof", "last", "w", "users", "airport", "basename", "dirname", "realpath",
    ]

    nonisolated static func shellReadsOnly(_ s: String) -> Bool {
        // one simple pipeline: no redirects, background jobs, command substitution or separators
        for bad in [">", "<", "`", "$(", ";", "&!", "\\\n"] where s.contains(bad) { return false }
        if s.range(of: #"(^|[^&])&($|[^&])"#, options: .regularExpression) != nil { return false }
        let segments = s.components(separatedBy: "\n").flatMap { $0.components(separatedBy: "&&") }.flatMap { $0.components(separatedBy: "||") }
            .flatMap { $0.components(separatedBy: "|") }
        for seg in segments {
            let words = seg.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard let cmd = words.first.map({ ($0 as NSString).lastPathComponent }) else { continue }
            guard readCommands.contains(cmd) else { return false }
            let rest = words.dropFirst()
            switch cmd {
            case "pmset": if !rest.contains("-g") { return false }
            case "networksetup": guard let f = rest.first, f.hasPrefix("-get") || f.hasPrefix("-list") else { return false }
            case "defaults": if rest.first != "read" && rest.first != "read-type" { return false }
            case "sysctl": if rest.contains("-w") || rest.contains(where: { $0.contains("=") }) { return false }
            case "top": if !rest.contains(where: { $0.hasPrefix("-l") }) { return false }
            case "ipconfig": if rest.first.map({ !$0.hasPrefix("get") }) ?? false { return false }
            case "scutil": guard let f = rest.first, ["--get", "--dns", "--nwi", "--proxy"].contains(f) else { return false }
            case "shortcuts": if rest.first != "list" { return false }
            case "diskutil": if rest.first != "list" && rest.first != "info" { return false }
            case "find": if rest.contains(where: { ["-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fls"].contains($0) }) { return false }
            case "log": if rest.first != "show" { return false }
            default: break
            }
        }
        return true
    }

    // MARK: Running

    /// Runs off the main thread, gives up after `timeout` seconds. Returns what it printed (or the error).
    nonisolated static func run(lang: String, script: String, timeout: TimeInterval = 30) async -> (ok: Bool, output: String) {
        await Task.detached {
            let p = Process()
            let input = Pipe(), out = Pipe(), err = Pipe()
            if lang == "shell" {
                p.executableURL = URL(fileURLWithPath: "/bin/zsh")
                p.arguments = ["-c", script]
                p.environment = ClaudeRunner.environment
                p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
            } else {
                p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                p.arguments = ["-"]
                p.standardInput = input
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
