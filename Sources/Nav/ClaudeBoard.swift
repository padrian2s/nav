import AppKit
import SwiftUI

/// A Claude Code session: running in an iTerm2 tab, or saved in one of the accounts' folders.
struct ClaudeSession: Identifiable {
    var tab: TabInfo?
    var screen = ""
    var tty = ""
    var live: LiveClaude?
    var saved: SavedSession?

    init(tab: TabInfo, screen: String, tty: String) {
        self.tab = tab
        self.screen = screen
        self.tty = tty
    }

    init(saved: SavedSession) { self.saved = saved }

    /// Two tabs can show one conversation (claude --continue), so open ones go by tab.
    var id: String { tab?.id ?? "s-" + (saved?.id ?? "") }
    var isOpen: Bool { tab != nil }
    var sessionId: String? { live?.sessionId ?? saved?.id }
    /// From the title's status sign; Claude Code versions without it: from the session file
    /// (busy / idle) and, while idle, agents still running at the bottom of the screen.
    var state: ClaudeState? {
        guard let tab else { return nil }
        if let s = tab.claude { return s }
        guard let live else { return .waiting }
        if !live.idle { return .working }
        return ClaudeState.backgroundWork(in: screen) != nil ? .background : .waiting
    }
    var account: ClaudeAccount? { live?.account ?? saved?.account }
    var cwd: String? { live?.cwd ?? saved?.cwd }

    var name: String {
        if let n = live?.name, !n.isEmpty { return n }
        if let s = saved { return s.title }
        guard let t = tab?.displayTitle else { return "" }
        return t.hasSuffix(" (claude)") ? String(t.dropLast(9)) : t
    }

    /// The conversation part of the screen: without Claude's input box and status
    /// lines at the bottom, and without blank lines. Saved sessions: their last messages.
    var preview: [String] {
        guard tab != nil else { return saved?.transcript ?? [] }
        var lines = screen.components(separatedBy: "\n").map { $0.replacingOccurrences(of: "\u{0}", with: "") }
        let separators = lines.indices.filter { lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("──") }
        if separators.count >= 2 { lines = Array(lines[..<separators[separators.count - 2]]) }
        return lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// Claude's input box holds nothing: what's between the last two "──" lines is a bare "❯".
    var inputIsEmpty: Bool {
        let lines = screen.components(separatedBy: "\n")
        let separators = lines.indices.filter { lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("──") }
        guard separators.count >= 2 else { return false }
        let box = lines[(separators[separators.count - 2] + 1)..<separators[separators.count - 1]]
            .map { $0.replacingOccurrences(of: "\u{0}", with: "").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return box == ["❯"] || box == [">"]
    }

    /// Claude's status line: "Mulling… (1m 38s · ↓ 6.3k tokens)" while working,
    /// "Crunched for 1m 42s · done 6:56 PM" once done.
    var activity: String? {
        guard let state else { return nil }
        if state == .background { return ClaudeState.backgroundWork(in: screen) }
        return preview.last { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return "✳✶✻✽✢·*".contains(t.first ?? " ") && (t.contains("…") || t.contains(" for "))
        }.map { String($0.trimmingCharacters(in: .whitespaces).dropFirst()).trimmingCharacters(in: .whitespaces) }
    }

    /// Last activity: when the conversation file last changed, or the claude process's own clock.
    var updated: Date? { [saved?.updated, live?.updated].compactMap { $0 }.max() }

    /// Every word in the name, folder, account or the conversation itself (the screen of an open one).
    func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let hay = [name, cwd ?? "", account?.label ?? "", saved?.haystack ?? "", screen]
            .joined(separator: "\n").lowercased()
        return query.lowercased().split(separator: " ").allSatisfy { hay.contains($0) }
    }
}

final class ClaudeBoardState: ObservableObject {
    @Published private(set) var sessions: [ClaudeSession] = []
    @Published var loaded = false
    @Published var selected: String?
    @Published var border = Config.BorderConfig()
    @Published var borderOpacity: Double = 0
    @Published var borderLive = false
    /// Account filter by config folder; nil = all.
    @Published var filter: String? { didSet { update() } }
    @Published var query = "" { didSet { update() } }
    /// Saved sessions of the last `period` days; 0 = all of them.
    @Published var period = 0 { didSet { update() } }
    /// "open", "saved" or "" for both.
    @Published var kind = "" { didSet { update() } }
    @Published var loadingSaved = false
    static let periods = [(1, "Today"), (7, "7 days"), (30, "30 days"), (0, "All")]
    static let kinds = [("", "All"), ("open", "Open"), ("saved", "Saved")]
    /// The name being typed, while renaming the selected session.
    @Published var renaming: String?
    @Published var message: String?
    var accounts: [ClaudeAccount] = []
    var onFocus: (ClaudeSession) -> Void = { _ in }

