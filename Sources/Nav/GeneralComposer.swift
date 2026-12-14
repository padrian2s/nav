import AppKit
import ApplicationServices

// The composer outside iTerm2: ⇧⌘Space in any app opens it next to the focused text field (with the
// selected text, if any, to rework). ↵ puts the text into that field, pasted, with no Return after it:
// nothing is sent. The kinds of text here are general: a prompt for an AI chat, a message, an email, any text.

/// The app and text field the composer writes into.
struct GeneralTarget {
    let app: NSRunningApplication
    /// Where to show the composer, in screen coordinates: the focused field, else the window, else nil.
    let anchor: NSRect?
    /// True when the anchor is the field itself (not just the window).
    let anchorIsField: Bool
    /// The text selected in the field when the composer opened; inserting replaces it.
    let selection: String

    var key: String { "app:" + (app.bundleIdentifier ?? "\(app.processIdentifier)") }
    var name: String { app.localizedName ?? "the app" }

    static func capture(_ app: NSRunningApplication) -> GeneralTarget {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        let focused = element(ax, kAXFocusedUIElementAttribute)
        let selection = focused.flatMap { value($0, kAXSelectedTextAttribute) as? String } ?? ""
        if let f = focused, let r = frame(f), r.width > 20, r.height > 8 {
            return GeneralTarget(app: app, anchor: r, anchorIsField: true, selection: selection)
        }
        let window = element(ax, kAXFocusedWindowAttribute)
        return GeneralTarget(app: app, anchor: window.flatMap(frame), anchorIsField: false, selection: selection)
    }

    private static func value(_ e: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, attribute as CFString, &v) == .success ? v : nil
    }

    private static func element(_ e: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let v = value(e, attribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    /// The element's frame, flipped from AX (top-left origin) to AppKit screen coordinates.
    private static func frame(_ e: AXUIElement) -> NSRect? {
        guard let p = value(e, kAXPositionAttribute), let s = value(e, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &origin)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return NSRect(x: origin.x, y: top - origin.y - size.height, width: size.width, height: size.height)
    }
}

/// Puts text (and images) into the frontmost app's focused field: each part through the clipboard and ⌘V,
/// then the clipboard as it was. No Return is pressed.
enum GeneralInsert {
    private static let queue = DispatchQueue(label: "nav.composer.general-insert")

    static func insert(_ parts: [ComposerImages.Part], into app: NSRunningApplication) {
        if !app.isActive { app.activate() }
        queue.async {
            Thread.sleep(forTimeInterval: 0.15)   // the panel is gone and the field has the keyboard again
            let saved = DispatchQueue.main.sync { ComposerImages.saveClipboard() }
            for part in parts {
                let ok: Bool = DispatchQueue.main.sync {
                    switch part {
                    case .text(let s):
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        return pb.setString(s, forType: .string)
                    case .image(let url):
                        return ComposerImages.copyToClipboard(url)
                    }
                }
                guard ok else { continue }
                pressCommandV()
                if case .image = part { Thread.sleep(forTimeInterval: 0.6) } else { Thread.sleep(forTimeInterval: 0.25) }
            }
            Thread.sleep(forTimeInterval: 0.3)    // let the app read the clipboard before it's put back
            DispatchQueue.main.sync { ComposerImages.restoreClipboard(saved) }
        }
    }

    private static func pressCommandV() {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: down)   // V
            e?.flags = .maskCommand
            e?.post(tap: .cghidEventTap)
        }
    }
}

extension Enhancer {
    /// The kinds of text the composer writes in other apps: id, label, what it's for.
    static let generalPresets = [("polish", "Polish", "Grammar and clarity: natural, precise wording; same meaning, same length"),
                                 ("prompt", "Prompt", "A prompt for an AI chat: ChatGPT, Claude, Gemini"),
                                 ("message", "Message", "A chat message: Slack, Teams, WhatsApp"),
                                 ("email", "Email", "An email: greeting, body, sign-off"),
                                 ("text", "Text", "Any text, clearer and better written, in the same form")]

    static func generalSystemPrompt(_ cfg: Config.ComposerConfig, inputWords: Int) -> String {
        let language = cfg.generalLanguage.trimmingCharacters(in: .whitespaces)
        let languageRule = language.isEmpty
            ? "Write in the same language as the draft; do not translate it."
            : "Write in \(language); if the draft is in another language, translate it faithfully."
        if cfg.generalPreset == "polish" { return polishPrompt(languageRule) }
        guard let budget = wordBudget(level: cfg.enhanceLevel, inputWords: inputWords) else {
            return """
            You are a copy editor. Fix only spelling, grammar, punctuation, capitalization and obvious typos.
            - Keep the wording, tone, structure, order and length. Do not rephrase sentences that are already correct.
            - Do not add, remove or reinterpret anything.
            - Leave names, numbers, links, code and image placeholders such as [Image #1] exactly as written.
            - \(languageRule)
            - No preamble, no comments, no quotes around the output.

            Output only the corrected text.
            """
        }
        let kind = cfg.generalPreset
        return """
        You rewrite a person's rough draft into \(generalKindName(kind)).

        LENGTH: at most \(budget) words (the draft has \(inputWords)). This is a hard limit, not a target: \
        a short draft gets a short result. No filler.

        FORMAT: \(generalFormat(level: cfg.enhanceLevel, kind: kind))

        Rules:
        - Keep the intent, the facts and every concrete detail exactly: names, numbers, dates, links, code.
        - Never invent facts, names, numbers, dates or promises the draft does not give.
        - Keep image placeholders such as [Image #1] exactly as written, where they are; add no placeholders \
        of your own (no [Name], [Date] or similar): leave out what the draft does not give.
        - Write as the person who wrote the draft, in their voice; keep how formal or casual it is unless the kind needs otherwise.
        - \(languageRule)
        - No preamble, no comments, no quotes or code fences around the output.

        Output only the rewritten text.
        """
    }

