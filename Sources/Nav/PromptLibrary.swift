import AppKit
import SwiftUI

/// A prompt written before: in Claude Code (any account's history.jsonl) or sent from the composer.
/// The same text written again is one item, dated by its last use.
struct PromptItem: Identifiable {
    let id: Int
    let text: String
    let date: Date
    /// The folder Claude Code ran in, or the app / tab it was sent to from the composer.
    let place: String
    /// nil: sent from the composer.
    let account: ClaudeAccount?
    let uses: Int
    /// Lowercased, without diacritics: what the search looks in.
    let haystack: String

    var placeName: String {
        let name = (place as NSString).lastPathComponent
        return name.isEmpty ? place : name
    }
}

/// Reads every account's Claude Code history and the composer's own log; each file is read again only when it changed.
enum PromptStore {
    /// What the composer sends, one JSON line each: {"text", "ts", "place"}.
    static let sentFile: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Nav", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("prompts.jsonl")
    }()

    private struct Raw { let text: String; let date: Date; let place: String; let account: ClaudeAccount? }
    private static var cache: [URL: (stamp: String, items: [Raw])] = [:]
    private static let lock = NSLock()

    static func record(_ text: String, place: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let obj: [String: Any] = ["text": text, "ts": Date().timeIntervalSince1970 * 1000, "place": place]
        guard var line = try? JSONSerialization.data(withJSONObject: obj) else { return }
        line.append(0x0A)
        DispatchQueue.global(qos: .utility).async {
            lock.lock(); defer { lock.unlock() }
            if let h = try? FileHandle(forWritingTo: sentFile) {
                h.seekToEndOfFile(); h.write(line); try? h.close()
            } else {
                try? line.write(to: sentFile)
            }
        }
    }

    /// Newest first, one per text.
    static func load() -> [PromptItem] {
        var raws: [Raw] = []
        for account in ClaudeAccount.all {
            raws += read(account.dir.appendingPathComponent("history.jsonl")) { parseClaude($0, dir: account.dir, account: account) }
        }
        raws += read(sentFile, parseSent)
        raws.sort { $0.date > $1.date }
        var seen: [String: Int] = [:]
        var out: [(Raw, Int)] = []
        for r in raws {
            let key = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let i = seen[key] { out[i].1 += 1; continue }
            seen[key] = out.count
            out.append((r, 1))
        }
        return out.enumerated().map { i, e in
            PromptItem(id: i, text: e.0.text, date: e.0.date, place: e.0.place, account: e.0.account, uses: e.1,
                       haystack: fold(e.0.text + "\n" + e.0.place))
        }
    }

    static func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }

    private static func read(_ url: URL, _ parse: (Substring) -> Raw?) -> [Raw] {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return [] }
        let stamp = "\((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)-\(attrs[.size] ?? 0)"
        lock.lock()
        if let c = cache[url], c.stamp == stamp { lock.unlock(); return c.items }
        lock.unlock()
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { return [] }
        let items = text.split(separator: "\n").compactMap(parse)
        lock.lock(); cache[url] = (stamp, items); lock.unlock()
        return items
    }

    private struct ClaudeEntry: Decodable {
        let display: String
        let timestamp: Double?
        let project: String?
        let pastedContents: [String: Paste]?
        struct Paste: Decodable { let content: String?; let contentHash: String? }
    }

    private static let pasteRef = try! Regex(#"\[Pasted text #(\d+)[^\]]*\]"#)

    private static func parseClaude(_ line: Substring, dir: URL, account: ClaudeAccount) -> Raw? {
        guard let e = try? JSONDecoder().decode(ClaudeEntry.self, from: Data(line.utf8)) else { return nil }
        var text = e.display
        // Slash commands and one-word answers ("y", "/clear") aren't prompts worth finding again.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 2, !(trimmed.hasPrefix("/") && !trimmed.contains(" ")) else { return nil }
        if let pastes = e.pastedContents, !pastes.isEmpty {
            text = text.replacing(pasteRef) { match in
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
        return Raw(text: text, date: Date(timeIntervalSince1970: (e.timestamp ?? 0) / 1000),
                   place: e.project ?? "", account: account)
    }

    private struct SentEntry: Decodable { let text: String; let ts: Double; let place: String? }

    private static func parseSent(_ line: Substring) -> Raw? {
        guard let e = try? JSONDecoder().decode(SentEntry.self, from: Data(line.utf8)) else { return nil }
        return Raw(text: e.text, date: Date(timeIntervalSince1970: e.ts / 1000), place: e.place ?? "", account: nil)
    }
}

final class PromptLibraryState: ObservableObject {
    static let periods = [(1, "Today"), (7, "7 days"), (30, "30 days"), (0, "All")]
    static let limit = 400

    @Published var all: [PromptItem] = [] { didSet { update() } }
    @Published var query = "" { didSet { update() } }
    @Published var period = 0 { didSet { update() } }
    /// nil: everything; "" the composer; else an account folder.
    @Published var source: String? { didSet { update() } }
    @Published private(set) var items: [PromptItem] = []
    @Published private(set) var total = 0
    @Published var selected: Int?
    @Published var scrollTarget: Int?
    @Published var loaded = false
    @Published var message: String?
    var accounts: [ClaudeAccount] = []
    var onUse: (PromptItem) -> Void = { _ in }

    var terms: [String] { PromptStore.fold(query).split(whereSeparator: \.isWhitespace).map(String.init) }
    var current: PromptItem? { items.first { $0.id == selected } ?? items.first }
    var sources: [(String?, String, Color)] {
        [(nil, "All", Palette.text)] + accounts.map { ($0.folder, $0.label, $0.color) } + [("", "Nav", Color(rgb: 0x0F8A5F))]
    }

    private func update() {
        let terms = self.terms
        let since = period == 0 ? Date.distantPast : Date().addingTimeInterval(-Double(period) * 86400)
        let matched = all.filter { p in
            p.date >= since
                && (source == nil || (source == "" ? p.account == nil : p.account?.folder == source))
                && terms.allSatisfy { p.haystack.contains($0) }
        }
        total = matched.count
        items = Array(matched.prefix(Self.limit))
        if !items.contains(where: { $0.id == selected }) { selected = items.first?.id }
    }

    func move(_ delta: Int) {
        guard !items.isEmpty else { return }
        let i = items.firstIndex { $0.id == selected } ?? 0
        let next = max(0, min(items.count - 1, i + delta))
        selected = items[next].id
        scrollTarget = items[next].id
    }

    func cycleSource() {
        let all = sources.map(\.0)
        let i = all.firstIndex { $0 == source } ?? 0
        source = all[(i + 1) % all.count]
    }

    func flash(_ text: String) {
        message = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            if self?.message == text { self?.message = nil }
        }
    }
}

/// The composer's prompt library: every prompt written before, searched by keywords, newest first,
/// with the selected one in full beside the list.
struct PromptLibraryView: View {
    @ObservedObject var state: PromptLibraryState
    private let listWidth: CGFloat = 380
    private let padding: CGFloat = 22

    var body: some View {
        VStack(spacing: 0) {
            header
            filters
            if !state.loaded {
                loadingBox.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if state.items.isEmpty {
                Text(state.query.isEmpty ? "No prompts here yet" : "Nothing matches “\(state.query)”")
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(alignment: .top, spacing: 16) {
                    list
                    if let p = state.current { preview(p) }
                }
                .padding(.horizontal, padding)
                .padding(.bottom, 14)
            }
            footer
        }
        .foregroundStyle(Palette.text)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(LinearGradient(colors: [Palette.backgroundTop, Palette.backgroundBottom], startPoint: .top, endPoint: .bottom))
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Palette.chipBorder))
        .environment(\.colorScheme, .light)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("✦ Prompts").font(.system(size: 15, weight: .semibold))
            if state.loaded {
                Text(state.total == state.all.count ? "\(state.total)" : "\(state.total) of \(state.all.count)")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Palette.secondary)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(Capsule().fill(Palette.pill))
            }
            Spacer(minLength: 12)
            search
        }
        .padding(.horizontal, padding)
        .frame(height: 44, alignment: .bottom)
        .padding(.bottom, 8)
    }

    private var search: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 12))
            Text(state.query.isEmpty ? "Type keywords to search" : state.query)
                .font(.system(size: 13))
                .foregroundStyle(state.query.isEmpty ? Palette.tertiary : Palette.text)
                .lineLimit(1)
            if !state.query.isEmpty {
                Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(Palette.tertiary)
                    .onTapGesture { state.query = "" }
            }
        }
        .foregroundStyle(Palette.secondary)
        .padding(.horizontal, 10)
        .frame(width: 320, height: 28, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.white.opacity(0.9)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(state.query.isEmpty ? Palette.chipBorder : Color.accentColor.opacity(0.6)))
    }

    private var filters: some View {
        HStack(spacing: 4) {
            ForEach(Array(PromptLibraryState.periods.enumerated()), id: \.offset) { i, p in
                chip(p.1, key: "⌘\(i + 1)", on: state.period == p.0, color: Palette.text) { state.period = p.0 }
            }
            Rectangle().fill(Palette.chipBorder).frame(width: 1, height: 16).padding(.horizontal, 8)
            ForEach(Array(state.sources.enumerated()), id: \.offset) { _, s in
                chip(s.1, key: nil, on: state.source == s.0, color: s.2) { state.source = s.0 }
            }
            Text("⇥").font(.system(size: 11)).foregroundStyle(Palette.tertiary).padding(.leading, 4)
            Spacer(minLength: 8)
            Label("Newest first", systemImage: "arrow.down")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Palette.tertiary)
        }
        .padding(.horizontal, padding)
        .padding(.bottom, 12)
    }

    private func chip(_ label: String, key: String?, on: Bool, color: Color, _ action: @escaping () -> Void) -> some View {
        HStack(spacing: 5) {
            Text(label).font(.system(size: 12, weight: .semibold))
            if let key { Text(key).font(.system(size: 10.5, weight: .medium)).opacity(0.6) }
        }
        .foregroundStyle(on ? .white : color)
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(Capsule().fill(on ? color.opacity(0.85) : (color == Palette.text ? Palette.pill : color.opacity(0.1))))
        .contentShape(Capsule())
        .onTapGesture(perform: action)
    }

    private var loadingBox: some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.regular)
            Text("Reading your prompts…").font(.system(size: 13, weight: .medium))
            Text("Claude Code history of every account, and what the composer sent")
                .font(.system(size: 11.5)).foregroundStyle(Palette.tertiary)
        }
        .foregroundStyle(Palette.secondary)
        .padding(.horizontal, 34)
        .padding(.vertical, 24)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white.opacity(0.75)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.chipBorder))
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(state.items) { p in row(p).id(p.id) }
                    if state.total > state.items.count {
                        Text("\(state.total - state.items.count) older ones — add a keyword to narrow it down")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Palette.tertiary)
                            .frame(width: listWidth - 12, height: 34)
                    }
                }
                .padding(.trailing, 10)
            }
            .onChange(of: state.scrollTarget) { _, id in
                if let id { withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(id) } }
            }
            .onChange(of: state.query) { _, _ in if let id = state.items.first?.id { proxy.scrollTo(id, anchor: .top) } }
        }
        .frame(width: listWidth)
    }

    private func row(_ p: PromptItem) -> some View {
        let on = state.current?.id == p.id
        return VStack(alignment: .leading, spacing: 5) {
            Text(highlighted(snippet(p.text), size: 12.5))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                badge(p)
                if !p.place.isEmpty {
                    Label(p.placeName, systemImage: p.account == nil ? "app" : "folder")
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if p.uses > 1 {
                    Text("×\(p.uses)").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Palette.tertiary)
                }
                Text(ClaudeBoardView.ago(p.date)).font(.system(size: 11)).foregroundStyle(Palette.tertiary).fixedSize()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(width: listWidth - 12, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(on ? Palette.selected : Palette.list))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { state.onUse(p) }
        .onTapGesture { state.selected = p.id }
        .help(p.place)
    }

    private func badge(_ p: PromptItem) -> some View {
        let label = p.account?.label ?? "Nav"
        let color = p.account?.color ?? Color(rgb: 0x0F8A5F)
        return Text(label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .frame(height: 16)
            .background(Capsule().fill(color.opacity(0.12)))
    }

    private func preview(_ p: PromptItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                badge(p)
                Text(p.place.isEmpty ? "—" : abbreviate(p.place))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Palette.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text(meta(p)).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(Palette.tertiary).fixedSize()
            }
            .padding(.horizontal, 16)
            .frame(height: 38)
            Rectangle().fill(Palette.chipBorder.opacity(0.6)).frame(height: 1)
            ScrollView(.vertical) {
                Text(highlighted(String(p.text.prefix(30_000)), size: 13.5))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .id(p.id)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.chipBorder))
    }

    private var footer: some View {
        HStack(spacing: 16) {
            if let m = state.message {
                Text(m).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Color.accentColor)
            }
            Spacer()
            ForEach([("↑↓", "move"), ("↵", "put in the composer"), ("⌘C", "copy"), ("⇥", "source"), ("esc", "clear / close")], id: \.0) { k, v in
                HStack(spacing: 4) {
                    Text(k).font(.system(size: 11, weight: .semibold))
                    Text(v).font(.system(size: 11))
                }
                .foregroundStyle(Palette.tertiary)
            }
        }
        .padding(.horizontal, padding)
        .frame(height: 32)
        .background(Palette.footer)
    }

    private func meta(_ p: PromptItem) -> String {
        let f = DateFormatter()
        f.dateFormat = "d MMM yyyy, HH:mm"
        let words = p.text.split(whereSeparator: \.isWhitespace).count
        return [f.string(from: p.date), "\(words) words", p.uses > 1 ? "used \(p.uses)×" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    private func abbreviate(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    /// One line of text: around the first keyword when searching, else the start.
    private func snippet(_ text: String) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let first = state.terms.first,
              let r = flat.range(of: first, options: [.caseInsensitive, .diacriticInsensitive]) else { return flat }
        let start = flat.index(r.lowerBound, offsetBy: -50, limitedBy: flat.startIndex) ?? flat.startIndex
        guard start > flat.startIndex else { return flat }
        let from = flat[start...].firstIndex(of: " ").map { flat.index(after: $0) } ?? start
        return "…" + flat[from...]
    }

    private func highlighted(_ text: String, size: CGFloat) -> AttributedString {
        var a = AttributedString(text)
        a.font = .system(size: size)
        for term in state.terms {
            var from = text.startIndex
            while let r = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: from..<text.endIndex) {
                if let lo = AttributedString.Index(r.lowerBound, within: a), let hi = AttributedString.Index(r.upperBound, within: a) {
                    a[lo..<hi].backgroundColor = Color(rgb: 0xFFE58A)
                    a[lo..<hi].font = .system(size: size, weight: .semibold)
                }
                from = r.upperBound
            }
        }
        return a
    }
}