    private var open: [ClaudeSession] = []
    private var saved: [SavedSession] = []

    func setOpen(_ new: [ClaudeSession]) {
        open = new
        update()
    }

    func setSaved(_ new: [SavedSession]) {
        saved = new
        update()
    }

    /// Open ones first, then saved ones, each newest first. A saved conversation that is open
    /// in a tab shows only as that tab (with the saved file's time and text).
    private func update() {
        let byId = Dictionary(saved.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let openNow = open.map { s -> ClaudeSession in
            var s = s
            if let id = s.sessionId { s.saved = byId[id] }
            return s
        }
        let openIds = Set(openNow.compactMap(\.sessionId))
        let since = period > 0 ? Calendar.current.startOfDay(for: Date()).addingTimeInterval(-Double(period - 1) * 86400) : .distantPast
        let newest: (ClaudeSession, ClaudeSession) -> Bool = { ($0.updated ?? .distantPast) > ($1.updated ?? .distantPast) }
        let all = (kind == "saved" ? [] : openNow.sorted(by: newest))
            + (kind == "open" ? [] : saved.filter { !openIds.contains($0.id) && $0.updated >= since }
                .map(ClaudeSession.init(saved:)).sorted(by: newest))
        sessions = all.filter { s in
            (filter == nil || s.account?.folder == filter || (s.account == nil && s.isOpen)) && s.matches(query)
        }
        if !sessions.contains(where: { $0.id == selected }) { selected = sessions.first?.id }
    }

    func updateSaved(_ id: String, title: String) {
        if let i = saved.firstIndex(where: { $0.id == id }) { saved[i].title = title }
        update()
    }

    var current: ClaudeSession? { sessions.first { $0.id == selected } ?? sessions.first }
    var openCount: Int { sessions.filter(\.isOpen).count }

    func shortcut(for id: String) -> String? {
        guard let i = sessions.firstIndex(where: { $0.id == id }), i < 10 else { return nil }
        return WindowsState.shortcutKeys[i]
    }

    func move(_ delta: Int) {
        guard !sessions.isEmpty else { return }
        let i = sessions.firstIndex { $0.id == selected } ?? (delta > 0 ? -1 : sessions.count)
        selected = sessions[(i + delta + sessions.count) % sessions.count].id
        scrollTarget = selected
    }

    /// Set by the keyboard only: hovering a half-hidden row must not scroll the list under the mouse.
    @Published var scrollTarget: String?

    func cycleKind() {
        let i = Self.kinds.firstIndex { $0.0 == kind } ?? 0
        kind = Self.kinds[(i + 1) % Self.kinds.count].0
    }

    func cycleFilter(_ delta: Int) {
        let options: [String?] = [nil] + accounts.map(\.folder)
        let i = options.firstIndex { $0 == filter } ?? 0
        filter = options[(i + delta + options.count) % options.count]
    }

    func flash(_ text: String) {
        message = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            if self?.message == text { self?.message = nil }
        }
    }
}

extension ClaudeAccount {
    /// One color per account, by its place in the list.
    var color: Color {
        let all = ClaudeAccount.all.map(\.folder)
        let palette = [Color(rgb: 0x2F72E0), Color(rgb: 0xC2410C), Color(rgb: 0x7C3AED), Color(rgb: 0x0F8A5F)]
        return palette[(all.firstIndex(of: folder) ?? 0) % palette.count]
    }
}

struct ClaudeMetrics {
    let listWidth: CGFloat = 340
    let rowHeight: CGFloat = 58
    let rowSpacing: CGFloat = 6
    let previewWidth: CGFloat = 820
    let previewHeight: CGFloat = 560
    let spacing: CGFloat = 16
    let padding: CGFloat = 22
    let headerHeight: CGFloat = 70
    let footerHeight: CGFloat = 34

