import SwiftUI

private typealias Search = ConversationContentSearch

/// Only UI choices survive a jump. The result set and captured message store
/// belong to the presented sheet, never to a long-lived drawer or AppModel.
private struct SearchChoices: Identifiable {
    let id = UUID()
    var text = ""
    var kind: Search.Kind
    var filters: [Search.Kind: Search.Filter] = [:]
    var expanded: [UUID: Int] = [:]
    var landing: UUID?
    var filter: Search.Filter {
        get { filters[kind] ?? Search.Filter() }
        set { filters[kind] = newValue }
    }
    var request: Search.Request {
        Search.Request(query: text.trimmingCharacters(in: .whitespacesAndNewlines), kind: kind, filter: filter)
    }
}

struct ChatSearchLauncher: View {
    @Environment(AppModel.self) private var model
    let nativeSidebar: Bool
    let groupMode: Bool
    let canOpen: () -> Bool
    let onSelected: () -> Void
    // Pass the initial scope as the sheet's item so a first presentation
    // cannot capture an earlier default from a separate Boolean binding.
    @State private var opening: SearchChoices?
    @State private var resume: SearchChoices?

    var body: some View {
        let title = L10n.lookup(groupMode ? "搜索群聊" : "搜索聊天")
        Button {
            guard canOpen() else { return }
            model.performListItemHaptic()
            opening = resume ?? SearchChoices(kind: groupMode ? .group : .all)
            resume = nil
        } label: {
            if nativeSidebar {
                HStack(spacing: 9) {
                    Image(systemName: "magnifyingglass")
                    Text(title)
                        .lineLimit(1)
                    Spacer()
                }
                .font(.system(size: 16))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14).frame(height: 46)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 17))
                .contentShape(Rectangle())
            } else {
                Image(systemName: "magnifyingglass").font(.system(size: 20))
                    .frame(width: 44, height: 44)
                    .moccaInteractiveGlass(in: Circle(), backgroundOpacity: 0.08)
                    .frame(width: 50, height: 50).contentShape(Circle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("drawer.chatSearch")
        .accessibilityLabel(title)
        .onChange(of: groupMode) { _, _ in resume = nil }
        .sheet(item: $opening) { initial in
            ChatSearchSheet(choices: initial) { state in
                resume = state
                opening = nil
                onSelected()
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
    }
}

private struct ChatSearchSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var choices: SearchChoices
    let selected: (SearchChoices) -> Void
    @State private var showingFilters = false
    @State private var completed: Search.Request?
    @State private var matches = Search.Results()
    @FocusState private var focused: Bool

    var body: some View {
        let request = choices.request
        VStack(spacing: 0) {
            toolbar
            Picker(L10n.lookup("聊天类型"), selection: $choices.kind) {
                Text(L10n.lookup("全部")).tag(Search.Kind.all)
                Text(L10n.lookup("单聊")).tag(Search.Kind.single)
                Text(L10n.lookup("群聊")).tag(Search.Kind.group)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 18)
            filterBar
            if showingFilters {
                ChatSearchFilters(kind: choices.kind, filter: $choices.filter)
                    .padding(.horizontal, 18).padding(.bottom, 6)
            }
            if request != completed {
                Spacer()
                ProgressView().accessibilityLabel(L10n.lookup("正在搜索…"))
                Spacer()
            } else if matches.count == 0 {
                ContentUnavailableView {
                    Label(L10n.lookup("没有匹配的聊天"), systemImage: "magnifyingglass")
                } actions: {
                    if request.filter != Search.Filter() || request.kind != .all {
                        Button(L10n.lookup("在全部聊天中搜索")) {
                            choices.kind = .all
                            choices.filter = .init()
                            showingFilters = false
                        }
                    }
                }
            } else {
                resultList(request)
            }
        }
        .background(Color(uiColor: .systemBackground))
        .task {
            guard choices.landing == nil else { return }
            await Task.yield()
            if !Task.isCancelled { focused = true }
        }
        .onChange(of: request) { previous, current in
            choices.expanded.removeAll()
            choices.landing = nil
            if previous.kind != current.kind { showingFilters = false }
        }
        .task(id: request) {
            if completed == request { return }
            matches = .init()
            completed = nil
            if request.needsMessages {
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            let snapshot = ConversationContentSearchSnapshot(
                conversations: model.conversations,
                messagesByConversation: request.needsMessages ? model.conversationMessageStore.snapshot : [:]
            )
            guard let result = try? await Search.search(snapshot, request: request,
                assistantIDs: Set(model.assistants.map { $0.id.uuidString }),
                defaultTitle: L10n.lookup(Conversation.defaultTitle)),
                !Task.isCancelled, request == choices.request else { return }
            matches = result
            completed = request
        }
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(L10n.lookup("搜索聊天标题和正文"), text: $choices.text)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focused).submitLabel(.search)
                    .onSubmit { focused = false }
                    .accessibilityIdentifier("chatSearch.field")
                if !choices.text.isEmpty {
                    Button {
                        choices.text = ""
                        focused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            .frame(width: 32, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(L10n.lookup("清空关键词"))
                    .accessibilityIdentifier("chatSearch.clear")
                }
            }
            .padding(.leading, 14).padding(.trailing, 6).frame(minHeight: 46)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary).frame(width: 44, height: 44)
                    .moccaInteractiveGlass(in: Circle(), backgroundOpacity: 0.08)
            }
            .accessibilityLabel(L10n.lookup("关闭搜索"))
            .accessibilityIdentifier("chatSearch.close")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 18).padding(.top, 24).padding(.bottom, 12)
    }

    private var summary: String {
        if choices.request.query.isEmpty { return L10n.lookup("最近聊天") }
        if matches.messages == 0 { return L10n.format("%@ 个聊天", [String(matches.count)]) }
        return L10n.format("%@ 个聊天 · %@ 条消息", [String(matches.count), String(matches.messages)])
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            if completed == choices.request {
                Text(summary)
                    .font(.footnote).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            }
            Spacer(minLength: 0)
            if choices.filter != .init() {
                Button(L10n.lookup("清除筛选")) { choices.filter = .init() }
                    .font(.footnote)
            }
            Button {
                focused = false
                withAnimation(.easeInOut(duration: 0.18)) { showingFilters.toggle() }
            } label: {
                Label(L10n.lookup(showingFilters ? "收起筛选" : "筛选"), systemImage: "slider.horizontal.3")
                    .font(.subheadline).fixedSize().frame(minHeight: 44)
            }
            .accessibilityIdentifier("chatSearch.filters")
        }
        .padding(.horizontal, 18)
    }

    private func resultList(_ request: Search.Request) -> some View {
        ScrollViewReader { proxy in
            List {
                section(matches.singles, group: false, request: request)
                section(matches.groups, group: true, request: request)
            }
            .listStyle(.plain)
            .scrollDismissesKeyboard(.interactively)
            .accessibilityIdentifier("chatSearch.results")
            .onAppear {
                if let id = choices.landing { proxy.scrollTo(id, anchor: .top) }
            }
        }
    }

    @ViewBuilder
    private func section(_ rows: [Search.Row], group: Bool, request: Search.Request) -> some View {
        if !rows.isEmpty {
            Section {
                ForEach(rows) { row in
                    ChatSearchRow(row: row, group: group,
                                  visibleCount: choices.expanded[row.id] ?? 1,
                                  expand: { choices.expanded[row.id] = $0 > 1 ? $0 : nil },
                                  open: { choose(row, hit: $0) })
                        .listRowInsets(EdgeInsets(top: 12, leading: 18, bottom: 12, trailing: 18))
                }
            } header: {
                if request.kind == .all {
                    Text(L10n.lookup(group ? "群聊" : "单聊")).font(.subheadline.weight(.semibold))
                }
            }
        }
    }

    private func choose(_ row: Search.Row, hit: Search.Hit?) {
        guard let current = model.conversation(for: row.id) else { return }
        if let hit {
            // A regenerated or deleted message must not switch history versions.
            guard model.isVisibleSearchTarget(hit.id, in: current.id),
                  model.selectConversation(row.id, targeting: hit.id, usesCoveredViewportTransition: true, closeDrawer: false)
            else { return }
        } else if model.selectedConversationID != row.id {
            model.selectConversation(row.id, closeDrawer: false)
        }
        focused = false
        model.performListItemHaptic()
        var saved = choices
        saved.landing = row.id
        selected(saved)
    }
}

