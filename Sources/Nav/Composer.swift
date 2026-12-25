import AppKit
import Carbon.HIToolbox
import UniformTypeIdentifiers

// Prompt composer: a floating input panel over the frontmost iTerm2 window that sends to the active
// session, with optional AI rewriting (DeepSeek / any OpenAI-compatible API) for Claude Code prompts.
// ↵ send · ⇧↵ newline · ⌘I enhance (composer.enhanceShortcut) · ⌥↵ enhance + send · ⌘↵ send without Enter
// ⌘V pastes images too: "[Image #n]" in the text, a thumbnail below it; sent to Claude Code as attachments.
// ⌘K with a selection: say how to change just that part, the AI rewrites it.
// ⌘P prompts: every prompt written before (Claude Code history of every account, and what was sent from here), searched by keywords.
// ↑/↓ history: the Claude Code session's prompts in this tab, else what was sent from here (per tab) · ⌘W or × hides (so does ⌘⇧Space); esc does nothing here. Movable by its header and resizable; size and position are remembered across launches.

private let iTermBundleID = TabApp.iTerm.bundleID

extension Shortcut {
    /// A key press inside one of Nav's own windows.
    func matches(_ event: NSEvent) -> Bool {
        Int(event.keyCode) == keyCode
            && event.modifierFlags.intersection([.control, .option, .shift, .command]) == modifiers
    }
}

// MARK: - AI enhancer (DeepSeek, OpenAI-compatible)

enum Enhancer {
    struct Msg: Codable { let role: String; let content: String }
    struct Req: Encodable { let model: String; let messages: [Msg]; let temperature: Double; let stream = false }
    struct Resp: Decodable {
        struct Choice: Decodable { let message: Msg }
        let choices: [Choice]
    }
    struct APIError: Decodable { struct E: Decodable { let message: String }; let error: E }

    /// The kinds of prompt the composer writes: id, label, what it's for.
    static let presets = [("spec", "Spec", "Define a feature: behavior, requirements, edge cases, acceptance criteria"),
                          ("bug", "Bug", "Fix a bug: what happens, what should, where to look, a regression test"),
                          ("refactor", "Refactor", "Restructure code without changing what it does"),
                          ("plan", "Plan", "Investigate and propose a plan first; no code changes yet"),
                          ("ask", "Ask", "A question about the code: explain, find, compare")]
    /// How much the rewrite adds; each size has a word budget.
    static let levels = [("fix", "Fix", "Grammar and spelling only"),
                         ("s", "S", "Clearer wording, about as long as you wrote"),
                         ("m", "M", "A goal and a few key points"),
                         ("l", "L", "A short structured brief"),
                         ("xl", "XL", "A full brief with things to consider and how to verify")]

    static func words(_ text: String) -> Int { text.split(whereSeparator: \.isWhitespace).count }

    /// The most words the rewrite may use, given how long the request is; nil for "fix" (same length).
    static func wordBudget(level: String, inputWords w: Int) -> Int? {
        switch level {
        case "s": max(40, w * 3 / 2)
        case "m": max(110, w * 2)
        case "l": max(220, w * 3)
        case "xl": max(400, w * 4)
        default: nil
        }
    }

    static func systemPrompt(_ cfg: Config.ComposerConfig, inputWords: Int) -> String {
        if !cfg.systemPrompt.isEmpty { return cfg.systemPrompt }
        let lang = cfg.outputLanguage.isEmpty ? "English" : cfg.outputLanguage
        guard let budget = wordBudget(level: cfg.enhanceLevel, inputWords: inputWords) else { return lowPrompt(lang) }
        return structuredPrompt(lang, preset: cfg.enhancePreset, level: cfg.enhanceLevel, focus: cfg.enhanceFocus,
                                budget: budget, inputWords: inputWords)
    }

    static func temperature(_ cfg: Config.ComposerConfig) -> Double {
        switch cfg.enhanceLevel {
        case "fix": 0.1
        case "s": 0.2
        case "l": 0.35
        case "xl": 0.4
        default: 0.3
        }
    }

    /// Fix: a copy edit. Same words, same length, same structure.
    private static func lowPrompt(_ lang: String) -> String {
        """
        You are a copy editor for a developer's message to Claude Code, an AI coding agent.

        Fix only spelling, grammar, punctuation, capitalization and obvious typos.
        - Keep the developer's wording, tone, structure, order and length. Do not rephrase sentences that are already correct.
        - Do not add, remove or reinterpret anything: no new details, steps, headings, bullet points or explanations.
        - Leave code, commands, file names, paths, identifiers, URLs, error messages and numbers exactly as written.
        - Keep image placeholders such as [Image #1] exactly as written, where they are.
        - The result must be in \(lang). If the text is in another language, translate it faithfully, \
        sentence by sentence, without adding anything.
        - No preamble, no comments, no code fences around the whole output.

        Output only the corrected text.
        """
    }

    /// S to XL: a prompt of the chosen kind, inside a word budget.
    private static func structuredPrompt(_ lang: String, preset: String, level: String, focus: String,
                                         budget: Int, inputWords: Int) -> String {
        """
        You turn a developer's rough request into a prompt for Claude Code, an autonomous AI coding agent \
        working inside the developer's repository.

        Kind of prompt: \(presetName(preset)).
        Area: \(focusName(focus)).

        LENGTH: at most \(budget) words (the request has \(inputWords)). This is a hard limit, not a target: \
        a simple request gets a short prompt. Spend the words on what the agent needs, not on filler.

        FORMAT: \(format(level: level, preset: preset, focus: focus))

        Rules:
        - Preserve the original intent and every concrete detail exactly (file names, paths, commands, \
        error messages, code snippets, constraints, numbers).
        - Keep image placeholders such as [Image #1] exactly as written, next to the text that refers to them; \
        tell the agent to look at the image where it matters.
        - Never state as fact anything the request does not say: no invented files, APIs, libraries, numbers or \
        designs. Where a detail is missing, tell the agent to find it in the code or to choose and say what it chose.
        - Do not widen the scope: points to check are not new features.
        - Use the vocabulary of the area: \(focusTerms(focus)).
        - No preamble, no greetings, no closing remarks, no questions back. Do not wrap the whole output in code fences.
        - Write in \(lang).

        Output only the prompt.
        """
    }

    private static func presetName(_ preset: String) -> String {
        switch preset {
        case "bug": "a bug fix (what goes wrong, what should happen, find the root cause, prove the fix)"
        case "refactor": "a refactoring (restructure the code; behavior and public interfaces stay the same)"
        case "plan": "a request for a plan (investigate the code and propose how to do it; change no code yet)"
        case "ask": "a question about the code (the agent answers; it changes nothing)"
        default: "a feature spec (what to build, how it behaves, how to tell it is done)"
        }
    }

    /// What the M size covers, by kind.
    private static func keyPoints(_ preset: String) -> String {
        switch preset {
        case "bug": "what happens, what should happen, how to reproduce it, where to look, and a regression test"
        case "refactor": "what to restructure and why, what must not change, and that the existing tests still pass"
        case "plan": "what to investigate, the questions to answer, options to compare, and that the deliverable is a plan, not code"
        case "ask": "the exact question, the context it needs, and what the answer should include"
        default: "the behavior to build, the key requirements, the edge cases that matter, and how to tell it is done"
        }
    }

    /// The headings the L and XL sizes use, by kind.
    private static func sections(_ preset: String) -> String {
        switch preset {
        case "bug": "Problem, Steps to reproduce, Expected vs actual, Where to look, Fix (the root cause, not the symptom), Done when"
        case "refactor": "Goal, Scope, Must not change, Approach, Done when"
        case "plan": "Goal, What to investigate, Questions to answer, Options to compare, Deliverable (a plan to review; no code changes)"
        case "ask": "Question, Context, What the answer should cover"
        default: "Goal, Behavior (what the user or caller sees, step by step), Requirements, Edge cases, Out of scope, Acceptance criteria"
        }
    }

    private static func format(level: String, preset: String, focus: String) -> String {
        switch level {
        case "s":
            return "plain prose, one to four sentences, no headings and no bullet points. Make the request clear " +
                "and unambiguous, phrased as \(presetName(preset)); add only what it clearly implies."
        case "m":
            return "one sentence with the goal, then three to six short bullet points covering \(keyPoints(preset)). " +
                "No headings. Leave out points the request gives nothing for."
        case "l":
            return "short Markdown headings (##): \(sections(preset)). One to four brief bullet points under each; " +
                "leave out any section that would be empty or guesswork."
        default:
            return "Markdown headings (##): \(sections(preset)), then Things to consider (\(focusChecklist(focus)) " +
                "Keep only the points that matter here) and How to verify (\(focusVerification(focus))). " +
                "Bullet points, no long paragraphs. Ask the agent to read the relevant code first and match its patterns."
        }
    }

    private static func focusName(_ focus: String) -> String {
        switch focus {
        case "backend": "backend (server, APIs, data, infrastructure)"
        case "ui": "UI / frontend (screens, components, interaction, visual design)"
        default: "full stack (backend and UI together)"
        }
    }

    private static func focusTerms(_ focus: String) -> String {
        switch focus {
        case "backend": "endpoints, data models, persistence, validation, errors, performance"
        case "ui": "screens, components, layout, states, interaction, accessibility"
        default: "the UI flow, the API between UI and backend, and the data behind it"
        }
    }

    private static func focusChecklist(_ focus: String) -> String {
        let backend = "API contract and backward compatibility; data model and migrations; input validation; " +
            "error handling and failure modes; transactions and concurrency; performance (queries, N+1, caching); " +
            "security (authorization, secrets, injection); logging and observability; unit and integration tests."
        let ui = "layout and visual hierarchy; consistency with the existing components and design tokens; " +
            "every state (empty, loading, error, long content, many items); responsive sizes; keyboard use and focus; " +
            "accessibility (labels, contrast); motion; light and dark mode where the app has them."
        switch focus {
        case "backend": return backend
        case "ui": return ui
        default: return "Backend: \(backend) UI: \(ui) End to end: the data the UI needs from the API, " +
            "loading and error paths across the boundary, and keeping both sides in sync."
        }
    }

