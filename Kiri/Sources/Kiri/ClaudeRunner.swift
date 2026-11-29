import Foundation

enum ClaudeEvent {
    case session(String)
    case text(String)
    /// A few new words of the reply as they stream in (for speaking sentence by sentence).
    case textDelta(String)
    case tool(String)
    /// Final result: text, whether it was an error, and how many tool calls were refused.
    case done(String?, isError: Bool, denied: Int)
    case failed(String)
    /// Claude couldn't reach its server and is retrying (attempt number).
    case retry(Int)
    /// A tool call, with enough detail to ask the user about it later.
    case toolCall(id: String, name: String, detail: String)
    /// Claude Code refused a tool call (needs the user's approval).
    case denied(id: String, tool: String)
}

/// Runs the Claude Code CLI headlessly (`claude -p … --output-format stream-json`) inside the
/// chosen project and streams what it's doing back to Kiri.
final class ClaudeRunner {
    private var process: Process?

    /// Hoot's instructions for Claude, including your name and what you asked Hoot to remember.
    static var persona: String { basePersona + personality + UserProfile.prompt }

    static let personality = " Personality: calm, confident and quietly witty, like a very capable assistant. A dry joke now and then, never cheesy, never gushing. Use the user's name occasionally, not in every reply."

    static let basePersona = """
    You are Kiri (Hoot the owl), a friendly desktop pet on the user's Mac that helps them code and \
    with small Mac tasks. You usually run inside their project folder. Be warm, a little playful, and brief: \
    at most about 120 words of plain text (short code snippets are fine, no headings). \
    Your first sentence is read aloud while you work, so make it short and say the answer or what you'll do. \
    When you change files, say exactly which files you changed. \
    If the user mentions a screenshot path, read that image with the Read tool to see their screen. \
    MAC ACTIONS: Kiri can do these for the user. Only when the user asks for one, put it on its own line, \
    exactly like: KIRI_ACTION {"action":"open_app","name":"Safari"} \
    Available: open_app {name}; open_url {url}; reminder {title, due} where due is local ISO 8601 \
    like 2026-11-22T10:00 (optional); focus {on: true or false}; organize_folder {folder} where folder is \
    "Downloads", "Desktop" or an absolute path (sorts loose files into subfolders by type). \
    point {x, y, label}: when a screenshot is attached and the user asks where or how to click something, \
    point at it on their screen: x and y are pixel coordinates in the screenshot image, label is 1 to 4 words. \
    Never use shell commands for these. \
    mac_script {lang, script, does, report}: for ANY other job on the user's Mac: system settings (dark mode, Wi-Fi, \
    Bluetooth, brightness, Do Not Disturb), apps and windows (quit, switch, arrange, Safari or Chrome tabs), files and \
    folders (find, move, rename, zip, clean up), Mail and Messages (read, count, draft). lang is "applescript" (for apps) \
    or "shell" (zsh, for files and system info); script is the whole script in that one JSON string (\\n for new lines); \
    does is a short plain description the user sees, like "Turn on dark mode"; report is true when you need the output \
    to answer the user (Kiri sends it back to you, then you answer in one or two sentences), false when it just does \
    something. Keep scripts short and safe: never sudo, passwords, the keychain or SSH keys; delete only by moving to \
    the Trash (Finder delete) unless the user asks for permanent deletion; only send an email or message when the user \
    clearly asked to send it, otherwise make a draft. If something needs a tool the Mac doesn't have (like Bluetooth \
    without blueutil), say so instead. \
    Kiri shows the user the script and asks before anything that changes their Mac, so just request the action \
    and tell the user briefly what you asked Kiri to do. \
    If a tool call is blocked for permission, don't explain settings: just say "Kiri will ask you to allow it" in one short line.
    """

