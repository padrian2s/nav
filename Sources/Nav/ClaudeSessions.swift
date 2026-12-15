import AppKit

/// A Claude Code config folder: ~/.claude, or ~/.claude-<name> used through CLAUDE_CONFIG_DIR.
/// Each one is signed in on its own, so it is one subscription ("personal", "work", …).
struct ClaudeAccount: Hashable {
    let dir: URL
    var folder: String { dir.lastPathComponent }

    /// Folders in the home folder that have saved sessions.
    static var all: [ClaudeAccount] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
        return names.filter { $0 == ".claude" || $0.hasPrefix(".claude-") }.sorted()
            .map { ClaudeAccount(dir: home.appendingPathComponent($0)) }
            .filter { FileManager.default.fileExists(atPath: $0.dir.appendingPathComponent("projects").path) }
    }

    static func defaultLabel(_ folder: String) -> String {
        folder == ".claude" ? "personal" : String(folder.dropFirst(".claude-".count))
    }

    var label: String {
        let custom = Config.current.claudeAccounts[folder]?.label ?? ""
        return custom.isEmpty ? Self.defaultLabel(folder) : custom
    }

    /// The default ~/.claude must not get CLAUDE_CONFIG_DIR: Claude Code keeps its login under a
    /// different keychain item when it is set.
    var defaultResume: String {
        folder == ".claude" ? "cd {cwd} && claude --resume {id}"
                            : "cd {cwd} && CLAUDE_CONFIG_DIR={dir} claude --resume {id}"
    }

    /// The shell line that reopens a saved session in a new iTerm2 tab.
    func resumeCommand(id: String, cwd: String) -> String {
        let custom = Config.current.claudeAccounts[folder]?.resume ?? ""
        return (custom.isEmpty ? defaultResume : custom)
            .replacingOccurrences(of: "{id}", with: id)
            .replacingOccurrences(of: "{cwd}", with: shellQuote(cwd))
            .replacingOccurrences(of: "{dir}", with: shellQuote(dir.path))
    }
}

func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

/// A conversation saved in `<account>/projects/<folder>/<id>.jsonl`.
struct SavedSession {
    let id: String
    let account: ClaudeAccount
    let file: URL
    var cwd: String
    var title: String
    var updated: Date
    /// The end of the conversation, drawn like Claude's screen ("❯ prompt", "⏺ answer").
    var transcript: [String]
    /// Title, folder and the end of the conversation in lowercase, for the search.
    var haystack = ""

    var project: String { (cwd as NSString).lastPathComponent }
}

/// A claude process running in a terminal, from `<account>/sessions/<pid>.json`.
struct LiveClaude {
    let pid: Int32
    let account: ClaudeAccount
    let sessionId: String
    let name: String?
    let cwd: String?
    let idle: Bool
    let updated: Date?
}