    private static func focusVerification(_ focus: String) -> String {
        switch focus {
        case "backend": "tests to add or run, requests to try, expected responses and data"
        case "ui": "run the app, look at the screen in each state, take a screenshot"
        default: "backend tests plus running the app through the whole flow"
        }
    }

    static func enhance(_ text: String, general: Bool = false, completion: @escaping (Result<String, Error>) -> Void) {
        let cfg = Config.current.composer
        let system = general ? generalSystemPrompt(cfg, inputWords: words(text)) : systemPrompt(cfg, inputWords: words(text))
        let polish = general && cfg.generalPreset == "polish"
        complete(system: system, user: text, temperature: polish ? 0.2 : temperature(cfg)) { result in
            completion(polish ? result.map(polishedText) : result)
        }
    }

    /// Rewrites only `selection` (a part of `text`) as `instruction` says; returns the new selection.
    static func editSelection(_ selection: String, in text: String, instruction: String,
                              completion: @escaping (Result<String, Error>) -> Void) {
        let lang = Config.current.composer.outputLanguage
        let system = """
        You edit one part of a developer's prompt for Claude Code, an AI coding agent.
        You get the whole prompt for context, the selected part, and an instruction saying how to change it.

        Rules:
        - Rewrite only the selected part, as the instruction says. Change nothing the instruction does not ask for.
        - Keep code, commands, file names, paths, identifiers, URLs, numbers and image placeholders such as \
        [Image #1] exactly as written, unless the instruction is about them.
        - Keep the selected part's language and format (plain text, bullet points, Markdown) unless the instruction \
        asks otherwise. If it has to be written fresh, write it in \(lang.isEmpty ? "English" : lang).
        - The result must fit back where the selected part was: same role in the sentence or list.
        - Output only the new text for the selected part: no quotes, no labels, no explanations, nothing else from \
        the prompt, no code fences around it.
        """
        let user = """
        <whole_prompt>
        \(text)
        </whole_prompt>

        <selected_part>
        \(selection)
        </selected_part>

        <instruction>
        \(instruction)
        </instruction>
        """
        complete(system: system, user: user, temperature: 0.3, completion: completion)
    }

    /// A tiny request, to check the key, URL and model from Settings.
    static func test(completion: @escaping (Result<String, Error>) -> Void) {
        complete(system: "Reply with the single word OK.", user: "ping", temperature: 0, completion: completion)
    }

    private static func complete(system: String, user: String, temperature: Double,
                                 completion: @escaping (Result<String, Error>) -> Void) {
        let cfg = Config.current.composer
        let key = cfg.apiKey.isEmpty ? (ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"] ?? "") : cfg.apiKey
        guard !key.isEmpty else {
            return completion(.failure(msg("No API key: set composer.apiKey in ~/.config/nav/config.json")))
        }
        let base = cfg.baseURL.isEmpty ? "https://api.deepseek.com" : cfg.baseURL
        guard let url = URL(string: base + "/chat/completions") else { return completion(.failure(msg("Bad baseURL"))) }
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(Req(
            model: cfg.model.isEmpty ? "deepseek-chat" : cfg.model,
            messages: [Msg(role: "system", content: system), Msg(role: "user", content: user)],
            temperature: temperature))

        URLSession.shared.dataTask(with: req) { data, resp, err in
            let result: Result<String, Error>
            if let err { result = .failure(err) }
            else if let data, let r = try? JSONDecoder().decode(Resp.self, from: data),
                    let out = r.choices.first?.message.content.trimmingCharacters(in: .whitespacesAndNewlines),
                    !out.isEmpty {
                result = .success(out)
            } else if let data, let e = try? JSONDecoder().decode(APIError.self, from: data) {
                result = .failure(msg(e.error.message))
            } else {
                result = .failure(msg("HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)"))
            }
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    static func msg(_ s: String) -> NSError { NSError(domain: "Nav", code: 1, userInfo: [NSLocalizedDescriptionKey: s]) }
}

// MARK: - iTerm2 bridge

enum ITerm {
    static var app: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: iTermBundleID).first
    }

    static var isFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == iTermBundleID
    }