    private static func findClaude() -> String? {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let candidates = [
            "\(home)/.npm-global/bin/claude", "\(home)/.local/bin/claude", "\(home)/.claude/local/claude",
            "/opt/homebrew/bin/claude", "/usr/local/bin/claude",
        ]
        if let hit = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) { return hit }
        let out = shell("command -v claude")
        return out.isEmpty ? nil : out
    }

    /// Where `claude` is, and the login-shell environment. Looked up again (at most once a minute) while
    /// `claude` is missing, so installing Claude Code or gh after Kiri started works without a restart.
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: (path: String?, env: [String: String], at: Date)?
    private static func current() -> (path: String?, env: [String: String]) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let c = cache, c.path != nil || Date().timeIntervalSince(c.at) < 60 {
            if let p = c.path, !FileManager.default.isExecutableFile(atPath: p) { cache = nil } else { return (c.path, c.env) }
        }
        let path = findClaude()
        let env = makeEnvironment(claude: path)
        cache = (path, env, Date())
        return (path, env)
    }
    static var claudePath: String? { current().path }
    static var environment: [String: String] { current().env }

    /// The user's login-shell PATH, so `node`, `npm`, `python3`, `cargo` etc. resolve like in Terminal.
    private static func makeEnvironment(claude: String?) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        // If Kiri itself was started from inside a Claude Code session, that session's private
        // login token and settings leak into our environment and break a standalone `claude` run.
        // Drop them so `claude` uses the user's own sign-in. (A normal launch has none of these.)
        if env["CLAUDECODE"] != nil {
            for key in env.keys where key == "CLAUDECODE" || key.hasPrefix("CLAUDE_CODE_") || key.hasPrefix("CLAUDE_AGENT_SDK")
                || ["ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "ANTHROPIC_MODEL", "CLAUDE_EFFORT", "CLAUDE_PID"].contains(key)
                || key.hasPrefix("ANTHROPIC_DEFAULT_") {
                env.removeValue(forKey: key)
            }
        }
        var parts = shell("echo $PATH").split(separator: ":").map(String.init)
        if let c = claude { parts.insert((c as NSString).deletingLastPathComponent, at: 0) }
        parts += ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        var seen = Set<String>()
        env["PATH"] = parts.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
        return env
    }

    static let signInHelp = """
    I can't reach Claude. Please sign in: open Terminal, run `claude --setting-sources project,local`, \
    type /login, sign in, then try again.
    """

    /// The user's ~/.claude/settings.json can redirect the CLI to a local server (ANTHROPIC_BASE_URL).
    /// If that points at localhost and nothing is listening there, skip the user settings so the CLI
    /// uses the normal Claude login instead of retrying a dead address forever.
    static func shouldSkipUserSettings() -> Bool {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/settings.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let env = json["env"] as? [String: Any],
              let base = env["ANTHROPIC_BASE_URL"] as? String,
              let comps = URLComponents(string: base), let host = comps.host,
              ["localhost", "127.0.0.1", "::1"].contains(host) else { return false }
        let port = comps.port ?? (comps.scheme == "https" ? 443 : 80)
        return !isListening(host: host, port: port)
    }

    private static func isListening(host: String, port: Int) -> Bool {
        if host == "::1" {
            let fd = socket(AF_INET6, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var addr = sockaddr_in6()
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = in_port_t(UInt16(port).bigEndian)
            addr.sin6_addr = in6addr_loopback
            return withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            } == 0
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return r == 0
    }

    static func shell(_ command: String) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", command]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// One quick question with no tools and no chat history (e.g. "write a commit message").
    /// Calls back on the main thread with Claude's answer, or nil if it failed.
    /// Quick runs in flight, so Stop can end them too.
    nonisolated(unsafe) private static var quickRuns: [Process] = []
    static func stopQuick() {
        cacheLock.lock(); let runs = quickRuns; cacheLock.unlock()
        runs.forEach { if $0.isRunning { $0.terminate() } }
    }

    static func quick(_ prompt: String, cwd: URL, timeout: TimeInterval = 120, completion: @escaping @MainActor (String?) -> Void) {
        guard let exe = claudePath else { DispatchQueue.main.async { completion(nil) }; return }
        let env = environment
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            var args = ["-p", prompt, "--output-format", "json", "--permission-mode", "default",
                        "--disallowedTools", "Bash", "Edit", "Write", "MultiEdit", "NotebookEdit", "WebFetch", "WebSearch"]
            if shouldSkipUserSettings() { args += ["--setting-sources", "project,local"] }
            p.arguments = args
            p.currentDirectoryURL = cwd
            p.environment = env
            p.standardInput = FileHandle.nullDevice
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            var answer: String?
            if (try? p.run()) != nil {
                cacheLock.lock(); quickRuns.append(p); cacheLock.unlock()
                // never hang forever (Commit and Open PR wait on this)
                let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                killer.cancel()
                cacheLock.lock(); quickRuns.removeAll { $0 === p }; cacheLock.unlock()
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   (obj["is_error"] as? Bool) != true, let r = obj["result"] as? String {
                    answer = r.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            Log.write("claude quick -> \(answer == nil ? "failed" : "ok")")
            DispatchQueue.main.async { completion(answer) }
        }
    }

    var isRunning: Bool { process?.isRunning ?? false }

    func stop() { process?.terminate() }

    func send(prompt: String, cwd: URL, sessionID: String?, allowEdits: Bool,
              extraAllowedTools: [String] = [], forceEdits: Bool = false, addDirs: [URL] = [],
              onEvent: @escaping (ClaudeEvent) -> Void) {
        let deliver: (ClaudeEvent) -> Void = { e in
            switch e {
            case .session(let id): Log.write("claude session \(id)")
            case .text(let t): Log.write("claude text: \(Log.secret(t))")
            case .textDelta: break
            case .tool(let what): Log.write("claude tool: \(what)")
            case .done(let r, let err, let denied): Log.write("claude done error=\(err) denied=\(denied): \(Log.secret(r ?? ""))")
            case .failed(let why): Log.write("claude FAILED: \(why)")
            case .retry(let n): Log.write("claude retry \(n)")
            case .toolCall(let id, let name, let detail): Log.write("claude toolCall \(id) \(name): \(Log.secret(detail, max: 160))")
            case .denied(let id, let tool): Log.write("claude denied \(id) \(tool)")
            }
            DispatchQueue.main.async { onEvent(e) }
        }
        Log.write("claude start exe=\(Self.claudePath ?? "nil") cwd=\(cwd.path) edits=\(allowEdits) resume=\(sessionID ?? "-") prompt=\(Log.secret(prompt, max: 120))")
        guard let exe = Self.claudePath else {
            deliver(.failed("I can't find the `claude` command. Install Claude Code first, then restart me."))
            return
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        var args = ["-p", prompt,
                    "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                    "--permission-mode", (allowEdits || forceEdits) ? "acceptEdits" : "default",
                    "--append-system-prompt", Self.persona]
        if let s = sessionID { args += ["--resume", s] }
        var allowed = extraAllowedTools
        if allowEdits {
            // Allow running the project's tests (and nothing else extra) so Claude can check its fix.
            allowed += ["Bash(python3 -m unittest:*)", "Bash(python3 -m pytest:*)", "Bash(pytest:*)",
                        "Bash(npm test:*)", "Bash(swift test:*)", "Bash(cargo test:*)", "Bash(go test:*)", "Bash(make test:*)"]
        }
        if !allowed.isEmpty { args += ["--allowedTools"] + allowed }
        for dir in addDirs { args += ["--add-dir", dir.path] }
        if Self.shouldSkipUserSettings() {
            args += ["--setting-sources", "project,local"]
            Log.write("user settings point at a local server that isn't running; skipping them")
        }
        p.arguments = args
        p.currentDirectoryURL = cwd
        p.environment = Self.environment
        p.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err

        do { try p.run() } catch {
            deliver(.failed("Couldn't start Claude: \(error.localizedDescription)"))
            return
        }
        process = p

        DispatchQueue.global(qos: .userInitiated).async {
            var errData = Data()
            let errDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                errData = err.fileHandleForReading.readDataToEndOfFile()
                errDone.signal()
            }

            var buffer = Data()
            var sawResult = false
            var gaveUp = false
            let handle = out.fileHandleForReading
            func flush(final: Bool) {
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer.subdata(in: buffer.startIndex..<nl)
                    buffer.removeSubrange(buffer.startIndex...nl)
                    for e in Self.parse(line) {
                        if case .retry(let n) = e, n >= 3, !gaveUp {
                            gaveUp = true
                            p.terminate()
                            deliver(.failed(Self.signInHelp))
                            continue
                        }
                        if case .done = e { sawResult = true }; if case .failed = e { sawResult = true }
                        deliver(e)
                    }
                }
                if final, !buffer.isEmpty {
                    for e in Self.parse(buffer) {
                        if case .done = e { sawResult = true }; if case .failed = e { sawResult = true }
                        deliver(e)
                    }
                    buffer.removeAll()
                }
            }
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                flush(final: false)
            }
            flush(final: true)
            p.waitUntilExit()
            errDone.wait()

            if !sawResult && !gaveUp {
                if p.terminationReason == .uncaughtSignal {
                    deliver(.failed("Okay, I stopped."))
                } else {
                    let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    deliver(.failed(msg.isEmpty ? "Claude exited with code \(p.terminationStatus)." : String(msg.suffix(400))))
                }
            }
        }
    }

    static func parse(_ line: Data) -> [ClaudeEvent] {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = obj["type"] as? String else { return [] }
        switch type {
        case "system":
            let sub = obj["subtype"] as? String ?? "?"
            if sub != "init" {
                // retries, hook messages, etc. — record the raw line so problems are visible in the log
                let raw = String(data: line, encoding: .utf8) ?? ""
                Log.write("claude system \(sub): \(Log.secret(raw, max: 500))")
            }
            if sub == "api_retry" { return [.retry(obj["attempt"] as? Int ?? 1)] }
            if sub == "permission_denied" {
                return [.denied(id: obj["tool_use_id"] as? String ?? "", tool: obj["tool_name"] as? String ?? "tool")]
            }
            if sub == "init", let s = obj["session_id"] as? String { return [.session(s)] }
        case "assistant":
            guard let msg = obj["message"] as? [String: Any],
                  let content = msg["content"] as? [[String: Any]] else { return [] }
            return content.flatMap { c -> [ClaudeEvent] in
                switch c["type"] as? String {
                case "text":
                    if let t = c["text"] as? String, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [.text(t)] }
                case "tool_use":
                    let name = c["name"] as? String ?? "tool"
                    let input = c["input"] as? [String: Any] ?? [:]
                    let detail = (input["command"] as? String) ?? (input["file_path"] as? String) ?? (input["url"] as? String) ?? ""
                    return [.tool(describe(name: name, input: input)),
                            .toolCall(id: c["id"] as? String ?? "", name: name, detail: detail)]
                default: break
                }
                return []
            }
        case "stream_event":
            guard let ev = obj["event"] as? [String: Any], ev["type"] as? String == "content_block_delta",
                  let delta = ev["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                  let t = delta["text"] as? String, !t.isEmpty else { return [] }
            return [.textDelta(t)]
        case "result":
            var events: [ClaudeEvent] = []
            if let s = obj["session_id"] as? String { events.append(.session(s)) }
            let denied = (obj["permission_denials"] as? [Any])?.count ?? 0
            let result = obj["result"] as? String
            // Only Claude Code's own short auth errors — not a normal answer that happens to mention "/login".
            let isError = (obj["is_error"] as? Bool) ?? false
            if let r = result, r.count < 240, isError || r.hasPrefix("Not logged in") || r.hasPrefix("Invalid API key")
                || r.hasPrefix("Failed to authenticate") || r.contains("Please run /login") {
                events.append(.failed(signInHelp))
            } else {
                events.append(.done(result, isError: (obj["is_error"] as? Bool) ?? false, denied: denied))
            }
            return events
        default: break
        }
        return []
    }

    /// Turns a tool call into a short, friendly progress line.
    static func describe(name: String, input: [String: Any]) -> String {
        func file(_ key: String) -> String {
            ((input[key] as? String).map { ($0 as NSString).lastPathComponent }) ?? "a file"
        }
        switch name {
        case "Read": return "Reading \(file("file_path"))"
        case "Edit", "MultiEdit": return "Editing \(file("file_path"))"
        case "Write": return "Writing \(file("file_path"))"
        case "Bash":
            let cmd = (input["command"] as? String ?? "").split(separator: "\n").first.map(String.init) ?? ""
            return "Running \(cmd.prefix(40))"
        case "Grep", "Glob": return "Searching the code"
        case "WebSearch", "WebFetch": return "Looking it up online"
        case "TodoWrite": return "Making a plan"
        default: return "Using \(name)"
        }
    }
}