    /// Polish: what a careful editor (or a native speaker) would change, and nothing more.
    private static func polishPrompt(_ languageRule: String) -> String {
        """
        You are a professional editor. Polish the text so it reads as if a careful, fluent native speaker wrote it: \
        correct, clear, precise and natural.

        Go through it phrase by phrase:
        - Fix grammar, spelling, punctuation and capitalization.
        - Find the precise word for the context: a vague or too-weak verb (think, do, make, get), a noun that \
        overstates or misses (a word that is too dramatic or too casual for the situation), a wrong preposition.
        - Rewrite awkward, literal or unidiomatic phrasing into the natural expression; drop redundant words \
        (e.g. "discuss about the budget" → "discuss the budget"; "return back" → "return"; \
        "a very unique chance" → "a unique opportunity").
        Most drafts have several such spots: improve each one. Leave a sentence untouched only if no fluent editor \
        would change a word of it.

        Keep:
        - the meaning, the tone, how formal it is, the order, the paragraphs and line breaks;
        - about the same length: add nothing (no new ideas, facts, greetings, sign-offs, explanations) and remove \
        nothing that carries meaning;
        - names, numbers, dates, links, code and image placeholders such as [Image #1] exactly as written.
        - \(languageRule)

        Answer in exactly this form:
        <edits>
        one line per spot you change: "original phrase" → "better phrase" (why, in a few words)
        </edits>
        <polished>
        the whole polished text
        </polished>
        """
    }

    /// The text inside <polished>…</polished>; the whole answer if the model didn't use the tags.
    /// The "original → better (why)" lines of the last Polish, shown in the hint's tooltip.
    nonisolated(unsafe) static var lastEdits: [String] = []

    static func polishedText(_ answer: String) -> String {
        if let a = answer.range(of: "<edits>"), let b = answer.range(of: "</edits>"), a.upperBound <= b.lowerBound {
            lastEdits = answer[a.upperBound..<b.lowerBound].split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        } else {
            lastEdits = []
        }
        guard let start = answer.range(of: "<polished>") else { return answer }
        let rest = answer[start.upperBound...]
        let end = rest.range(of: "</polished>")?.lowerBound ?? rest.endIndex
        return rest[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func generalKindName(_ kind: String) -> String {
        switch kind {
        case "message": "a chat message (Slack, Teams, WhatsApp): natural, direct and friendly; it reads like a person, not a document"
        case "email": "an email: a greeting, a clear body, a sign-off; polite and to the point"
        case "text": "a clearer, better-written version of the same text, in the same form (a note, a paragraph, a post, a comment)"
        default: "a clear prompt for an AI assistant in a chat (ChatGPT, Claude, Gemini): what to do, the context it needs, and the answer wanted"
        }
    }

    private static func generalFormat(level: String, kind: String) -> String {
        switch (level, kind) {
        case ("s", _):
            return "the same form, clearer wording; about as long as the draft. No headings."
        case ("m", "prompt"):
            return "the task in one sentence, then the context and what the answer should look like, in a few short sentences or bullet points. No headings."
        case ("m", _):
            return "a few short sentences or paragraphs; bullet points only for real lists. No headings."
        case ("l", "prompt"):
            return "short Markdown sections: Task, Context, Output (format, length, tone), Constraints. Leave out any that would be empty."
        case ("l", "email"):
            return "a greeting, short paragraphs (the context, the ask, the next step), a sign-off. No subject line unless the draft has one."
        case ("l", _):
            return "short paragraphs, bullet points for lists, no headings unless the text is long enough to need them."
        case (_, "prompt"):
            return "Markdown sections: Role (who the assistant should act as, when it helps), Task, Context, Output (format, length, " +
                "tone), Constraints, Examples (only if the draft gives any). End by asking the assistant to ask if something essential is missing."
        case (_, "email"):
            return "a complete email: a greeting, the context, the details, the ask with a clear next step (and a deadline if the draft has one), " +
                "a sign-off. No subject line unless the draft has one."
        default:
            return "a complete, well-organized text with every point developed; short paragraphs, bullet points for lists, headings only where they help."
        }
    }
}