private struct ChatSearchFilters: View {
    @Environment(AppModel.self) private var model
    let kind: Search.Kind
    @Binding var filter: Search.Filter

    private var members: [AssistantProfile] {
        guard let id = filter.groupID, let group = model.conversation(for: id) else { return model.assistants }
        return model.assistants.filter { group.groupAssistantIDs.contains($0.id.uuidString) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if kind == .single {
                LabeledContent(L10n.lookup("聊天助手")) {
                    Picker(L10n.lookup("聊天助手"), selection: $filter.assistantID) {
                        Text(L10n.lookup("全部助手")).tag(nil as String?)
                        ForEach(model.assistants) { a in Text(a.name).tag(Optional(a.id.uuidString)) }
                    }.labelsHidden()
                }.frame(minHeight: 42)
                Divider()
            } else if kind == .group {
                LabeledContent(L10n.lookup("群聊")) {
                    Picker(L10n.lookup("群聊"), selection: $filter.groupID) {
                        Text(L10n.lookup("全部群聊")).tag(nil as UUID?)
                        ForEach(model.conversations.filter { $0.groupAssistantIDs.count >= 2 }) { c in
                            Text(c.localizedDisplayTitle).tag(Optional(c.id))
                        }
                    }.labelsHidden()
                }.frame(minHeight: 42)
                Divider()
            }
            LabeledContent(L10n.lookup("谁发的")) {
                Picker(L10n.lookup("谁发的"), selection: Binding(get: { filter.author }, set: {
                    filter.author = $0
                    if $0 != .anyone { filter.field = .body }
                })) {
                    Text(L10n.lookup("所有人")).tag(Search.Author.anyone)
                    Text(L10n.lookup("我发的")).tag(Search.Author.me)
                    Text(L10n.lookup("助手发的")).tag(Search.Author.assistants)
                    if kind == .group {
                        ForEach(members) { a in Text(a.name).tag(Search.Author.member(a.id.uuidString)) }
                    }
                }.labelsHidden()
            }.frame(minHeight: 42)
            Divider()
            LabeledContent(L10n.lookup("搜索范围")) {
                Picker(L10n.lookup("搜索范围"), selection: Binding(get: { filter.field }, set: {
                    filter.field = $0
                    if $0 != .body { filter.author = .anyone }
                })) {
                    Text(L10n.lookup("标题和正文")).tag(Search.Field.both)
                    Text(L10n.lookup("仅正文")).tag(Search.Field.body)
                    Text(L10n.lookup("仅标题")).tag(Search.Field.title)
                }.labelsHidden()
            }.frame(minHeight: 42)
        }
        .pickerStyle(.menu).font(.subheadline)
        .onChange(of: filter.groupID) { _, _ in
            if case .member(let id) = filter.author, !members.contains(where: { $0.id.uuidString == id }) {
                filter.author = .anyone
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct ChatSearchRow: View {
    @Environment(AppModel.self) private var model
    let row: Search.Row
    let group: Bool
    let visibleCount: Int
    let expand: (Int) -> Void
    let open: (Search.Hit?) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if group {
                Image(systemName: "person.2.fill").font(.body).foregroundStyle(Color.accentColor)
                    .frame(width: 36, height: 36).background(Color.accentColor.opacity(0.11), in: Circle())
            } else if let owner = model.assistantProfile(id: row.owner) {
                SearchResultAvatar(descriptor: .assistant(name: owner.name, avatar: owner.avatar), size: 36)
            } else {
                Image(systemName: "bubble.left").frame(width: 36, height: 36)
            }
            VStack(alignment: .leading, spacing: 6) {
                Button { open(row.hits.first) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            title.font(.body.weight(.semibold)).lineLimit(1)
                            Spacer(minLength: 2)
                            Text((row.hits.first?.date ?? row.date).formatted(date: .numeric, time: .omitted))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if let hit = row.hits.first { snippet(hit) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading).contentShape(Rectangle())
                }
                .accessibilityIdentifier("chatSearch.row." + row.id.uuidString)
                if visibleCount > 1 {
                    ForEach(row.hits.prefix(visibleCount).dropFirst()) { hit in
                        Divider()
                        Button { open(hit) } label: {
                            snippet(hit).frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("chatSearch.hit." + hit.id.uuidString)
                    }
                }
                if row.hits.count > 1 {
                    let remaining = row.hits.count - visibleCount
                    Button {
                        expand(remaining > 0 ? min(row.hits.count, visibleCount + 12) : 1)
                    } label: {
                        HStack(spacing: 5) {
                            Text(remaining > 0 ? L10n.format("另有 %@ 条匹配消息", [String(remaining)]) : L10n.lookup("收起其他消息"))
                            Image(systemName: remaining > 0 ? "chevron.down" : "chevron.up")
                        }
                        .font(.footnote.weight(.medium)).foregroundStyle(Color.accentColor)
                        .frame(minHeight: 30)
                    }
                    .accessibilityIdentifier("chatSearch.expand." + row.id.uuidString)
                }
            }
        }
        .buttonStyle(.plain)
        .multilineTextAlignment(.leading)
    }

    @ViewBuilder
    private var title: some View {
        if let match = row.titleMatch {
            let original = Search.Excerpt(row.title, match: match, before: 40)
            if row.title[match.upperBound...].prefix(4).endIndex == row.title.endIndex {
                // A match near the end can use all available title space.
                highlighted(original).truncationMode(.head)
            } else {
                ViewThatFits(in: .horizontal) {
                    highlighted(original).fixedSize(horizontal: true, vertical: false)
                    highlighted(Search.Excerpt(row.title, match: match, before: 5))
                }
            }
        } else {
            Text(row.title)
        }
    }

    private func snippet(_ hit: Search.Hit) -> some View {
        let author = hit.isUser ? L10n.lookup("我") : (model.assistantProfile(id: hit.authorID)?.name ?? L10n.lookup("助手"))
        let prefix = author.prefix(8)
        let name = String(prefix.map { $0.isNewline ? " " : $0 }) + (prefix.endIndex == author.endIndex ? "" : "…")
        return (Text(name + " · ") + highlighted(hit.excerpt))
            .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
    }

    private func highlighted(_ excerpt: Search.Excerpt) -> Text {
        let query = excerpt.keyword
        guard !query.isEmpty else { return Text(excerpt.text) }
        var value = AttributedString(excerpt.text)
        var start = value.startIndex
        while start < value.endIndex, let range = value[start...].range(of: query, options: [.caseInsensitive, .diacriticInsensitive]),
              range.lowerBound != range.upperBound {
            value[range].foregroundColor = Color.primary
            value[range].backgroundColor = Color.yellow.opacity(0.34)
            start = range.upperBound
        }
        return Text(value)
    }
}
