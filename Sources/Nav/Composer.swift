import AppKit
import Carbon.HIToolbox
import UniformTypeIdentifiers

// Prompt composer: a floating input panel over the frontmost iTerm2 window that sends to the active
// session, with optional AI rewriting (DeepSeek / any OpenAI-compatible API) for Claude Code prompts.
// ↵ send · ⇧↵ newline · ⌘I enhance (composer.enhanceShortcut) · ⌥↵ enhance + send · ⌘↵ send without Enter
// ⌘V pastes images too: "[Image #n]" in the text, a thumbnail below it; sent to Claude Code as attachments.
// ⌘K with a selection: say how to change just that part, the AI rewrites it.
// ↑/↓ history (per tab) · ⌘W or × hides (so does ⌘⇧Space); esc does nothing here. Movable by its header and resizable; size and position are remembered across launches.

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

    static func systemPrompt(_ cfg: Config.ComposerConfig) -> String {
        if !cfg.systemPrompt.isEmpty { return cfg.systemPrompt }
        let lang = cfg.outputLanguage.isEmpty ? "English" : cfg.outputLanguage
        switch cfg.enhanceLevel {
        case "low": return lowPrompt(lang)
        case "verbose": return verbosePrompt(lang, focus: cfg.enhanceFocus)
        default: return mediumPrompt(lang, focus: cfg.enhanceFocus)
        }
    }

    static func temperature(_ cfg: Config.ComposerConfig) -> Double {
        switch cfg.enhanceLevel {
        case "low": 0.1
        case "verbose": 0.4
        default: 0.3
        }
    }

    /// Low: a copy edit. Same words, same length, same structure.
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

    /// Medium: a clear, well-structured prompt that says what the request says, and nothing more.
    private static func mediumPrompt(_ lang: String, focus: String) -> String {
        """
        You rewrite a developer's rough request into a clear prompt for Claude Code, \
        an autonomous AI coding agent working inside the developer's repository.

        Area of the request: \(focusName(focus)).

        Rules:
        - Preserve the original intent and every concrete detail exactly (file names, paths, commands, \
        error messages, code snippets, constraints, numbers).
        - Keep image placeholders such as [Image #1] exactly as written, next to the text that refers to them.
        - Do not invent requirements, technologies, files or scope that the request does not state or clearly imply.
        - Start with the goal in one sentence. Then, only if the request implies them, add the key points: \
        what to change, constraints, and how to tell it works.
        - Use the vocabulary of the area: \(focusTerms(focus)).
        - Short requests stay short (a few sentences). Longer ones get a goal line plus a few bullet points.
        - No preamble, no greetings, no explanations, no questions back. Do not wrap the whole output in code fences.
        - Write in \(lang).

        Output only the rewritten prompt.
        """
    }

    /// Verbose: an extended brief, with the checks an expert in the area would ask for.
    private static func verbosePrompt(_ lang: String, focus: String) -> String {
        """
        You turn a developer's rough request into a thorough, well-structured brief for Claude Code, \
        an autonomous AI coding agent working inside the developer's repository.

        Area of the request: \(focusName(focus)).

        Write these sections, as short Markdown headings, and leave out any that would be empty:
        ## Goal: what to achieve and why, in one or two sentences.
        ## Context: what the request says about the current state, the problem or the files involved.
        ## Requirements: concrete, numbered changes the agent must make.
        ## Constraints: what must not change, conventions to follow, things to avoid.
        ## Things to consider: \(focusChecklist(focus)) Keep only the points that matter for this request.
        ## Done when: verifiable acceptance criteria, and how to verify them (\(focusVerification(focus))).

        Rules:
        - Preserve the original intent and every concrete detail exactly (file names, paths, commands, \
        error messages, code snippets, constraints, numbers).
        - Keep image placeholders such as [Image #1] exactly as written, next to the text that refers to them.
        - Never state as fact anything the request does not say: no invented files, APIs, libraries or numbers. \
        Where something is unknown, tell the agent to find it in the codebase first (e.g. "find where X is handled").
        - "Things to consider" are points to check, not new features: do not widen the scope of the request.
        - Ask the agent to read the relevant code before changing it, and to match the existing patterns.
        - No preamble, no greetings, no closing remarks, no questions back. Do not wrap the whole output in code fences.
        - Write in \(lang).

        Output only the brief.
        """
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

    static func enhance(_ text: String, completion: @escaping (Result<String, Error>) -> Void) {
        let cfg = Config.current.composer
        complete(system: systemPrompt(cfg), user: text, temperature: temperature(cfg), completion: completion)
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
            try
                set pth to (variable named "session.path")
            on error
                set pth to ""
            end try
        end tell
    end tell
    return sid & (character id 31) & nm & (character id 31) & pn & (character id 31) & pth
    """

    /// Current session's id/name/profile/path. Runs on a private serial queue, calls back on main.
    static func currentSession(_ completion: @escaping (SessionInfo?) -> Void) {
        infoQueue.async {
            if infoScript == nil { infoScript = NSAppleScript(source: infoSource) }
            var err: NSDictionary?
            let out = infoScript?.executeAndReturnError(&err).stringValue
            var info: SessionInfo?
            if let parts = out?.components(separatedBy: "\u{1f}"), parts.count == 4, !parts[0].isEmpty {
                info = SessionInfo(id: parts[0], name: parts[1], profile: parts[2], path: parts[3])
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
    var onEditSelection: (() -> Void)?
    var onPasteImages: ((NSPasteboard) -> Bool)?   // true = the pasteboard held images and they were inserted

    override func paste(_ sender: Any?) {
        if onPasteImages?(.general) == true { return }
        super.paste(sender)
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if Composer.enhanceShortcut.matches(event) { onEnhance?(false); return }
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
    let spinner = NSProgressIndicator()
    let closeButton = NSButton()
    /// ⌘K: a field over the text that says how to change the selection.
    let editBar = NSVisualEffectView()
    let editField = NSTextField()
    var editRange: NSRange?
    var dragging = false
    let thumbs = NSStackView()
    let thumbHeight: CGFloat = 52
    /// How much the AI rewrites, and what the request is about; saved to the config.
    static let levels = [("low", "Low", "Grammar and spelling only"),
                         ("medium", "Med", "A clear prompt, nothing added"),
                         ("verbose", "Verbose", "An extended brief: requirements, things to consider, done when")]
    static let focuses = [("backend", "Backend", "Server, APIs, data"),
                          ("ui", "UI", "Screens, components, interaction"),
                          ("combined", "Both", "Backend and UI together")]
    let levelControl = NSSegmentedControl(labels: Composer.levels.map(\.1), trackingMode: .selectOne, target: nil, action: nil)
    let focusControl = NSSegmentedControl(labels: Composer.focuses.map(\.1), trackingMode: .selectOne, target: nil, action: nil)
    /// Per-tab state, keyed by iTerm2 session id.
    struct TabState { var text = ""; var history: [String] = []; var historyIndex = 0; var draft = "" }
    var tabs: [String: TabState] = [:]
    var session: ITerm.SessionInfo?
    var state = TabState()          // live state of the current tab
    var followTimer: Timer?
    var sessionTimer: Timer?
    var enhancing = false
    let target = NSTextField(labelWithString: "")

    static var enhanceShortcut: Shortcut {
        Shortcut(Config.current.composer.enhanceShortcut) ?? Shortcut(keyCode: kVK_ANSI_I, modifiers: .command)
    }
    static var defaultHint: String { "↵ send   ⇧↵ newline   \(enhanceShortcut.label) enhance   ⌥↵ enhance+send   ⌘K edit selection   ⌘Z undo   ⌘W close" }
    let pad: CGFloat = 14
    let header: CGFloat = 30
    let defaults = UserDefaults.standard

    // Persisted geometry: size + offset of panel's bottom-center from iTerm window's bottom-center.
    var savedSize: NSSize {
        get {
            let w = defaults.double(forKey: "composer.panelW"), h = defaults.double(forKey: "composer.panelH")
            return w > 0 && h > 0 ? NSSize(width: w, height: h) : NSSize(width: 680, height: 150)
        }
        set { defaults.set(newValue.width, forKey: "composer.panelW"); defaults.set(newValue.height, forKey: "composer.panelH") }
    }
    var savedOffset: NSPoint {
        get { defaults.object(forKey: "composer.panelDY") == nil ? NSPoint(x: 0, y: 28)
              : NSPoint(x: defaults.double(forKey: "composer.panelDX"), y: defaults.double(forKey: "composer.panelDY")) }
        set { defaults.set(newValue.x, forKey: "composer.panelDX"); defaults.set(newValue.y, forKey: "composer.panelDY") }
    }

    override init() {
        panel = ComposerPanel(contentRect: NSRect(origin: .zero, size: NSSize(width: 680, height: 150)),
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
        panel.minSize = NSSize(width: 360, height: 90)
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
        title.frame.origin = NSPoint(x: pad, y: b.height - header + 8)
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
        enhanceButton.frame.origin = NSPoint(x: title.frame.maxX + 8, y: b.height - header + 5)
        enhanceButton.autoresizingMask = [.minYMargin]
        fx.addSubview(enhanceButton)

        var x = enhanceButton.frame.maxX + 8
        for (control, options, action) in [(levelControl, Composer.levels, #selector(levelChanged)),
                                           (focusControl, Composer.focuses, #selector(focusChanged))] {
            control.controlSize = .mini
            control.font = .systemFont(ofSize: 10, weight: .medium)
            for (i, option) in options.enumerated() { control.setToolTip(option.2, forSegment: i) }
            control.target = self
            control.action = action
            control.refusesFirstResponder = true   // keep typing in the text
            control.sizeToFit()
            control.frame.origin = NSPoint(x: x, y: b.height - header + 6)
            control.autoresizingMask = [.minYMargin]
            fx.addSubview(control)
            x = control.frame.maxX + 6
        }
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
        closeButton.frame = NSRect(x: b.width - pad - 16, y: b.height - header + 7, width: 16, height: 16)
        closeButton.autoresizingMask = [.minXMargin, .minYMargin]
        fx.addSubview(closeButton)

        spinner.frame = NSRect(x: b.width - pad - 40, y: b.height - header + 7, width: 16, height: 16)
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
        textView.onEditSelection = { [weak self] in self?.toggleEditBar() }
        textView.onPasteImages = { [weak self] pb in self?.pasteImages(from: pb) ?? false }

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
        levelControl.selectedSegment = Composer.levels.firstIndex { $0.0 == cfg.enhanceLevel } ?? 1
        focusControl.selectedSegment = Composer.focuses.firstIndex { $0.0 == cfg.enhanceFocus } ?? 2
        focusControl.isEnabled = cfg.enhanceLevel != "low"   // grammar fixes don't depend on the area
    }

    @objc private func levelChanged() {
        var config = Config.current
        config.composer.enhanceLevel = Composer.levels[max(levelControl.selectedSegment, 0)].0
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
            guard let info, info != self.session else { return }
            self.switchTo(info)
        }
    }

    /// Swap per-tab draft/history when the active iTerm2 session changes; refresh font + target label.
    private func switchTo(_ info: ITerm.SessionInfo) {
        let old = session
        if let old, old.id != info.id {
            state.text = textView.string
            tabs[old.id] = state
            state = tabs[info.id] ?? TabState()
            setText(state.text)
            textView.undoManager?.removeAllActions()
        } else if old == nil {
            state = tabs[info.id] ?? state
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
        let y = b.height - header + 8
        target.sizeToFit()
        let x0 = focusControl.frame.maxX + 10
        let right = b.width - pad - 46
        let avail = right - x0
        let tw = min(target.frame.width, max(avail * 0.55, 80))
        target.frame = NSRect(x: x0, y: y, width: tw, height: 14)
        let hx = x0 + tw + 12
        hint.frame = NSRect(x: hx, y: y, width: max(right - hx, 0), height: 14)
        hint.isHidden = hint.frame.width < 60
    }

    /// Match iTerm2's font, size, and cell spacing.
    func applyTermFont(_ tf: ITerm.TermFont?) {
        let font = tf?.font ?? NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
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
        dismissQuietly()
        ITerm.app?.activate()
    }

    /// Hide without re-activating iTerm2 (used when the user switches to another app).
    func dismissQuietly() {
        followTimer?.invalidate(); followTimer = nil
        sessionTimer?.invalidate(); sessionTimer = nil
        panel.orderOut(nil)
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
    func windowWillMove(_ notification: Notification) { dragging = true }

    func windowDidEndLiveResize(_ notification: Notification) { saveGeometry() }

    /// Size and position relative to the iTerm2 window, kept in Nav's defaults across launches.
    private func saveGeometry() {
        let f = panel.frame
        savedSize = f.size
        if let win = ITerm.frontWindowFrame() {
            savedOffset = NSPoint(x: f.midX - win.midX, y: f.minY - win.minY)
        }
    }

    func textDidChange(_ notification: Notification) {
        placeholder.isHidden = !textView.string.isEmpty
        updateThumbnails()
        textView.scrollRangeToVisible(textView.selectedRange())
    }

    private func submit(newline: Bool) {
        guard !enhancing else { return }
        let text = textView.string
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
        state.draft = ""
        setText("")
    }

    @objc private func closeClicked() { hide() }

    @objc private func enhanceClicked() { enhance(thenSend: false) }

    private func enhance(thenSend: Bool) {
        let text = textView.string
        guard !enhancing, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        enhancing = true
        enhanceButton.isEnabled = false
        textView.isEditable = false
        spinner.startAnimation(nil)
        hint.stringValue = "enhancing with AI…"
        let origin = session?.id
        Enhancer.enhance(text) { [weak self] result in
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
                self.replaceUndoably(with: out)
                self.hint.stringValue = Self.defaultHint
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
        guard !state.history.isEmpty else { return }
        if state.historyIndex == state.history.count { state.draft = textView.string }
        let next = max(0, min(state.history.count, state.historyIndex + delta))
        guard next != state.historyIndex else { return }
        state.historyIndex = next
        setText(next == state.history.count ? state.draft : state.history[next])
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
            if app?.bundleIdentifier != iTermBundleID, app?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                self.dismissQuietly()
            }
        }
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