/// ⌘P in the composer.
final class PromptLibraryController {
    private let panel = DockPanel()
    private let state = PromptLibraryState()
    var onUse: (String) -> Void = { _ in }
    var onClose: () -> Void = {}

    var isVisible: Bool { panel.isVisible }

    init() {
        panel.contentView = NSHostingView(rootView: Presented(panel.presence) { PromptLibraryView(state: state) })
        panel.onKey = { [weak self] event in self?.handleKey(event) ?? false }
        state.onUse = { [weak self] p in self?.use(p) }
        Task.detached(priority: .background) { _ = PromptStore.load() }    // warm the cache
    }

    func toggle(over anchor: NSRect?) { isVisible ? hide() : show(over: anchor) }

    func hide() {
        panel.dismiss()
        onClose()
    }

    func show(over anchor: NSRect?) {
        state.accounts = ClaudeAccount.all
        state.query = ""
        state.message = nil
        if state.all.isEmpty { state.loaded = false }
        let screen = anchor.flatMap { a in NSScreen.screens.first { $0.frame.intersects(a) } } ?? NSScreen.main!
        let vf = screen.visibleFrame
        let size = NSSize(width: min(1180, vf.width * 0.9), height: min(760, vf.height * 0.85))
        panel.present(size: size, anchorY: size.height / 2)
        panel.setFrame(NSRect(x: vf.midX - size.width / 2, y: vf.midY - size.height / 2, width: size.width, height: size.height), display: true)
        Task { @MainActor in
            let items = await Task.detached { PromptStore.load() }.value
            state.all = items
            state.loaded = true
        }
    }