    func contentSize(_ count: Int) -> CGSize {
        let n = CGFloat(max(count, 1))
        let list = n * rowHeight + (n - 1) * rowSpacing + 40
        return CGSize(width: padding * 2 + listWidth + spacing + previewWidth,
                      height: headerHeight + max(list, previewHeight) + padding * 2 + footerHeight)
    }
}

/// ⌥⌘E: Claude Code sessions of every account: the ones open in iTerm2 and the recent saved
/// ones, in a list, and the selected one's screen (or last messages) in a big terminal next to it.
struct ClaudeBoardView: View {
    @ObservedObject var state: ClaudeBoardState
    private let m = ClaudeMetrics()

    var body: some View {
        VStack(spacing: 0) {
            header
            filters
            if state.sessions.isEmpty {
                if !state.loaded || state.loadingSaved {
                    loadingBox.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text(!state.query.isEmpty ? "Nothing matches “\(state.query)”" : "No Claude Code sessions here")
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                HStack(alignment: .top, spacing: m.spacing) {
                    ScrollViewReader { proxy in
                        ScrollView(.vertical, showsIndicators: false) {
                            LazyVStack(alignment: .leading, spacing: m.rowSpacing) {
                                ForEach(Array(state.sessions.enumerated()), id: \.element.id) { i, s in
                                    if i == 0 && s.isOpen { section("OPEN IN ITERM2") }
                                    if !s.isOpen && (i == 0 || state.sessions[i - 1].isOpen) { section("RECENT") }
                                    row(s).id(s.id)
                                }
                                if state.loadingSaved {
                                    HStack(spacing: 8) {
                                        ProgressView().controlSize(.small)
                                        Text("Loading saved sessions…").font(.system(size: 12))
                                            .foregroundStyle(Palette.secondary)
                                    }
                                    .frame(width: m.listWidth, height: 40)
                                }
                            }
                        }
                        .onChange(of: state.scrollTarget) { _, id in
                            if let id { withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(id) } }
                        }
                    }
                    .frame(width: m.listWidth)
                    if let session = state.current { preview(session) }
                }
                .padding(.horizontal, m.padding)
                .padding(.bottom, m.padding)
            }
            footer
        }
        .foregroundStyle(Palette.text)
        .background {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(LinearGradient(colors: [Palette.backgroundTop, Palette.backgroundBottom],
                                     startPoint: .top, endPoint: .bottom))
        }
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay {
            if state.border.enabled {
                PopupBorder(config: state.border, live: state.borderLive).opacity(state.borderOpacity).allowsHitTesting(false)
            }
        }
        .environment(\.colorScheme, .light)
        .padding(state.border.margin)
    }

    private var radius: CGFloat { CGFloat(state.border.cornerRadius) }

    private var header: some View {
        HStack(spacing: 10) {
            Text("Claude sessions")
                .font(.system(size: 15, weight: .semibold))
            ForEach([ClaudeState.waiting, .background, .working], id: \.self) { s in
                let n = state.sessions.filter { $0.state == s }.count
                if n > 0 { count(n, s) }
            }
            Spacer(minLength: 12)
            search
            if state.accounts.count > 1 {
                HStack(spacing: 4) {
                    filterChip(nil, "All")
                    ForEach(state.accounts, id: \.folder) { filterChip($0.folder, $0.label, $0.color) }
                }
            }
        }
        .padding(.horizontal, m.padding)
        .frame(height: 44, alignment: .bottom)
        .padding(.bottom, 8)
    }