    /// Frame of iTerm2's front window in Cocoa coordinates (bottom-left origin).
    static func frontWindowFrame() -> NSRect? {
        guard let pid = app?.processIdentifier,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"],
                  width > 200, height > 120
            else { continue }
            let primaryH = NSScreen.screens.first?.frame.height ?? 0
            return NSRect(x: x, y: primaryH - y - height, width: width, height: height)
        }
        return nil
    }

    struct TermFont { let font: NSFont; let hSpacing: CGFloat; let vSpacing: CGFloat }

    /// Font of the given iTerm2 profile (falls back to the default profile), read from iTerm2's preferences.
    static func font(profileName: String?) -> TermFont? {
        guard let d = UserDefaults(suiteName: iTermBundleID),
              let profiles = d.array(forKey: "New Bookmarks") as? [[String: Any]] else { return nil }
        let defaultGuid = d.string(forKey: "Default Bookmark Guid")
        let p = profiles.first { $0["Name"] as? String == profileName }
            ?? profiles.first { $0["Guid"] as? String == defaultGuid }
            ?? profiles.first
        guard let p, let spec = p["Normal Font"] as? String else { return nil }
        // Format: "<PostScriptName> <size>"
        let parts = spec.split(separator: " ")
        guard parts.count >= 2, let size = Double(parts.last!) else { return nil }
        let name = parts.dropLast().joined(separator: " ")
        guard let f = NSFont(name: name, size: size) else { return nil }
        func num(_ k: String) -> CGFloat {
            if let n = p[k] as? NSNumber { return CGFloat(n.doubleValue) }
            if let s = p[k] as? String, let v = Double(s) { return CGFloat(v) }
            return 1
        }
        return TermFont(font: f, hSpacing: num("Horizontal Spacing"), vSpacing: num("Vertical Spacing"))
    }

    struct SessionInfo: Equatable {
        let id: String, name: String, profile: String, path: String
        var tty = ""
        var label: String {
            let home = NSHomeDirectory()
            let p = path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
            return [name, p].filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    private static let infoQueue = DispatchQueue(label: "nav.composer.session-info")
    private static var infoScript: NSAppleScript?
    private static let infoSource = """
    tell application id "\(iTermBundleID)"
        tell current session of current window
            set sid to id
            set nm to name
            set pn to profile name
            set tt to tty
            try
                set pth to (variable named "session.path")
            on error
                set pth to ""
            end try
        end tell
    end tell
    return sid & (character id 31) & nm & (character id 31) & pn & (character id 31) & pth & (character id 31) & tt
    """

    /// Current session's id/name/profile/path. Runs on a private serial queue, calls back on main.
    static func currentSession(_ completion: @escaping (SessionInfo?) -> Void) {
        infoQueue.async {
            if infoScript == nil { infoScript = NSAppleScript(source: infoSource) }
            var err: NSDictionary?
            let out = infoScript?.executeAndReturnError(&err).stringValue
            var info: SessionInfo?
            if let parts = out?.components(separatedBy: "\u{1f}"), parts.count == 5, !parts[0].isEmpty {
                info = SessionInfo(id: parts[0], name: parts[1], profile: parts[2], path: parts[3], tty: parts[4])
            }
            DispatchQueue.main.async { completion(info) }
        }
    }

    /// Send text to the current session. User text is passed as argv, never interpolated into script source.
    /// Multi-line text is wrapped in bracketed-paste markers so TUIs like Claude Code receive it as one
    /// paste instead of submitting at the first newline.
    static func send(_ text: String, newline: Bool) {
        var payload = text
        if text.contains("\n") { payload = "\u{1b}[200~" + text + "\u{1b}[201~" }
        let script = """
        on run argv
            tell application id "\(iTermBundleID)"
                tell current session of current window
                    write text (item 1 of argv) newline \(newline ? "YES" : "NO")
                end tell
            end tell
        end run
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script, payload]
        let err = Pipe()
        p.standardError = err
        p.terminationHandler = { proc in
            if proc.terminationStatus != 0 {
                let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                NSLog("Nav composer: send failed: \(msg)")
            }
        }
        try? p.run()
    }

    private static let sendQueue = DispatchQueue(label: "nav.composer.send")

    /// Text with pasted images, for Claude Code: each image goes through the clipboard and ⌃V, which
    /// Claude Code attaches as "[Image #n]", the text around them is typed as usual. The clipboard
    /// is put back afterwards.
    static func send(_ parts: [ComposerImages.Part], newline: Bool) {
        sendQueue.async {
            let saved = DispatchQueue.main.sync { ComposerImages.saveClipboard() }
            for part in parts {
                switch part {
                case .text(let text):
                    writeAndWait(text.contains("\n") ? "\u{1b}[200~" + text + "\u{1b}[201~" : text, newline: false)
                case .image(let url):
                    guard DispatchQueue.main.sync(execute: { ComposerImages.copyToClipboard(url) }) else { continue }
                    writeAndWait("\u{16}", newline: false)          // ⌃V
                    Thread.sleep(forTimeInterval: 0.8)              // Claude Code reads the clipboard
                }
            }
            if newline {
                Thread.sleep(forTimeInterval: 0.3)
                writeAndWait("", newline: true)
            }
            DispatchQueue.main.sync { ComposerImages.restoreClipboard(saved) }
        }
    }

    private static func writeAndWait(_ payload: String, newline: Bool) {
        guard !payload.isEmpty || newline else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", """
            on run argv
                tell application id "\(iTermBundleID)" to tell current session of current window to write text (item 1 of argv) newline \(newline ? "YES" : "NO")
            end run
            """, payload]
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }
}

// MARK: - Panel

final class ComposerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class ComposerTextView: NSTextView {
    var onSubmit: ((Bool) -> Void)?       // Bool = press Enter after
    var onEnhance: ((Bool) -> Void)?      // Bool = send after enhancing
    var onHistory: ((Int) -> Void)?       // -1 older, +1 newer
    var onClose: (() -> Void)?
    var onLibrary: (() -> Void)?
    var onEditSelection: (() -> Void)?
    var onPasteImages: ((NSPasteboard) -> Bool)?   // true = the pasteboard held images and they were inserted
    var onOption: ((EnhanceKey) -> Void)?
    /// ⌘⌥= / ⌘⌥− / ⌘⌥0: text size; ⌘⇧= / ⌘⇧− / ⌘⇧0: buttons. 0 = back to the default.
    var onZoom: ((_ buttons: Bool, _ step: Int) -> Void)?

    private func zoomKey(_ event: NSEvent) -> (Bool, Int)? {
        let mods = event.modifierFlags.intersection([.control, .option, .shift, .command])
        guard mods == [.command, .option] || mods == [.command, .shift] else { return nil }
        let step: Int
        switch Int(event.keyCode) {
        case kVK_ANSI_Equal, kVK_ANSI_KeypadPlus: step = 1
        case kVK_ANSI_Minus, kVK_ANSI_KeypadMinus: step = -1
        case kVK_ANSI_0: step = 0
        default: return nil
        }
        return (mods.contains(.shift), step)
    }

    /// Enhance options from the keyboard: ⌘1–5 kind, ⌥1–5 size (⌘− / ⌘= one step), ⌘⇧1–3 area.
    enum EnhanceKey { case preset(Int), level(Int), levelStep(Int), focus(Int) }
    static let digitKeys = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5]

    private func enhanceKey(_ event: NSEvent) -> EnhanceKey? {
        let mods = event.modifierFlags.intersection([.control, .option, .shift, .command])
        let code = Int(event.keyCode)
        if let i = Self.digitKeys.firstIndex(of: code) {
            switch mods {
            case .command: return .preset(i)
            case .option: return .level(i)
            case [.command, .shift] where i < 3: return .focus(i)
            default: return nil
            }
        }
        guard mods == .command else { return nil }
        switch code {
        case kVK_ANSI_Minus, kVK_ANSI_KeypadMinus: return .levelStep(-1)
        case kVK_ANSI_Equal, kVK_ANSI_KeypadPlus: return .levelStep(1)
        default: return nil
        }
    }

    override func paste(_ sender: Any?) {
        if onPasteImages?(.general) == true { return }
        super.paste(sender)
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if Composer.enhanceShortcut.matches(event) { onEnhance?(false); return }
        if let key = enhanceKey(event) { onOption?(key); return }
        if let (buttons, step) = zoomKey(event) { onZoom?(buttons, step); return }
        switch Int(event.keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if mods.contains(.shift) { insertNewlineIgnoringFieldEditor(nil); return }
            if mods.contains(.option) { onEnhance?(true); return }
            onSubmit?(!mods.contains(.command)); return
        case kVK_UpArrow where isCaretOnFirstLine:
            onHistory?(-1); return
        case kVK_DownArrow where isCaretOnLastLine:
            onHistory?(1); return
        default: break
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if Composer.enhanceShortcut.matches(event) { onEnhance?(false); return true }
        if let key = enhanceKey(event) { onOption?(key); return true }
        if let (buttons, step) = zoomKey(event) { onZoom?(buttons, step); return true }
        // ⌘V with an image: the Edit menu's Paste is disabled for a plain-text view, so it never gets there.
        if Int(event.keyCode) == kVK_ANSI_V,
           event.modifierFlags.intersection([.control, .option, .shift, .command]) == .command,
           onPasteImages?(.general) == true {
            return true
        }
        if Int(event.keyCode) == kVK_ANSI_K,
           event.modifierFlags.intersection([.control, .option, .shift, .command]) == .command {
            onEditSelection?(); return true
        }
        if Int(event.keyCode) == kVK_ANSI_W,
           event.modifierFlags.intersection([.control, .option, .shift, .command]) == .command {
            onClose?(); return true
        }
        if Int(event.keyCode) == kVK_ANSI_P,
           event.modifierFlags.intersection([.control, .option, .shift, .command]) == .command {
            onLibrary?(); return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Esc has no meaning here; without this NSTextView would show word completions.
    override func cancelOperation(_ sender: Any?) {}

    private var caret: Int { selectedRange().location }
    /// On the first / last line as shown, wrapped lines included: only there ↑ / ↓ go to the history.
    private var isCaretOnFirstLine: Bool { caretLine.map { $0.minY <= lineRect(at: 0).minY + 1 } ?? true }
    private var isCaretOnLastLine: Bool {
        let length = (string as NSString).length
        return caretLine.map { $0.maxY >= lineRect(at: length).maxY - 1 } ?? true
    }

    private var caretLine: NSRect? { string.isEmpty ? nil : lineRect(at: caret) }

    /// The line fragment holding the character at `index` (the extra line after a final newline at the end).
    private func lineRect(at index: Int) -> NSRect {
        guard let lm = layoutManager, let tc = textContainer else { return .zero }
        lm.ensureLayout(for: tc)
        let length = (string as NSString).length
        if index >= length, !lm.extraLineFragmentRect.isEmpty { return lm.extraLineFragmentRect }
        let glyph = lm.glyphIndexForCharacter(at: min(index, max(length - 1, 0)))
        return lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
    }
}

final class Composer: NSObject, NSTextViewDelegate, NSWindowDelegate {
    let panel: ComposerPanel
    let textView = ComposerTextView()
    let scroll = NSScrollView()
    let title = NSTextField(labelWithString: "✦ Prompt")
    let hint = NSTextField(labelWithString: "")
    let placeholder = NSTextField(labelWithString: "Describe what you want… \(Composer.enhanceShortcut.label) to enhance with AI")
    let enhanceButton = NSButton(title: "✦ Enhance", target: nil, action: nil)
    let libraryButton = NSButton(title: "☰ Prompts", target: nil, action: nil)
    lazy var library: PromptLibraryController = {
        let c = PromptLibraryController()
        c.onUse = { [weak self] text in self?.usePrompt(text) }
        c.onClose = { [weak self] in self?.refocus() }
        return c
    }()
    let spinner = NSProgressIndicator()
    let closeButton = NSButton()
    /// ⌘K: a field over the text that says how to change the selection.
    let editBar = NSVisualEffectView()
    let editField = NSTextField()
    var editRange: NSRange?
    var dragging = false
    let thumbs = NSStackView()
    let thumbHeight: CGFloat = 52
    /// What kind of prompt, how much the AI adds, and the area; saved to the config.
    static let focuses = [("backend", "Backend", "Server, APIs, data"),
                          ("ui", "UI", "Screens, components, interaction"),
                          ("combined", "Both", "Backend and UI together")]
    let presetControl = NSSegmentedControl(labels: Enhancer.presets.map(\.1), trackingMode: .selectOne, target: nil, action: nil)
    let levelControl = NSSegmentedControl(labels: Enhancer.levels.map(\.1), trackingMode: .selectOne, target: nil, action: nil)
    let focusControl = NSSegmentedControl(labels: Composer.focuses.map(\.1), trackingMode: .selectOne, target: nil, action: nil)
    /// Per-tab state, keyed by iTerm2 session id.
    struct TabState { var text = ""; var history: [String] = []; var historyIndex = 0; var draft = "" }
    var tabs: [String: TabState] = [:]
    /// What ↑/↓ walk through: the Claude Code session's prompts in this tab, else what the composer sent.
    var navList: [String] = []
    /// Set while writing for an app other than iTerm2: where ↵ inserts the text.
    var general: GeneralTarget?
    var presetList: [(String, String, String)] { general != nil ? Enhancer.generalPresets : Enhancer.presets }
    var navigating = false
    var session: ITerm.SessionInfo?
    var state = TabState()          // live state of the current tab
    var followTimer: Timer?
    var sessionTimer: Timer?
    var enhancing = false
    let target = NSTextField(labelWithString: "")
    /// "≤ 110 words": the budget of the chosen size for the text as it is now.
    let budgetLabel = NSTextField(labelWithString: "")

    static var enhanceShortcut: Shortcut {
        Shortcut(Config.current.composer.enhanceShortcut) ?? Shortcut(keyCode: kVK_ANSI_I, modifiers: .command)
    }
    static var isGeneral = false
    static var defaultHint: String {
        isGeneral ? "↵ insert   ⇧↵ newline   \(enhanceShortcut.label) enhance   ⌥↵ enhance+insert   ⌘K edit selection   ⌘P prompts   ⌘W close"
                  : "↵ send   ⇧↵ newline   \(enhanceShortcut.label) enhance   ⌥↵ enhance+send   ⌘K edit selection   ⌘P prompts   ⌘W close"
    }
    let pad: CGFloat = 14
    /// Two rows: title, Enhance, target, hints, close; then kind, size, area.
    var scale: CGFloat = 1
    var row1: CGFloat { round(30 * scale) }
    var header: CGFloat { row1 + round(26 * scale) }
    var lastTermFont: ITerm.TermFont?
    let defaults = UserDefaults.standard

    // Persisted geometry: size + offset of panel's bottom-center from iTerm window's bottom-center.
    var savedSize: NSSize {
        get {
            let w = defaults.double(forKey: "composer.panelW"), h = defaults.double(forKey: "composer.panelH")
            return w > 0 && h > 0 ? NSSize(width: w, height: h) : NSSize(width: 680, height: 180)
        }
        set { defaults.set(newValue.width, forKey: "composer.panelW"); defaults.set(newValue.height, forKey: "composer.panelH") }
    }
    var savedOffset: NSPoint {
        get { defaults.object(forKey: "composer.panelDY") == nil ? NSPoint(x: 0, y: 28)
              : NSPoint(x: defaults.double(forKey: "composer.panelDX"), y: defaults.double(forKey: "composer.panelDY")) }
        set { defaults.set(newValue.x, forKey: "composer.panelDX"); defaults.set(newValue.y, forKey: "composer.panelDY") }
    }

    override init() {
        panel = ComposerPanel(contentRect: NSRect(origin: .zero, size: NSSize(width: 680, height: 180)),
                           styleMask: [.nonactivatingPanel, .titled, .resizable, .fullSizeContentView],
                           backing: .buffered, defer: false)
        super.init()
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        [.closeButton, .miniaturizeButton, .zoomButton].forEach { panel.standardWindowButton($0)?.isHidden = true }
        panel.isMovable = true
        panel.isMovableByWindowBackground = true   // drag it by the header
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.minSize = NSSize(width: 360, height: 116)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.delegate = self

        let fx = NSVisualEffectView()
        fx.material = .hudWindow
        fx.blendingMode = .behindWindow
        fx.state = .active
        panel.contentView = fx
        let b = fx.bounds

        title.font = .systemFont(ofSize: 11, weight: .semibold)
        title.textColor = .secondaryLabelColor
        title.sizeToFit()
        title.frame.origin = NSPoint(x: pad, y: b.height - row1 + 8)
        title.autoresizingMask = [.minYMargin]
        fx.addSubview(title)

        enhanceButton.bezelStyle = .inline
        enhanceButton.controlSize = .small
        enhanceButton.font = .systemFont(ofSize: 10.5, weight: .semibold)
        enhanceButton.toolTip = "Enhance with AI (\(Composer.enhanceShortcut.label))"
        enhanceButton.target = self
        enhanceButton.action = #selector(enhanceClicked)
        enhanceButton.refusesFirstResponder = true
        enhanceButton.sizeToFit()
        enhanceButton.frame.origin = NSPoint(x: title.frame.maxX + 8, y: b.height - row1 + 5)
        enhanceButton.autoresizingMask = [.minYMargin]
        fx.addSubview(enhanceButton)

        libraryButton.bezelStyle = .inline
        libraryButton.controlSize = .small
        libraryButton.toolTip = "Prompts written before, searched by keywords (⌘P)"
        libraryButton.target = self
        libraryButton.action = #selector(libraryClicked)
        libraryButton.refusesFirstResponder = true
        libraryButton.autoresizingMask = [.minYMargin]
        fx.addSubview(libraryButton)

        var x = pad
        for (control, options, action) in [(presetControl, Enhancer.presets, #selector(presetChanged)),
                                           (levelControl, Enhancer.levels, #selector(levelChanged)),
                                           (focusControl, Composer.focuses, #selector(focusChanged))] {
            control.controlSize = .mini
            control.font = .systemFont(ofSize: 10, weight: .medium)
            for (i, option) in options.enumerated() {
                let key = control === presetControl ? "⌘\(i + 1)" : control === levelControl ? "⌥\(i + 1)" : "⌘⇧\(i + 1)"
                control.setToolTip("\(option.2)  (\(key))", forSegment: i)
                control.setLabel("", forSegment: i)
            }
            control.target = self
            control.action = action
            control.refusesFirstResponder = true   // keep typing in the text
            control.sizeToFit()
            control.frame.origin = NSPoint(x: x, y: b.height - header + 5)
            control.autoresizingMask = [.minYMargin]
            fx.addSubview(control)
            x = control.frame.maxX + 10
        }
        budgetLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        budgetLabel.textColor = .tertiaryLabelColor
        budgetLabel.toolTip = "The most words the rewrite may use at this size"
        budgetLabel.frame = NSRect(x: x, y: b.height - header + 7, width: 120, height: 14)
        budgetLabel.autoresizingMask = [.minYMargin]
        fx.addSubview(budgetLabel)
        syncEnhanceOptions()

        target.font = .systemFont(ofSize: 10.5, weight: .medium)
        target.textColor = .controlAccentColor
        target.lineBreakMode = .byTruncatingMiddle
        target.autoresizingMask = [.minYMargin]
        fx.addSubview(target)

        hint.stringValue = Self.defaultHint
        hint.font = .systemFont(ofSize: 10.5, weight: .medium)
        hint.textColor = .tertiaryLabelColor
        hint.alignment = .right
        hint.lineBreakMode = .byTruncatingHead
        hint.autoresizingMask = [.minYMargin]
        fx.addSubview(hint)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close")
        closeButton.contentTintColor = .tertiaryLabelColor
        closeButton.isBordered = false
        closeButton.imagePosition = .imageOnly
        closeButton.refusesFirstResponder = true
        closeButton.toolTip = "Close (⌘W)"
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        closeButton.frame = NSRect(x: b.width - pad - 16, y: b.height - row1 + 7, width: 16, height: 16)
        closeButton.autoresizingMask = [.minXMargin, .minYMargin]
        fx.addSubview(closeButton)

        spinner.frame = NSRect(x: b.width - pad - 40, y: b.height - row1 + 7, width: 16, height: 16)
        spinner.autoresizingMask = [.minXMargin, .minYMargin]
        fx.addSubview(spinner)
        layoutHeader()

        let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        textView.font = font
        textView.textColor = .labelColor
        textView.insertionPointColor = .controlAccentColor
        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.textContainer?.lineFragmentPadding = 0
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = self
        textView.onSubmit = { [weak self] nl in self?.submit(newline: nl) }
        textView.onEnhance = { [weak self] send in self?.enhance(thenSend: send) }
        textView.onHistory = { [weak self] d in self?.navigateHistory(d) }
        textView.onClose = { [weak self] in self?.hide() }
        textView.onLibrary = { [weak self] in self?.toggleLibrary() }
        textView.onEditSelection = { [weak self] in self?.toggleEditBar() }
        textView.onPasteImages = { [weak self] pb in self?.pasteImages(from: pb) ?? false }
        textView.onOption = { [weak self] key in self?.pick(key) }
        textView.onZoom = { [weak self] buttons, step in self?.zoom(buttons: buttons, step: step) }

        scroll.frame = NSRect(x: pad, y: pad - 4, width: b.width - pad * 2, height: b.height - header - pad + 4)
        scroll.autoresizingMask = [.width, .height]
        scroll.documentView = textView
        textView.frame = NSRect(origin: .zero, size: scroll.contentSize)
        textView.minSize = NSSize(width: 0, height: scroll.contentSize.height)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        fx.addSubview(scroll)

        placeholder.font = font
        placeholder.textColor = .placeholderTextColor
        placeholder.sizeToFit()
        placeholder.frame.origin = NSPoint(x: pad, y: scroll.frame.maxY - placeholder.frame.height - 2)
        placeholder.autoresizingMask = [.minYMargin]
        fx.addSubview(placeholder)

        thumbs.orientation = .horizontal
        thumbs.spacing = 8
        thumbs.alignment = .bottom
        thumbs.frame = NSRect(x: pad, y: pad - 4, width: b.width - pad * 2, height: thumbHeight)
        thumbs.autoresizingMask = [.width]
        thumbs.isHidden = true
        fx.addSubview(thumbs)

        editBar.material = .popover
        editBar.state = .active
        editBar.wantsLayer = true
        editBar.layer?.cornerRadius = 8
        editBar.layer?.borderWidth = 1
        editBar.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.6).cgColor
        editBar.frame = NSRect(x: pad, y: b.height - header - 34, width: b.width - pad * 2, height: 30)
        editBar.autoresizingMask = [.width, .minYMargin]
        editBar.isHidden = true
        let icon = NSTextField(labelWithString: "✎")
        icon.font = .systemFont(ofSize: 13, weight: .semibold)
        icon.textColor = .controlAccentColor
        icon.frame = NSRect(x: 8, y: 6, width: 16, height: 18)
        editBar.addSubview(icon)
        editField.placeholderString = "How should the selected text change?  ↵ apply"
        editField.font = .systemFont(ofSize: 12.5)
        editField.isBordered = false
        editField.drawsBackground = false
        editField.focusRingType = .none
        editField.frame = NSRect(x: 28, y: 6, width: editBar.frame.width - 56, height: 18)
        editField.autoresizingMask = [.width]
        editField.target = self
        editField.action = #selector(applyEdit)
        editBar.addSubview(editField)
        let cancel = ActionButton(symbol: "xmark", action: { [weak self] in self?.closeEditBar() })
        cancel.contentTintColor = .secondaryLabelColor
        cancel.toolTip = "Cancel (⌘K)"
        cancel.frame = NSRect(x: editBar.frame.width - 24, y: 7, width: 16, height: 16)
        cancel.autoresizingMask = [.minXMargin]
        editBar.addSubview(cancel)
        fx.addSubview(editBar)
        applyScale()
    }

    // MARK: Edit selection (⌘K)

    func toggleEditBar() {
        if !editBar.isHidden { return closeEditBar() }
        let range = textView.selectedRange()
        guard !enhancing, range.length > 0 else {
            hint.stringValue = "select some text first, then ⌘K"
            NSSound.beep()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                if self?.enhancing == false { self?.hint.stringValue = Self.defaultHint }
            }
            return
        }
        editRange = range
        textView.showFindIndicator(for: range)
        editBar.isHidden = false
        scroll.frame.size.height -= 36      // the text moves down, under the bar
        panel.makeFirstResponder(editField)
    }

    func closeEditBar() {
        guard !editBar.isHidden else { return }
        editBar.isHidden = true
        scroll.frame.size.height += 36
        editField.stringValue = ""
        if let r = editRange, NSMaxRange(r) <= (textView.string as NSString).length { textView.setSelectedRange(r) }
        editRange = nil
        panel.makeFirstResponder(textView)
    }

    @objc private func applyEdit() {
        let instruction = editField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = editRange, !instruction.isEmpty, !enhancing,
              NSMaxRange(range) <= (textView.string as NSString).length else { return }
        let text = textView.string
        let selection = (text as NSString).substring(with: range)
        // The model trims; put back the selection's own leading / trailing whitespace.
        let lead = String(selection.prefix { $0.isWhitespace }), trail = String(selection.reversed().prefix { $0.isWhitespace }.reversed())
        enhancing = true
        editField.isEnabled = false
        textView.isEditable = false
        spinner.startAnimation(nil)
        hint.stringValue = "editing the selection with AI…"
        Enhancer.editSelection(selection, in: text, instruction: instruction) { [weak self] result in
            guard let self else { return }
            self.enhancing = false
            self.editField.isEnabled = true
            self.textView.isEditable = true
            self.spinner.stopAnimation(nil)
            switch result {
            case .success(let out) where self.textView.string == text:
                let replacement = lead + out + trail
                if self.textView.shouldChangeText(in: range, replacementString: replacement) {
                    self.textView.textStorage?.replaceCharacters(in: range, with: NSAttributedString(string: replacement, attributes: self.textView.typingAttributes))
                    self.textView.didChangeText()
                }
                self.editRange = NSRange(location: range.location, length: (replacement as NSString).length)
                self.hint.stringValue = Self.defaultHint
                self.closeEditBar()
            case .success:
                self.hint.stringValue = "⚠︎ the text changed meanwhile, nothing replaced"
            case .failure(let e):
                self.hint.stringValue = "⚠︎ " + e.localizedDescription
                NSSound.beep()
            }
        }
    }

    var isVisible: Bool { panel.isVisible }

    func toggle() { isVisible ? hide() : show() }

    private func syncEnhanceOptions() {
        let cfg = Config.current.composer
        let preset = general != nil ? cfg.generalPreset : cfg.enhancePreset
        presetControl.selectedSegment = presetList.firstIndex { $0.0 == preset } ?? 0
        levelControl.selectedSegment = Enhancer.levels.firstIndex { $0.0 == cfg.enhanceLevel } ?? 2
        focusControl.selectedSegment = Composer.focuses.firstIndex { $0.0 == cfg.enhanceFocus } ?? 2
        // Grammar fixes don't depend on the kind or the area; Polish (other apps) has no size.
        let polish = general != nil && cfg.generalPreset == "polish"
        presetControl.isEnabled = general != nil || cfg.enhanceLevel != "fix"
        focusControl.isEnabled = cfg.enhanceLevel != "fix"
        levelControl.isEnabled = !polish
        for control in [presetControl, focusControl, levelControl] {
            control.alphaValue = control.isEnabled ? 1 : 0.4   // the drawn labels don't dim by themselves
        }
        updateBudget()
    }

    private func updateBudget() {
        let cfg = Config.current.composer
        let w = Enhancer.words(textView.string)
        let polish = general != nil && cfg.generalPreset == "polish"
        budgetLabel.stringValue = (polish ? nil : Enhancer.wordBudget(level: cfg.enhanceLevel, inputWords: w))
            .map { "\(w) → ≤ \($0) words" } ?? "\(w) words, same length"
        layoutHeader()
    }

    // MARK: Size of the buttons and the text

    /// ⌘⇧= / ⌘⇧− / ⌘⇧0 (buttons) and ⌘⌥= / ⌘⌥− / ⌘⌥0 (text), saved to the config.
    func zoom(buttons: Bool, step: Int) {
        var config = Config.current
        if buttons {
            let now = config.composer.uiScale
            config.composer.uiScale = step == 0 ? 1 : min(max((now * 10 + Double(step)).rounded() / 10, 0.8), 2)
            config.save()
            applyScale()
            flashHint("Buttons \(Int((config.composer.uiScale * 100).rounded()))%   ⌘⇧= bigger  ⌘⇧− smaller  ⌘⇧0 default")
        } else {
            let now = config.composer.textSize > 0 ? config.composer.textSize : Double(textView.font?.pointSize ?? 14)
            config.composer.textSize = step == 0 ? 0 : min(max(now + Double(step), 9), 40)
            config.save()
            applyTermFont(lastTermFont)
            let pt = Int(textView.font?.pointSize ?? 14)
            flashHint("Text \(pt) pt\(step == 0 ? " (as in iTerm2)" : "")   ⌘⌥= bigger  ⌘⌥− smaller  ⌘⌥0 as in iTerm2")
        }
    }

    /// Lays out the header at the configured size: fonts, controls, both rows, and the text under them.
    func applyScale() {
        scale = CGFloat(min(max(Config.current.composer.uiScale, 0.8), 2))
        guard let b = panel.contentView?.bounds else { return }
        closeEditBar()
        func centered(_ v: NSView, x: CGFloat, rowTop: CGFloat, rowHeight: CGFloat) {
            v.frame.origin = NSPoint(x: x, y: b.height - rowTop - rowHeight + (rowHeight - v.frame.height) / 2)
        }
        title.font = .systemFont(ofSize: 11 * scale, weight: .semibold)
        title.sizeToFit()
        centered(title, x: pad, rowTop: 0, rowHeight: row1)
        enhanceButton.controlSize = scale >= 1.3 ? .regular : .small
        enhanceButton.attributedTitle = NSAttributedString(string: enhanceButton.title, attributes: [
            .font: NSFont.systemFont(ofSize: 10.5 * scale, weight: .semibold), .foregroundColor: NSColor.labelColor])
        enhanceButton.sizeToFit()
        centered(enhanceButton, x: title.frame.maxX + 8 * scale, rowTop: 0, rowHeight: row1)
        libraryButton.controlSize = enhanceButton.controlSize
        libraryButton.attributedTitle = NSAttributedString(string: libraryButton.title, attributes: [
            .font: NSFont.systemFont(ofSize: 10.5 * scale, weight: .semibold), .foregroundColor: NSColor.labelColor])
        libraryButton.sizeToFit()
        centered(libraryButton, x: enhanceButton.frame.maxX + 6 * scale, rowTop: 0, rowHeight: row1)

        let icon = 16 * scale
        closeButton.imageScaling = .scaleProportionallyUpOrDown
        closeButton.frame.size = NSSize(width: icon, height: icon)
        centered(closeButton, x: b.width - pad - icon, rowTop: 0, rowHeight: row1)
        spinner.controlSize = scale >= 1.3 ? .regular : .small
        spinner.frame.size = NSSize(width: icon, height: icon)
        centered(spinner, x: closeButton.frame.minX - 8 - icon, rowTop: 0, rowHeight: row1)

        for f in [target, hint] { f.font = .systemFont(ofSize: 10.5 * scale, weight: .medium) }
        budgetLabel.font = .monospacedDigitSystemFont(ofSize: 10 * scale, weight: .medium)

        var x = pad
        let groups: [(NSSegmentedControl, [String], (Int) -> String)] = [
            (presetControl, presetList.map(\.1), { "⌘\($0 + 1)" }),
            (levelControl, Enhancer.levels.map(\.1), { "⌥\($0 + 1)" }),
            (focusControl, Composer.focuses.map(\.1), { "⌘⇧\($0 + 1)" }),
        ]
        presetControl.segmentCount = presetList.count
        for (i, option) in presetList.enumerated() { presetControl.setToolTip("\(option.2)  (⌘\(i + 1))", forSegment: i) }
        focusControl.isHidden = general != nil   // backend / UI is about code
        title.stringValue = general != nil ? "✦ Write" : "✦ Prompt"
        placeholder.stringValue = general.map { "Write anything… \(Composer.enhanceShortcut.label) to enhance, ↵ puts it into \($0.name)" }
            ?? "Describe what you want… \(Composer.enhanceShortcut.label) to enhance with AI"
        placeholder.sizeToFit()
        for (control, names, key) in groups {
            control.controlSize = scale < 1.15 ? .mini : scale < 1.45 ? .small : .regular
            for (i, name) in names.enumerated() {
                // The shortcut is on the button: "Spec ⌘1", the key smaller and dimmer.
                let image = Self.segmentImage(name, key(i), scale: scale)
                control.setImage(image, forSegment: i)
                control.setWidth(image.size.width + 10 * scale, forSegment: i)
            }
            control.sizeToFit()
            centered(control, x: x, rowTop: row1, rowHeight: header - row1)
            x = control.frame.maxX + 10 * scale
        }

        editBar.frame = NSRect(x: pad, y: b.height - header - 34, width: b.width - pad * 2, height: 30)
        let bottom = pad - 4 + (thumbs.isHidden ? 0 : thumbHeight + 8)
        scroll.frame = NSRect(x: pad, y: bottom, width: b.width - pad * 2, height: b.height - header - bottom)
        placeholder.frame.origin = NSPoint(x: pad, y: scroll.frame.maxY - placeholder.frame.height - 2)
        layoutHeader()
    }

    /// A segment's face: its name, then its shortcut in a smaller, dimmer font. Drawn when shown,
    /// so the colors follow light and dark mode.
    static func segmentImage(_ name: String, _ key: String, scale: CGFloat = 1) -> NSImage {
        let nameAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10 * scale, weight: .medium)]
        let keyAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 8.5 * scale, weight: .medium)]
        let n = (name as NSString).size(withAttributes: nameAttrs), k = (key as NSString).size(withAttributes: keyAttrs)
        let size = NSSize(width: ceil(n.width + 4 + k.width), height: ceil(n.height))
        let image = NSImage(size: size, flipped: false) { _ in
            var a = nameAttrs; a[.foregroundColor] = NSColor.labelColor
            (name as NSString).draw(at: .zero, withAttributes: a)
            var b = keyAttrs; b[.foregroundColor] = NSColor.tertiaryLabelColor
            (key as NSString).draw(at: NSPoint(x: n.width + 4, y: (n.height - k.height) / 2), withAttributes: b)
            return true
        }
        image.isTemplate = false
        return image
    }

    /// A keyboard shortcut picked an option: select it as a click would, and say what it is now.
    private func pick(_ key: ComposerTextView.EnhanceKey) {
        let control: NSSegmentedControl, index: Int
        switch key {
        case .preset(let i): (control, index) = (presetControl, i)
        case .level(let i): (control, index) = (levelControl, i)
        case .levelStep(let d): (control, index) = (levelControl, levelControl.selectedSegment + d)
        case .focus(let i): (control, index) = (focusControl, i)
        }
        guard control.isEnabled, !control.isHidden, (0..<control.segmentCount).contains(index) else { NSSound.beep(); return }
        control.selectedSegment = index
        _ = control.target?.perform(control.action, with: control)
        let names = [presetList.map(\.2), Enhancer.levels.map(\.2), Composer.focuses.map(\.2)]
        let group = control === presetControl ? 0 : control === levelControl ? 1 : 2
        flashHint("\(control.label(forSegment: index) ?? ""): \(names[group][index])")
    }

    private func flashHint(_ text: String) {
        guard !enhancing else { return }
        hint.stringValue = text
        let shown = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            if self?.enhancing == false, self?.hint.stringValue == shown { self?.hint.stringValue = Self.defaultHint }
        }
    }

    @objc private func presetChanged() {
        var config = Config.current
        let id = presetList[max(presetControl.selectedSegment, 0)].0
        if general != nil { config.composer.generalPreset = id } else { config.composer.enhancePreset = id }
        config.save()
        syncEnhanceOptions()
        panel.makeFirstResponder(textView)
    }

    @objc private func levelChanged() {
        var config = Config.current
        config.composer.enhanceLevel = Enhancer.levels[max(levelControl.selectedSegment, 0)].0
        config.save()
        syncEnhanceOptions()
        panel.makeFirstResponder(textView)
    }

    @objc private func focusChanged() {
        var config = Config.current
        config.composer.enhanceFocus = Composer.focuses[max(focusControl.selectedSegment, 0)].0
        config.save()
        panel.makeFirstResponder(textView)
    }

    func show() {
        syncEnhanceOptions()
        if CGFloat(Config.current.composer.uiScale) != scale { applyScale() }
        if general != nil { leaveGeneral() }
        Composer.isGeneral = false
        hint.stringValue = Self.defaultHint
        applyScale()
        dragging = false
        if session != nil { applyTermFont(lastTermFont) }   // the text size may have changed in Settings
        guard let frame = ITerm.frontWindowFrame() else { NSSound.beep(); return }
        place(over: frame)
        panel.orderFrontRegardless()
        panel.makeKey()
        panel.makeFirstResponder(textView)
        startFollowing()
        if session == nil { applyTermFont(ITerm.font(profileName: nil)) }
        refreshSession()
        sessionTimer?.invalidate()
        sessionTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.refreshSession()
        }
    }

    private var sessionQueryInFlight = false

    private func refreshSession() {
        guard !sessionQueryInFlight else { return }
        sessionQueryInFlight = true
        ITerm.currentSession { [weak self] info in
            guard let self else { return }
            self.sessionQueryInFlight = false
            guard let info, info != self.session, self.general == nil else { return }
            self.switchTo(info)
        }
    }

    /// Swap per-tab draft/history when the active iTerm2 session changes; refresh font + target label.
    private func switchTo(_ info: ITerm.SessionInfo) {
        let old = session
        if let old, old.id != info.id {
            navigating = false
            state.text = textView.string
            tabs[old.id] = state
            state = tabs[info.id] ?? TabState()
            setText(state.text)
            textView.undoManager?.removeAllActions()
        } else if old == nil {
            state = tabs[info.id] ?? state
            if textView.string.isEmpty, !state.text.isEmpty { setText(state.text) }   // back from another app
        }
        if old?.profile != info.profile { applyTermFont(ITerm.font(profileName: info.profile)) }
        session = info
        target.stringValue = "→ " + info.label
        target.toolTip = "Sending to: \(info.name)\n\(info.path)"
        layoutHeader()
    }

    func windowDidResize(_ notification: Notification) { layoutHeader() }

    /// title · [Enhance] · → target ……… hints · spinner
    private func layoutHeader() {
        guard let b = panel.contentView?.bounds else { return }
        let lh = ceil(13 * scale + 2)
        let y = b.height - row1 + (row1 - lh) / 2
        target.sizeToFit()
        let x0 = libraryButton.frame.maxX + 10 * scale
        let right = spinner.frame.minX - 6
        let avail = right - x0
        let tw = min(target.frame.width, max(avail * 0.45, 80))
        target.frame = NSRect(x: x0, y: y, width: tw, height: lh)
        budgetLabel.sizeToFit()
        budgetLabel.frame = NSRect(x: x0 + tw + 12, y: y, width: budgetLabel.frame.width, height: lh)
        let hx = budgetLabel.frame.maxX + 12
        hint.frame = NSRect(x: hx, y: y, width: max(right - hx, 0), height: lh)
        hint.isHidden = hint.frame.width < 60
    }

    /// Match iTerm2's font, size, and cell spacing.
    func applyTermFont(_ tf: ITerm.TermFont?) {
        if general == nil { lastTermFont = tf }
        let tf = general == nil ? tf : nil      // other apps: the system font, no terminal spacing
        var font = general == nil ? tf?.font ?? NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
                                  : NSFont.systemFont(ofSize: 14)
        let size = Config.current.composer.textSize
        if size > 0 { font = NSFont(descriptor: font.fontDescriptor, size: size) ?? font }
        let advance = font.maximumAdvancement.width
        let kern = advance * ((tf?.hSpacing ?? 1) - 1)
        let para = NSMutableParagraphStyle()
        para.lineHeightMultiple = tf?.vSpacing ?? 1
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font, .kern: kern, .paragraphStyle: para, .foregroundColor: NSColor.labelColor,
        ]
        textView.font = font
        textView.typingAttributes = attrs
        if let ts = textView.textStorage, ts.length > 0 {
            ts.setAttributes(attrs, range: NSRange(location: 0, length: ts.length))
        }
        placeholder.font = font
        placeholder.sizeToFit()
        placeholder.frame.origin = NSPoint(x: pad, y: scroll.frame.maxY - placeholder.frame.height - 2)
    }

    func hide() {
        let wasGeneral = general != nil
        dismissQuietly()
        if !wasGeneral { ITerm.app?.activate() }   // another app is still active: leave it be
    }

    /// Hide without re-activating iTerm2 (used when the user switches to another app).
    func dismissQuietly() {
        followTimer?.invalidate(); followTimer = nil
        sessionTimer?.invalidate(); sessionTimer = nil
        panel.orderOut(nil)
        if library.isVisible { library.hide() }
        if general != nil { leaveGeneral() }
    }

    private func startFollowing() {
        followTimer?.invalidate()
        followTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self, !self.panel.inLiveResize, let f = ITerm.frontWindowFrame() else { return }
            if self.dragging {
                // Dragged by the user: follow again once the mouse is up, from where it was dropped.
                guard NSEvent.pressedMouseButtons == 0 else { return }
                self.dragging = false
                self.saveGeometry()
            }
            self.place(over: f)
        }
    }

    /// Position from remembered size + offset, clamped so it fits inside the iTerm window.
    func place(over win: NSRect) {
        let s = savedSize, o = savedOffset
        let w = min(s.width, win.width - 16), h = min(s.height, win.height - 16)
        var x = win.midX + o.x - w / 2
        var y = win.minY + o.y
        x = max(win.minX + 8, min(x, win.maxX - 8 - w))
        y = max(win.minY + 8, min(y, win.maxY - 8 - h))
        let f = NSRect(x: x.rounded(), y: y.rounded(), width: w.rounded(), height: h.rounded())
        if panel.frame != f { panel.setFrame(f, display: true) }
    }

    /// Only user drags send this (not setFrame), so following pauses until the mouse is released.
    func windowWillMove(_ notification: Notification) { if general == nil { dragging = true } }

    func windowDidEndLiveResize(_ notification: Notification) { saveGeometry() }

    /// Size and position relative to the iTerm2 window, kept in Nav's defaults across launches.
    private func saveGeometry() {
        let f = panel.frame
        if general != nil {
            defaults.set(f.width, forKey: "composer.generalW"); defaults.set(f.height, forKey: "composer.generalH")
            return
        }
        savedSize = f.size
        if let win = ITerm.frontWindowFrame() {
            savedOffset = NSPoint(x: f.midX - win.midX, y: f.minY - win.minY)
        }
    }

    func textDidChange(_ notification: Notification) {
        placeholder.isHidden = !textView.string.isEmpty
        updateThumbnails()
        updateBudget()
        textView.scrollRangeToVisible(textView.selectedRange())
    }

    private func submit(newline: Bool) {
        guard !enhancing else { return }
        let text = textView.string
        if let g = general {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return NSSound.beep() }
            let parts: [ComposerImages.Part] = ComposerImages.numbers(in: text).isEmpty ? [.text(text)] : ComposerImages.parts(text)
            if state.history.last != text { state.history.append(text) }
            state.historyIndex = state.history.count
            PromptStore.record(text, place: g.name)
            state.draft = ""
            setText("")
            dismissQuietly()
            GeneralInsert.insert(parts, into: g.app)
            return
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if newline { ITerm.send("", newline: true) }
            return
        }
        if ComposerImages.numbers(in: text).isEmpty {
            ITerm.send(text, newline: newline)
        } else if let name = session?.name, name.hasSuffix("(claude)") || ClaudeState(title: name) != nil {
            ITerm.send(ComposerImages.parts(text), newline: newline)      // attached, as [Image #n]
        } else {
            ITerm.send(ComposerImages.expand(text), newline: newline)     // a shell: the file paths
        }
        if state.history.last != text { state.history.append(text) }
        state.historyIndex = state.history.count
        // Claude Code keeps its own history; that's read too, so only other tabs are logged here.
        if !(session.map { $0.name.hasSuffix("(claude)") || ClaudeState(title: $0.name) != nil } ?? false) {
            PromptStore.record(text, place: session?.path ?? "iTerm2")
        }
        navigating = false
        hint.stringValue = Self.defaultHint
        state.draft = ""
        setText("")
    }

    @objc private func closeClicked() { hide() }

    @objc private func enhanceClicked() { enhance(thenSend: false) }

    @objc private func libraryClicked() { toggleLibrary() }

    func toggleLibrary() { library.toggle(over: panel.frame) }

    /// A prompt picked in the library: into the text, ⌘Z brings back what was there.
    func usePrompt(_ text: String) {
        if !isVisible { show() }
        navigating = false
        replaceUndoably(with: text)
        hint.stringValue = "✦ From your prompts   ⌘Z undo"
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            if self?.hint.stringValue.hasPrefix("✦ From") == true { self?.hint.stringValue = Self.defaultHint }
        }
        refocus()
    }

    private func refocus() {
        guard isVisible else { return }
        panel.makeKey()
        panel.makeFirstResponder(textView)
    }

    private func enhance(thenSend: Bool) {
        let text = textView.string
        guard !enhancing, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        enhancing = true
        enhanceButton.isEnabled = false
        textView.isEditable = false
        spinner.startAnimation(nil)
        hint.stringValue = "enhancing with AI…"
        let origin = session?.id
        Enhancer.enhance(text, general: general != nil) { [weak self] result in
            guard let self else { return }
            if let origin, origin != self.session?.id {
                // User switched tabs meanwhile: park the result in the original tab's draft.
                self.enhancing = false
                self.enhanceButton.isEnabled = true
                self.textView.isEditable = true
                self.spinner.stopAnimation(nil)
                self.hint.stringValue = Self.defaultHint
                if case .success(let out) = result { self.tabs[origin, default: TabState()].text = out }
                return
            }
            self.enhancing = false
            self.enhanceButton.isEnabled = true
            self.textView.isEditable = true
            self.spinner.stopAnimation(nil)
            switch result {
            case .success(let out):
                let before = Enhancer.words(text)
                self.replaceUndoably(with: out)
                if self.general != nil, Config.current.composer.generalPreset == "polish" {
                    let n = Enhancer.lastEdits.count
                    self.hint.stringValue = n == 0 ? "✦ Nothing to polish" : "✦ Polished: \(n) change\(n == 1 ? "" : "s")   ⌘Z undo"
                    self.hint.toolTip = Enhancer.lastEdits.joined(separator: "\n")
                } else {
                    self.hint.stringValue = "✦ \(before) → \(Enhancer.words(out)) words   ⌘Z undo"
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                    if self?.enhancing == false { self?.hint.stringValue = Self.defaultHint }
                }
                if thenSend { self.submit(newline: true) }
            case .failure(let e):
                self.hint.stringValue = "⚠︎ " + e.localizedDescription
                NSSound.beep()
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                    if self?.enhancing == false { self?.hint.stringValue = Self.defaultHint }
                }
            }
        }
    }

    /// Replace all text through the text system so ⌘Z restores the original.
    private func replaceUndoably(with s: String) {
        let all = NSRange(location: 0, length: (textView.string as NSString).length)
        if textView.shouldChangeText(in: all, replacementString: s) {
            textView.textStorage?.replaceCharacters(in: all, with: NSAttributedString(string: s, attributes: textView.typingAttributes))
            textView.didChangeText()
        }
        textView.setSelectedRange(NSRange(location: (s as NSString).length, length: 0))
        textView.scrollToEndOfDocument(nil)
    }

    private func navigateHistory(_ delta: Int) {
        var fromClaude = false
        if !navigating {
            guard delta < 0 else { return }
            if let tty = session?.tty, let prompts = ClaudeHistory.prompts(tty: tty), !prompts.isEmpty {
                navList = prompts
                fromClaude = true
            } else {
                navList = state.history
            }
            guard !navList.isEmpty else { return }
            state.draft = textView.string
            state.historyIndex = navList.count
            navigating = true
        } else {
            fromClaude = navList != state.history
        }
        let next = max(0, min(navList.count, state.historyIndex + delta))
        guard next != state.historyIndex else { return }
        state.historyIndex = next
        if next == navList.count {
            navigating = false
            setText(state.draft)
            hint.stringValue = Self.defaultHint
        } else {
            setText(navList[next])
            hint.stringValue = "\(fromClaude ? "Claude Code history" : "Sent from here") · \(navList.count - next) of \(navList.count)   ↓ newer"
        }
    }

    private func setText(_ s: String) {
        textView.string = s
        if let ts = textView.textStorage, ts.length > 0 {
            ts.setAttributes(textView.typingAttributes, range: NSRange(location: 0, length: ts.length))
        }
        textView.setSelectedRange(NSRange(location: (s as NSString).length, length: 0))
        textDidChange(Notification(name: NSText.didChangeNotification))
    }
}


extension Composer {
    /// The global shortcut: from another app, bring iTerm2 forward first.
    func toggleFromShortcut() {
        if isVisible { return hide() }
        if ITerm.isFrontmost { return show() }
        if let app = NSWorkspace.shared.frontmostApplication,
           app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            return showGeneral(app)
        }
        guard let app = ITerm.app else { return NSSound.beep() }
        app.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.show() }
    }

    /// Hide when the user moves to an app other than iTerm2 or Nav.
    func observeFrontmostApp() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, self.isVisible else { return }
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let mine = ProcessInfo.processInfo.processIdentifier
            if let g = self.general {
                if app?.processIdentifier != g.app.processIdentifier, app?.processIdentifier != mine { self.dismissQuietly() }
            } else if app?.bundleIdentifier != iTermBundleID, app?.processIdentifier != mine {
                self.dismissQuietly()
            }
        }
    }
}

extension Composer {
    /// Opens the composer for another app, next to its focused field, with the field's selected text.
    func showGeneral(_ app: NSRunningApplication) {
        if let s = session {          // park the iTerm2 tab's draft; it comes back with that tab
            state.text = textView.string
            tabs[s.id] = state
            session = nil
        }
        let g = GeneralTarget.capture(app)
        general = g
        Composer.isGeneral = true
        state = tabs[g.key] ?? TabState()
        setText(g.selection.isEmpty ? state.text : g.selection)
        textView.undoManager?.removeAllActions()
        target.stringValue = "→ " + g.name + (g.selection.isEmpty ? "" : " · replaces the selection")
        target.toolTip = "↵ puts the text into \(g.name)'s focused field; nothing is sent"
        hint.stringValue = Self.defaultHint
        syncEnhanceOptions()
        applyScale()
        applyTermFont(nil)
        placeGeneral(g.anchor, isField: g.anchorIsField)
        panel.orderFrontRegardless()
        panel.makeKey()
        panel.makeFirstResponder(textView)
        layoutHeader()
    }

    /// Back to iTerm2 mode: the app's draft is kept for the next time.
    func leaveGeneral() {
        guard let g = general else { return }
        state.text = textView.string
        tabs[g.key] = state
        general = nil
        Composer.isGeneral = false
        state = TabState()
        setText("")
    }

    /// Under the field if it fits, else above it; a big field or a window gets it inside, near its bottom.
    func placeGeneral(_ anchor: NSRect?, isField: Bool) {
        let w0 = defaults.double(forKey: "composer.generalW"), h0 = defaults.double(forKey: "composer.generalH")
        var size = NSSize(width: w0 > 0 ? w0 : 680, height: h0 > 0 ? h0 : 200)
        let screen = NSScreen.screens.first { scr in anchor.map { scr.frame.contains(NSPoint(x: $0.midX, y: $0.midY)) } ?? false }
            ?? NSScreen.main ?? NSScreen.screens[0]
        let vis = screen.visibleFrame
        size.width = min(size.width, vis.width - 16)
        size.height = min(size.height, vis.height - 16)
        var origin: NSPoint
        if let a = anchor {
            let x = a.midX - size.width / 2
            if isField, a.height < 160, a.minY - 8 - size.height >= vis.minY {
                origin = NSPoint(x: x, y: a.minY - 8 - size.height)          // under the field
            } else if isField, a.height < 160, a.maxY + 8 + size.height <= vis.maxY {
                origin = NSPoint(x: x, y: a.maxY + 8)                        // above it
            } else {
                origin = NSPoint(x: x, y: max(a.minY, vis.minY) + 28)        // inside, near the bottom
            }
        } else {
            origin = NSPoint(x: vis.midX - size.width / 2, y: vis.midY - size.height / 2)
        }
        origin.x = max(vis.minX + 8, min(origin.x, vis.maxX - 8 - size.width))
        origin.y = max(vis.minY + 8, min(origin.y, vis.maxY - 8 - size.height))
        panel.setFrame(NSRect(origin: origin, size: size).integral, display: true)
    }
}

/// Nav is an agent app with no menu bar, so ⌘C/⌘V/⌘X/⌘A/⌘Z in its text fields need an Edit menu.
enum EditMenu {
    static func install() {
        let main = NSMenu()
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        NSApp.mainMenu = main
    }
}

// MARK: - Pasted images

/// Images pasted into the composer, saved as files. "[Image #n]" in the text stands for one;
/// sending puts its path there instead, which Claude Code attaches like a dragged-in file.
enum ComposerImages {
    static var files: [Int: URL] = [:]
    private static var next = 1
    static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nav-composer", isDirectory: true)
    private static let token = try! Regex(#"\[Image #(\d+)\]"#)

    enum Part { case text(String), image(URL) }

    /// The text split at its images.
    static func parts(_ text: String) -> [Part] {
        var parts: [Part] = []
        var rest = text[...]
        while let m = rest.firstMatch(of: token) {
            if m.range.lowerBound > rest.startIndex { parts.append(.text(String(rest[..<m.range.lowerBound]))) }
            let n = Int(rest[m.range].dropFirst(8).dropLast()) ?? 0
            parts.append(files[n].map(Part.image) ?? .text(String(rest[m.range])))
            rest = rest[m.range.upperBound...]
        }
        if !rest.isEmpty { parts.append(.text(String(rest))) }
        return parts
    }

    static func copyToClipboard(_ url: URL) -> Bool {
        guard let image = NSImage(contentsOf: url), let tiff = image.tiffRepresentation else { return false }
        let png = (try? Data(contentsOf: url)).flatMap { url.pathExtension.lowercased() == "png" ? $0 : nil }
            ?? NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.declareTypes([.png, .tiff], owner: nil)
        if let png { pb.setData(png, forType: .png) }
        pb.setData(tiff, forType: .tiff)
        return true
    }

    static func saveClipboard() -> [[NSPasteboard.PasteboardType: Data]] {
        (NSPasteboard.general.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { t in item.data(forType: t).map { (t, $0) } })
        }
    }

    static func restoreClipboard(_ items: [[NSPasteboard.PasteboardType: Data]]) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(items.map { saved in
            let item = NSPasteboardItem()
            for (type, data) in saved { item.setData(data, forType: type) }
            return item
        })
    }

    static func add(_ url: URL) -> String {
        let n = next
        next += 1
        files[n] = url
        return "[Image #\(n)]"
    }

    /// Image numbers in the text, in order, each once.
    static func numbers(in text: String) -> [Int] {
        var seen = Set<Int>()
        return text.matches(of: token).compactMap { m in
            guard let n = Int(text[m.range].dropFirst(8).dropLast()), files[n] != nil, seen.insert(n).inserted else { return nil }
            return n
        }
    }

    static func expand(_ text: String) -> String {
        text.replacing(token) { m in
            let n = Int(text[m.range].dropFirst(8).dropLast()) ?? 0
            return files[n].map { $0.path.contains(" ") ? "'\($0.path)'" : $0.path } ?? String(text[m.range])
        }
    }

    /// Image files copied in Finder, or image data (a screenshot, "Copy Image" in a browser) saved as PNG.
    static func read(_ pb: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true,
                                                            .urlReadingContentsConformToTypes: [UTType.image.identifier]]
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: options) as? [URL], !urls.isEmpty { return urls }
        guard pb.string(forType: .string) == nil else { return [] }   // text with a picture attached: paste the text
        var png = pb.data(forType: .png)
        if png == nil, let image = NSImage(pasteboard: pb), let tiff = image.tiffRepresentation {
            png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        }
        guard let png else { return [] }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let url = folder.appendingPathComponent("image-\(stamp).png")
        return (try? png.write(to: url)) != nil ? [url] : []
    }
}

/// A pasted image under the text: thumbnail, its number, and × to take it out of the prompt.
final class ComposerThumb: NSView {
    init(number: Int, url: URL, height: CGFloat, onRemove: @escaping () -> Void) {
        let image = NSImage(contentsOf: url)
        let ratio = image.map { $0.size.height > 0 ? $0.size.width / $0.size.height : 1 } ?? 1
        let width = min(max(height * ratio, height * 0.75), height * 2.2)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: height))
        widthAnchor.constraint(equalToConstant: width).isActive = true
        heightAnchor.constraint(equalToConstant: height).isActive = true
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.cgColor
        toolTip = "[Image #\(number)]\n\(url.path)"

        let view = NSImageView(frame: bounds)
        view.image = image
        view.imageScaling = .scaleProportionallyUpOrDown
        view.autoresizingMask = [.width, .height]
        addSubview(view)

        let label = NSTextField(labelWithString: " #\(number) ")
        label.font = .systemFont(ofSize: 9.5, weight: .bold)
        label.textColor = .white
        label.drawsBackground = true
        label.backgroundColor = NSColor.black.withAlphaComponent(0.55)
        label.sizeToFit()
        label.frame.origin = NSPoint(x: 3, y: 3)
        addSubview(label)

        // A dark disc with a white ×, visible on light and dark pictures alike.
        let remove = ActionButton(symbol: "xmark", action: onRemove)
        remove.symbolConfiguration = .init(pointSize: 9, weight: .bold)
        remove.frame = NSRect(x: width - 21, y: height - 21, width: 18, height: 18)
        remove.wantsLayer = true
        remove.layer?.cornerRadius = 9
        remove.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.65).cgColor
        remove.layer?.borderWidth = 1
        remove.layer?.borderColor = NSColor.white.withAlphaComponent(0.8).cgColor
        remove.toolTip = "Remove image #\(number)"
        addSubview(remove)
    }

    required init?(coder: NSCoder) { fatalError() }
}

final class ActionButton: NSButton {
    private let handler: () -> Void
    init(symbol: String, action: @escaping () -> Void) {
        handler = action
        super.init(frame: .zero)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Remove")
        contentTintColor = .white
        isBordered = false
        imagePosition = .imageOnly
        target = self
        self.action = #selector(run)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func run() { handler() }
}

extension Composer {
    func pasteImages(from pb: NSPasteboard) -> Bool {
        let urls = ComposerImages.read(pb)
        guard !urls.isEmpty else { return false }
        let tokens = urls.map(ComposerImages.add).joined(separator: " ")
        textView.insertText(tokens + " ", replacementRange: textView.selectedRange())
        return true
    }

    /// Thumbnails of the images still in the text; the text area makes room for them.
    func updateThumbnails() {
        let numbers = ComposerImages.numbers(in: textView.string)
        thumbs.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for n in numbers {
            guard let url = ComposerImages.files[n] else { continue }
            thumbs.addArrangedSubview(ComposerThumb(number: n, url: url, height: thumbHeight) { [weak self] in
                self?.removeImage(n)
            })
        }
        let show = !numbers.isEmpty
        guard show == thumbs.isHidden, let b = panel.contentView?.bounds else { return }
        thumbs.isHidden = !show
        let bottom = pad - 4 + (show ? thumbHeight + 8 : 0)
        scroll.frame = NSRect(x: pad, y: bottom, width: b.width - pad * 2, height: b.height - header - bottom)
    }

    private func removeImage(_ n: Int) {
        let text = textView.string as NSString
        let range = text.range(of: "[Image #\(n)] ")
        let found = range.location != NSNotFound ? range : text.range(of: "[Image #\(n)]")
        guard found.location != NSNotFound, textView.shouldChangeText(in: found, replacementString: "") else { return }
        textView.replaceCharacters(in: found, with: "")
        textView.didChangeText()
    }
}

/// The prompts of the Claude Code session running in an iTerm2 tab, oldest first, as its own ↑ shows them.
/// The tab's tty gives the claude process; `<config dir>/sessions/<pid>.json` gives its session id;
/// `<config dir>/history.jsonl` has the prompts, with pastes kept aside (inline or in paste-cache).
enum ClaudeHistory {
    /// ~/.claude and any ~/.claude-* (CLAUDE_CONFIG_DIR) that has a sessions folder.
    static var configDirs: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
        return names.filter { $0 == ".claude" || $0.hasPrefix(".claude-") }.map { home.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("sessions").path) }
    }

    static func prompts(tty: String) -> [String]? {
        guard let (dir, sessionId) = session(tty: tty) else { return nil }
        return prompts(in: dir, sessionId: sessionId)
    }

    /// The config dir and session id of the claude process on this tty.
    static func session(tty: String) -> (URL, String)? {
        let name = (tty as NSString).lastPathComponent
        guard !name.isEmpty else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-t", name, "-o", "pid=,command="]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        let pids = out.split(separator: "\n").compactMap { line -> String? in
            let f = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard f.count == 2, let cmd = f[1].split(separator: " ").first,
                  (cmd as Substring).split(separator: "/").last == "claude" else { return nil }
            return String(f[0])
        }
        let dirs = configDirs
        for pid in pids.reversed() {   // the newest claude on the tty
            for dir in dirs {
                let file = dir.appendingPathComponent("sessions/\(pid).json")
                if let data = try? Data(contentsOf: file),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let id = obj["sessionId"] as? String {
                    return (dir, id)
                }
            }
        }
        return nil
    }

    private struct Entry: Decodable {
        let display: String
        let sessionId: String?
        let pastedContents: [String: Paste]?
        struct Paste: Decodable { let id: Int?; let type: String?; let content: String?; let contentHash: String? }
    }

    private static let pasteRef = try! Regex(#"\[Pasted text #(\d+)[^\]]*\]"#)

    static func prompts(in dir: URL, sessionId: String) -> [String] {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("history.jsonl")),
              let text = String(data: data, encoding: .utf8) else { return [] }
        var result: [String] = []
        for line in text.split(separator: "\n") where line.contains(sessionId) {
            guard let e = try? JSONDecoder().decode(Entry.self, from: Data(line.utf8)), e.sessionId == sessionId else { continue }
            var prompt = e.display
            if let pastes = e.pastedContents, !pastes.isEmpty {
                prompt = prompt.replacing(pasteRef) { match in
                    let key = String(match.output[1].substring ?? "")
                    guard let paste = pastes[key] else { return String(match.output[0].substring ?? "") }
                    if let c = paste.content { return c }
                    if let h = paste.contentHash,
                       let c = try? String(contentsOf: dir.appendingPathComponent("paste-cache/\(h).txt"), encoding: .utf8) {
                        return c
                    }
                    return String(match.output[0].substring ?? "")
                }
            }
            if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || result.last == prompt { continue }
            result.append(prompt)
        }
        return result
    }
}