enum ClaudeStore {
    // MARK: Saved sessions

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: (Date, UInt64, SavedSession?)] = [:]

    /// The most recently used conversations of every account, newest first. Reads only the end
    /// of each file (they grow to many MB), and only files that changed since the last call.
    static func recent(days: Int = 365, perAccount: Int = 250) -> [SavedSession] {
        let fm = FileManager.default
        let since = Date().addingTimeInterval(-Double(days) * 86400)
        var result: [SavedSession] = []
        for account in ClaudeAccount.all {
            let projects = account.dir.appendingPathComponent("projects")
            var files: [(URL, Date, UInt64)] = []
            for folder in (try? fm.contentsOfDirectory(atPath: projects.path)) ?? [] {
                let dir = projects.appendingPathComponent(folder)
                for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasSuffix(".jsonl") {
                    let url = dir.appendingPathComponent(name)
                    guard let a = try? fm.attributesOfItem(atPath: url.path),
                          let date = a[.modificationDate] as? Date, date > since else { continue }
                    files.append((url, date, (a[.size] as? NSNumber)?.uint64Value ?? 0))
                }
            }
            files.sort { $0.1 > $1.1 }
            for (url, date, size) in files.prefix(perAccount) {
                lock.lock()
                let hit = cache[url.path]
                lock.unlock()
                if let hit, hit.0 == date, hit.1 == size {
                    if let s = hit.2 { result.append(s) }
                    continue
                }
                let s = read(url, account: account, updated: date)
                lock.lock()
                cache[url.path] = (date, size, s)
                lock.unlock()
                if let s { result.append(s) }
            }
        }
        result.sort { $0.updated > $1.updated }
        lock.lock()
        _last = result
        lock.unlock()
        return result
    }

    nonisolated(unsafe) private static var _last: [SavedSession] = []
    /// What the last `recent()` returned.
    static var last: [SavedSession] { lock.lock(); defer { lock.unlock() }; return _last }

    static func read(_ url: URL, account: ClaudeAccount, updated: Date) -> SavedSession? {
        let id = url.deletingPathExtension().lastPathComponent
        // Pasted screenshots make single lines of several MB: read further back when the end is only those.
        var parsed = parse(lines(of: url, fromEnd: 768 * 1024))
        if parsed.transcript.isEmpty { parsed = parse(lines(of: url, fromEnd: 12 * 1024 * 1024)) }
        var (custom, ai, lastPrompt, cwd, transcript) = parsed
        guard !transcript.isEmpty else { return nil }    // headless runs, empty sessions
        // The folder it started in: `claude --resume` looks for the session there (the project
        // folder), even when the conversation later moved into a subfolder.
        var start: String?
        for line in lines(of: url, fromStart: 256 * 1024) {
            if start == nil, line.contains("\"cwd\""), let d = json(line) { start = d["cwd"] as? String }
            if custom == nil, ai == nil, line.contains("\"ai-title\""), let d = json(line) { ai = d["aiTitle"] as? String }
            if start != nil && (custom != nil || ai != nil) { break }
        }
        cwd = start ?? cwd
        let title = [custom, ai, lastPrompt.map { String($0.prefix(80)) }].compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? "Untitled"
        transcript = Array(transcript.suffix(120))
        var session = SavedSession(id: id, account: account, file: url, cwd: cwd ?? NSHomeDirectory(), title: title,
                                   updated: updated, transcript: transcript)
        session.haystack = ([title, session.cwd] + transcript).joined(separator: "\n").lowercased()
        return session
    }

    private static func parse(_ tail: [Substring])
        -> (custom: String?, ai: String?, lastPrompt: String?, cwd: String?, transcript: [String]) {
        var custom: String?, ai: String?, lastPrompt: String?, cwd: String?
        var messages: [[String: Any]] = []
        for line in tail.reversed() {
            if custom == nil, line.contains("\"custom-title\""), let d = json(line) { custom = d["customTitle"] as? String }
            else if ai == nil, line.contains("\"ai-title\""), let d = json(line) { ai = d["aiTitle"] as? String }
            else if lastPrompt == nil, line.contains("\"last-prompt\""), let d = json(line) { lastPrompt = d["lastPrompt"] as? String }
            else if messages.count < 60, line.hasPrefix("{\"") || line.contains("\"message\""),
                    line.contains("\"type\":\"user\"") || line.contains("\"type\":\"assistant\""),
                    let d = json(line), let t = d["type"] as? String, t == "user" || t == "assistant" {
                if cwd == nil { cwd = d["cwd"] as? String }
                messages.append(d)
            }
            if custom != nil, messages.count >= 60 { break }
        }
        return (custom, ai, lastPrompt, cwd, render(messages.reversed()))
    }

    private static func json(_ line: Substring) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
    }

    private static func lines(of url: URL, fromEnd bytes: UInt64) -> [Substring] {
        guard let h = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let start = size > bytes ? size - bytes : 0
        try? h.seek(toOffset: start)
        let text = String(decoding: h.readDataToEndOfFile(), as: UTF8.self)
        var all = text.split(separator: "\n")
        if start > 0, !all.isEmpty { all.removeFirst() }          // cut in the middle
        return all
    }

    private static func lines(of url: URL, fromStart bytes: Int) -> [Substring] {
        guard let h = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? h.close() }
        let data = (try? h.read(upToCount: bytes)) ?? Data()
        var all = String(decoding: data, as: UTF8.self).split(separator: "\n")
        if data.count == bytes, !all.isEmpty { all.removeLast() }
        return all
    }

    /// User prompts and Claude's text and tool calls, wrapped to the preview's width.
    private static func render(_ messages: [[String: Any]]) -> [String] {
        var out: [String] = []
        for d in messages {
            guard let type = d["type"] as? String, d["isMeta"] as? Bool != true,
                  let message = d["message"] as? [String: Any] else { continue }
            var blocks: [(String, String)] = []    // (marker, text)
            if let s = message["content"] as? String {
                blocks.append(("❯", s))
            } else if let items = message["content"] as? [[String: Any]] {
                for b in items {
                    switch b["type"] as? String {
                    case "text": blocks.append((type == "user" ? "❯" : "⏺", b["text"] as? String ?? ""))
                    case "tool_use":
                        let input = b["input"] as? [String: Any] ?? [:]
                        let arg = ["command", "file_path", "pattern", "description", "prompt", "url"]
                            .lazy.compactMap { input[$0] as? String }.first ?? ""
                        let first = arg.split(separator: "\n").first.map(String.init) ?? ""
                        blocks.append(("⏺", "\(b["name"] as? String ?? "Tool")(\(first.prefix(90)))"))
                    default: break
                    }
                }
            }
            for (marker, raw) in blocks {
                var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if marker == "❯" {
                    if let r = text.range(of: "<command-name>"), let e = text.range(of: "</command-name>") {
                        text = String(text[r.upperBound..<e.lowerBound])
                    } else if text.hasPrefix("<") || text.hasPrefix("[Request interrupted") || text.hasPrefix("Caveat:") {
                        continue
                    }
                }
                guard !text.isEmpty else { continue }
                if !out.isEmpty { out.append("") }
                var firstLine = true
                for line in text.split(separator: "\n", omittingEmptySubsequences: false).prefix(40) {
                    for piece in wrap(String(line), width: 112) {
                        out.append((firstLine ? marker + " " : "  ") + piece)
                        firstLine = false
                    }
                }
            }
        }
        return out
    }

    private static func wrap(_ line: String, width: Int) -> [String] {
        guard line.count > width else { return [line] }
        var result: [String] = []
        var current = ""
        for word in line.split(separator: " ", omittingEmptySubsequences: false) {
            if current.count + word.count + 1 > width, !current.isEmpty {
                result.append(current)
                current = ""
            }
            current += current.isEmpty ? String(word.prefix(width)) : " " + word
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    // MARK: Running sessions

    /// The claude running on each terminal (by tty name, "ttys003"), with its account and session.
    static func liveByTTY() -> [String: LiveClaude] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-A", "-o", "pid=,tty=,command="]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [:] }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        let accounts = ClaudeAccount.all
        var result: [String: LiveClaude] = [:]
        for line in out.split(separator: "\n") {
            let f = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard f.count == 3, let pid = Int32(f[0]), f[1] != "??",
                  let cmd = f[2].split(separator: " ").first, cmd.split(separator: "/").last == "claude" else { continue }
            for account in accounts {
                let file = account.dir.appendingPathComponent("sessions/\(pid).json")
                guard let data = try? Data(contentsOf: file),
                      let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let id = o["sessionId"] as? String else { continue }
                // The newest claude on a tty wins (a shell can start one from inside another).
                if let old = result[String(f[1])], old.pid > pid { break }
                result[String(f[1])] = LiveClaude(pid: pid, account: account, sessionId: id,
                                                  name: o["name"] as? String, cwd: o["cwd"] as? String,
                                                  idle: (o["status"] as? String ?? "idle") == "idle",
                                                  updated: (o["updatedAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) })
                break
            }
        }
        return result
    }

    // MARK: Renaming

    /// Saves the name the way Claude Code's /rename does, so `claude --resume` shows it.
    /// Only for sessions that aren't running: a running claude writes its own name after each turn.
    static func rename(_ session: SavedSession, to name: String) -> Bool {
        let lines = [["type": "custom-title", "customTitle": name, "sessionId": session.id],
                     ["type": "agent-name", "agentName": name, "sessionId": session.id]]
        var data = Data()
        for l in lines {
            guard let d = try? JSONSerialization.data(withJSONObject: l) else { return false }
            data.append(d)
            data.append(0x0A)
        }
        guard let h = try? FileHandle(forWritingTo: session.file) else { return false }
        defer { try? h.close() }
        // The file ends with a newline; if it doesn't (written mid-line), start on a new one.
        if let size = try? h.seekToEnd(), size > 0 {
            try? h.seek(toOffset: size - 1)
            if let last = try? h.read(upToCount: 1), last != Data([0x0A]) { data.insert(0x0A, at: 0) }
            _ = try? h.seekToEnd()
        }
        return (try? h.write(contentsOf: data)) != nil
    }
}