    private func use(_ p: PromptItem) {
        panel.dismiss()
        onUse(p.text)
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control])
        if mods == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c":
                guard let p = state.current else { return true }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(p.text, forType: .string)
                state.flash("Copied")
            case "v":
                if let s = NSPasteboard.general.string(forType: .string) {
                    state.query += s.split(whereSeparator: \.isNewline).joined(separator: " ")
                }
            case "w", "p": hide()
            case "1", "2", "3", "4":
                state.period = PromptLibraryState.periods[Int(event.charactersIgnoringModifiers!)! - 1].0
            default: return false
            }
            return true
        }
        if mods == .option, Int(event.keyCode) == 51 {          // ⌥⌫: the last word
            var q = state.query
            while q.last == " " { q.removeLast() }
            while let c = q.last, c != " " { q.removeLast() }
            state.query = q
            return true
        }
        guard mods.isEmpty else { return false }
        switch Int(event.keyCode) {
        case 53: if state.query.isEmpty { hide() } else { state.query = "" }    // Esc
        case 48: state.cycleSource()                                             // Tab
        case 51: if !state.query.isEmpty { state.query.removeLast() }            // Delete
        case 126: state.move(-1)                                                 // ↑
        case 125: state.move(1)                                                  // ↓
        case 116: state.move(-8)                                                 // Page Up
        case 121: state.move(8)                                                  // Page Down
        case 36, 76: if let p = state.current { use(p) }                        // Return
        default:
            guard let c = event.characters, c.count == 1, let u = c.unicodeScalars.first,
                  !CharacterSet.controlCharacters.contains(u), u.value < 0xF700 else { return false }
            if c == " " && (state.query.isEmpty || state.query.hasSuffix(" ")) { return true }
            state.query += c
        }
        return true
    }
}