    /// Shown while the sessions are read: iTerm2's tabs take ~0.5 s, saved conversations longer the first time.
    private var loadingBox: some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.regular)
            Text(state.loaded ? "Loading saved sessions…" : "Looking for Claude sessions…")
                .font(.system(size: 13, weight: .medium))
            Text("Open tabs in iTerm2 and saved conversations of every account")
                .font(.system(size: 11.5))
                .foregroundStyle(Palette.tertiary)
        }
        .foregroundStyle(Palette.secondary)
        .padding(.horizontal, 34)
        .padding(.vertical, 24)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white.opacity(0.75)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.chipBorder))
    }

    /// Period and open / saved, and the order (always newest first).
    private var filters: some View {
        HStack(spacing: 4) {
            ForEach(Array(ClaudeBoardState.periods.enumerated()), id: \.offset) { i, p in
                chip(p.1, key: "⌘\(i + 1)", on: state.period == p.0) { state.period = p.0 }
            }
            Rectangle().fill(Palette.chipBorder).frame(width: 1, height: 16).padding(.horizontal, 8)
            ForEach(ClaudeBoardState.kinds, id: \.0) { k in
                chip(k.1, key: nil, on: state.kind == k.0) { state.kind = k.0 }
            }
            Text("⇧⇥").font(.system(size: 11)).foregroundStyle(Palette.tertiary).padding(.leading, 4)
            Spacer(minLength: 8)
            if state.loadingSaved && !state.sessions.isEmpty {
                ProgressView().controlSize(.mini)
                Text("Loading…").font(.system(size: 11.5)).foregroundStyle(Palette.tertiary)
            }
            Label("Newest first", systemImage: "arrow.down")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Palette.tertiary)
                .padding(.leading, 6)
        }
        .padding(.horizontal, m.padding)
        .padding(.bottom, 12)
    }

    private func chip(_ label: String, key: String?, on: Bool, _ action: @escaping () -> Void) -> some View {
        HStack(spacing: 5) {
            Text(label).font(.system(size: 12, weight: .semibold))
            if let key {
                Text(key).font(.system(size: 10.5, weight: .medium)).opacity(0.6)
            }
        }
        .foregroundStyle(on ? .white : Palette.text)
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(Capsule().fill(on ? Palette.text.opacity(0.85) : Palette.pill))
        .contentShape(Capsule())
        .onTapGesture(perform: action)
    }

    private var search: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").font(.system(size: 11))
            Text(state.query.isEmpty ? "Type to search" : state.query)
                .font(.system(size: 12.5))
                .foregroundStyle(state.query.isEmpty ? Palette.tertiary : Palette.text)
                .lineLimit(1)
        }
        .foregroundStyle(Palette.secondary)
        .padding(.horizontal, 9)
        .frame(minWidth: 150, alignment: .leading)
        .frame(height: 24)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.white.opacity(0.8)))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Palette.chipBorder))
    }

    private func filterChip(_ folder: String?, _ label: String, _ color: Color = Palette.text) -> some View {
        let on = state.filter == folder
        return Text(label)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(on ? .white : color)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(Capsule().fill(on ? color : color.opacity(0.1)))
            .contentShape(Capsule())
            .onTapGesture { state.filter = folder }
            .help("⇥ switches the account")
    }

    private func count(_ n: Int, _ s: ClaudeState) -> some View {
        HStack(spacing: 5) {
            ClaudeStatusIcon(state: s, size: 11)
            Text("\(n) \(s.label)")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(s.color)
        }
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(Capsule().fill(s.color.opacity(0.14)))
    }

    private func section(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10.5, weight: .bold))
            .foregroundStyle(Palette.tertiary)
            .padding(.leading, 4)
            .padding(.top, 4)
    }

    private func accountBadge(_ account: ClaudeAccount?) -> some View {
        Group {
            if let account, state.accounts.count > 1 {
                Text(account.label)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(account.color)
                    .padding(.horizontal, 6)
                    .frame(height: 17)
                    .background(Capsule().fill(account.color.opacity(0.12)))
            }
        }
    }

    /// Hovering a row shows its screen in the big preview; it stays there when the mouse leaves.
    private func row(_ session: ClaudeSession) -> some View {
        let on = state.selected == session.id
        let key = state.shortcut(for: session.id)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if let key {
                    Text(key)
                        .font(.system(size: 12, weight: .bold))
                        .frame(minWidth: 22, minHeight: 22)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.white))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.chipBorder))
                }
                Text(session.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                accountBadge(session.account)
                if let s = session.state { ClaudeStatusIcon(state: s, size: 11) }
            }
            HStack(spacing: 6) {
                Text(statusLine(session))
                    .font(.system(size: 11.5))
                    .foregroundStyle(session.state?.color ?? Palette.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if let d = session.updated {
                    Text(Self.ago(d)).font(.system(size: 11)).foregroundStyle(Palette.tertiary).lineLimit(1).fixedSize()
                }
            }
            .padding(.leading, key == nil ? 0 : 30)
        }
        .padding(.horizontal, 10)
        .frame(width: m.listWidth, height: m.rowHeight, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(on ? Palette.selected : Palette.list))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder((session.state?.color ?? .clear).opacity(session.state == .waiting ? 0.7 : 0), lineWidth: 1.5)
        )
        .contentShape(Rectangle())
        .onHover { inside in if inside && state.renaming == nil { state.selected = session.id } }
        .onTapGesture { state.onFocus(session) }
        .help(session.cwd ?? session.name)
    }

    private func statusLine(_ session: ClaudeSession) -> String {
        switch session.state {
        case .working: return session.activity ?? "Working…"
        case .background: return session.activity ?? "Agents running"
        case .waiting: return ["Waiting for you", session.activity].compactMap { $0 }.joined(separator: " · ")
        case nil:
            return session.saved?.project ?? ""
        }
    }

    static func ago(_ date: Date) -> String {
        let s = -date.timeIntervalSinceNow
        if s < 60 { return "just now" }
        if s < 3600 { return "\(Int(s / 60)) min ago" }
        if s < 86400 { return "\(Int(s / 3600)) h ago" }
        let d = Int(s / 86400)
        return d == 1 ? "yesterday" : "\(d) days ago"
    }

    /// The session's screen as a big terminal, newest lines at the bottom. Click opens the tab.
    private func preview(_ session: ClaudeSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let text = state.renaming {
                    HStack(spacing: 0) {
                        Text(text).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                        Rectangle().fill(Palette.activeDot).frame(width: 2, height: 17)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.white))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Palette.activeDot, lineWidth: 1.5))
                    Text("↵ save · esc cancel").font(.system(size: 12)).foregroundStyle(Palette.tertiary)
                } else {
                    Text(session.name)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "pencil")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                        .onTapGesture { state.renaming = session.name }
                        .help("Rename (⌘R)")
                    accountBadge(session.account)
                    if let s = session.state { ClaudeStatusPill(state: s) }
                    Spacer(minLength: 8)
                    Text(statusLine(session))
                        .font(.system(size: 12))
                        .foregroundStyle(session.state?.color ?? Palette.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(height: 26)
            HStack(spacing: 6) {
                if let cwd = session.cwd {
                    Text(cwd.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        .lineLimit(1).truncationMode(.middle)
                }
                if let message = state.message {
                    Spacer(minLength: 8)
                    Text(message).foregroundStyle(Palette.activeDot).lineLimit(1)
                } else {
                    Spacer(minLength: 8)
                    Text(session.isOpen ? "↵ open the tab" : "↵ resume in a new iTerm2 tab")
                        .foregroundStyle(Palette.tertiary)
                }
            }
            .font(.system(size: 11.5))
            .foregroundStyle(Palette.secondary)
            // An overlay doesn't size its parent: lines that don't fit are cut off at the top.
            Color(rgb: 0x1C1F24)
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(session.preview.suffix(80).enumerated()), id: \.offset) { _, line in
                            Text(line.isEmpty ? " " : line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(line.hasPrefix("❯") ? Color(rgb: 0x9CC4FF) : Color(rgb: 0xD8DEE6))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .padding(12)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture { state.onFocus(session) }
        }
        .frame(maxWidth: .infinity, minHeight: m.previewHeight, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 4) {
            ClaudeLegend()
                .padding(.trailing, 14)
            Text(["⇥ account", "⇧⇥ open/saved", "⌘1–4 period", "↑↓ / 1–0", "↵ open", "⌘R rename",
                  "⌘C copy command", "esc close"].joined(separator: "  ·  "))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .font(.system(size: 12.5))
        .foregroundStyle(Palette.tertiary)
        .padding(.horizontal, m.padding)
        .frame(height: m.footerHeight)
        .background(Palette.footer)
    }
}

/// ⌥⌘E: the Claude sessions board. The open ones refresh while it's on screen so their status
/// stays live; saved ones are read once when it opens.
final class ClaudeBoardController {
    private let panel = DockPanel()
    private let state = ClaudeBoardState()
    private var refresh: Timer?
    private var borderGeneration = 0

    var isVisible: Bool { panel.isVisible }

    init() {
        panel.contentView = NSHostingView(rootView: Presented(panel.presence) { ClaudeBoardView(state: state) })
        panel.onKey = { [weak self] event in self?.handleKey(event) ?? false }
        state.onFocus = { [weak self] session in self?.open(session) }
        Task.detached(priority: .background) { _ = ClaudeStore.recent() }    // warm the cache
    }

    func toggle() { isVisible ? hide() : show() }

    func hide() {
        refresh?.invalidate()
        refresh = nil
        state.renaming = nil
        panel.dismiss()
    }

    func show() {
        state.border = Config.current.popupBorder
        state.accounts = ClaudeAccount.all
        state.selected = nil
        state.query = ""
        state.renaming = nil
        state.message = nil
        state.loaded = false
        state.loadingSaved = true
        // On screen at once, with a loading box: the last list of saved sessions if there is one,
        // then iTerm2's tabs (~0.5 s), then the saved ones again (only changed files are re-read).
        state.setOpen([])
        state.setSaved(ClaudeStore.last)
        let size = panelSize()
        panel.present(size: size, anchorY: size.height / 2)
        startBorder()
        Task { @MainActor in
            let saved = Task.detached { ClaudeStore.recent() }
            state.setOpen(await Self.fetchOpen())
            state.loaded = true
            guard panel.isVisible else { return }
            refresh?.invalidate()
            refresh = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                Task { @MainActor in await self?.reload() }
            }
            let fresh = await saved.value
            guard panel.isVisible else { return }
            state.setSaved(fresh)
            state.loadingSaved = false
        }
    }

    /// Claude in iTerm2 tabs, each with its account and session from the claude process on the tab's tty.
    private static func fetchOpen() async -> [ClaudeSession] {
        let byTTY = await Task.detached { ClaudeStore.liveByTTY() }.value
        var sessions = await Tabs.fetchClaudeSessions(claudeTTYs: Set(byTTY.keys))
        for i in sessions.indices { sessions[i].live = byTTY[sessions[i].tty] }
        return sessions
    }

    @MainActor private func reload() async {
        guard panel.isVisible else { return }
        let sessions = await Self.fetchOpen()
        guard panel.isVisible else { return }
        state.setOpen(sessions)
    }

    private func panelSize() -> NSSize {
        let screen = panel.isVisible ? panel.screen
            : NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
        let vf = (screen ?? NSScreen.main!).visibleFrame
        let content = ClaudeMetrics().contentSize(max(state.sessions.count, 12))
        let margin = state.border.margin * 2
        return NSSize(width: min(content.width, vf.width * 0.92) + margin,
                      height: min(content.height, vf.height * 0.85) + margin)
    }

    private func startBorder() {
        let cfg = state.border
        borderGeneration += 1
        let gen = borderGeneration
        state.borderOpacity = 0
        state.borderLive = cfg.enabled
        guard cfg.enabled else { return }
        withAnimation(.easeOut(duration: cfg.fadeIn)) { state.borderOpacity = cfg.opacity }
        guard cfg.fade else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + cfg.fadeIn + cfg.duration) { [weak self] in
            guard let self, gen == self.borderGeneration else { return }
            withAnimation(.easeInOut(duration: cfg.fadeOut)) { self.state.borderOpacity = 0 } completion: {
                if gen == self.borderGeneration { self.state.borderLive = false }
            }
        }
    }

    /// An open session: its tab. A saved one: its tab if it's open after all, else resumed in a new tab.
    private func open(_ session: ClaudeSession) {
        guard state.renaming == nil else { return }
        hide()
        if let tab = session.tab { Tabs.select(tab); return }
        guard let saved = session.saved else { return }
        Task {
            let open = await Self.fetchOpen().first { $0.sessionId == saved.id }
            if let tab = open?.tab { Tabs.select(tab); return }
            await Tabs.openITermTab(running: saved.account.resumeCommand(id: saved.id, cwd: saved.cwd))
        }
    }

    /// A saved session gets its name written into its file, as /rename does. An open one gets
    /// "/rename <name>" typed into its tab (a running claude rewrites the name after every turn),
    /// but only while it waits with an empty input box, so nothing of yours gets mixed in.
    private func commitRename() {
        guard let text = state.renaming?.trimmingCharacters(in: .whitespacesAndNewlines),
              let session = state.current else { state.renaming = nil; return }
        state.renaming = nil
        guard !text.isEmpty, text != session.name else { return }
        if let tab = session.tab {
            guard session.state == .waiting, session.live?.idle ?? true, session.inputIsEmpty else {
                state.flash("Rename it when Claude waits and its input box is empty")
                return
            }
            Task { @MainActor in
                await Tabs.writeText("/rename " + text.replacingOccurrences(of: "\n", with: " "), to: tab)
                state.flash("Renamed")
                try? await Task.sleep(for: .milliseconds(800))
                await reload()
            }
        } else if let saved = session.saved {
            if ClaudeStore.rename(saved, to: text) {
                state.updateSaved(saved.id, title: text)
                state.flash("Renamed")
            } else {
                state.flash("Couldn't save the name")
            }
        }
    }

    private func copyCommand() {
        guard let s = state.current else { return }
        let text: String
        if let saved = s.saved { text = saved.account.resumeCommand(id: saved.id, cwd: saved.cwd) }
        else if let id = s.sessionId { text = id }
        else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        state.flash(s.saved != nil ? "Resume command copied" : "Session id copied")
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control])
        if state.renaming != nil { return handleRenameKey(event, mods) }
        if mods == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "r": if let s = state.current { state.renaming = s.name }
            case "c": copyCommand()
            case "1", "2", "3", "4":
                state.period = ClaudeBoardState.periods[Int(event.charactersIgnoringModifiers!)! - 1].0
            default: return false
            }
            return true
        }
        guard mods.isEmpty else { return false }
        switch Int(event.keyCode) {
        case 53:                                               // Esc
            if state.query.isEmpty { hide() } else { state.query = "" }
        case 48:                                               // Tab: account, ⇧Tab: open / saved
            if event.modifierFlags.contains(.shift) { state.cycleKind() } else { state.cycleFilter(1) }
        case 51: if !state.query.isEmpty { state.query.removeLast() }            // Delete
        case 123, 126: state.move(-1)                          // ←, ↑
        case 124, 125: state.move(1)                           // →, ↓
        case 36, 76:                                           // Return, Enter
            if let s = state.current { open(s) }
        case let code where numberRowKeys[code] != nil && state.query.isEmpty:   // 1…9, 0
            let i = numberRowKeys[code]!
            if state.sessions.indices.contains(i) { open(state.sessions[i]) }
        default:
            guard let c = event.characters, c.count == 1, let u = c.unicodeScalars.first,
                  CharacterSet.alphanumerics.union(.punctuationCharacters).union(.whitespaces).contains(u) else { return false }
            if c == " " && state.query.isEmpty { return true }
            state.query += c
        }
        return true
    }

    private func handleRenameKey(_ event: NSEvent, _ mods: NSEvent.ModifierFlags) -> Bool {
        if mods == .command {
            if event.charactersIgnoringModifiers?.lowercased() == "v",
               let s = NSPasteboard.general.string(forType: .string) {
                state.renaming? += s.replacingOccurrences(of: "\n", with: " ")
            }
            return true
        }
        switch Int(event.keyCode) {
        case 53: state.renaming = nil                          // Esc
        case 36, 76: commitRename()                            // Return
        case 51: if state.renaming?.isEmpty == false { state.renaming?.removeLast() }
        default:
            guard mods.isEmpty || mods == .option, let c = event.characters, !c.isEmpty,
                  c.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && $0.value < 0xF700 }) else { return true }
            state.renaming? += c
        }
        return true
    }
}
