import Observation
import SwiftUI

/// One ID per displayed question or reply, even when the transcript splits a long reply into cells.
@MainActor @Observable
final class ChatMessageSelection: Identifiable {
    let id = UUID()
    let conversationID: UUID
    let eligible: Set<UUID>
    private(set) var selected: Set<UUID>

    init(conversationID: UUID, eligible: Set<UUID>, initial: UUID) {
        self.conversationID = conversationID
        self.eligible = eligible
        self.selected = [initial]
    }

    var allSelected: Bool { selected.count == eligible.count }

    func toggleAll() {
        selected = allSelected ? [] : eligible
    }

    func toggle(_ id: UUID) {
        guard eligible.contains(id), DrawerInlineActionTapGate.allowsAction else { return }
        if !selected.insert(id).inserted { selected.remove(id) }
    }
}

/// Capture exact IDs for the confirmation. A new version appearing while the sheet is
/// visible must never be included in the delete without a fresh confirmation.
struct MessageDeletionBatch: Identifiable, Equatable {
    let conversationID: UUID
    let selected: Set<UUID>
    let versions: Set<UUID>
    var id: UUID { conversationID }
    var additionalVersions: Int { versions.count - selected.count }
}

struct MessageSelectionRow: ViewModifier {
    let selection: ChatMessageSelection?
    let id: UUID
    let description: String

    init(selection: ChatMessageSelection?, message: ChatMessage) {
        self.selection = selection?.conversationID == message.conversationID ? selection : nil
        id = message.id
        if selection != nil {
            let role = message.role == .user ? L10n.lookup("用户消息") : L10n.lookup("助手消息")
            let excerpt = message.text.prefix(72)
            description = excerpt.isEmpty ? role : "\(role)，\(excerpt)"
        } else {
            description = ""
        }
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if let selection, selection.eligible.contains(id) {
            content
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .padding(.leading, 30)
                .overlay {
                    MessageSelectionTarget(selection: selection, id: id, label: description)
                }
        } else {
            content
        }
    }
}

private struct MessageSelectionTarget: View {
    let selection: ChatMessageSelection
    let id: UUID
    let label: String
    @Environment(\.markdownViewportSlice) private var slice

    var body: some View {
        let on = selection.selected.contains(id)
        Button {
            selection.toggle(id)
        } label: {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.accentColor.opacity(on ? 0.09 : 0))
                    .padding(.horizontal, -8)
                    .padding(.vertical, -3)
                if slice?.isFirst != false {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22, weight: .medium))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(on ? Color.accentColor : Color.secondary)
                        .frame(width: 23, height: 32)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier("messageSelection.row." + id.uuidString)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

private extension View {
    @ViewBuilder
    func selectionButtonGlass<S: Shape>(_ shape: S) -> some View {
        if #available(iOS 26.0, *) {
            self.foregroundStyle(.primary)
                .glassEffect(.regular.interactive(), in: shape)
        } else {
            self.foregroundStyle(.primary)
                .background(GlassSurface(shape: shape))
        }
    }
}

struct MessageSelectionBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let selection: ChatMessageSelection
    let finish: () -> Void
    @State private var confirmation: MessageDeletionBatch?
    @State private var selectionChanged = false

    @ViewBuilder
    private var actions: some View {
        let count = selection.selected.count
        HStack(spacing: 8) {
            Button {
                guard DrawerInlineActionTapGate.allowsAction else { return }
                selection.toggleAll()
            } label: {
                Text(L10n.lookup(selection.allSelected ? "取消全选" : "全选"))
                    .font(.body.weight(.medium))
                    .padding(.horizontal, 17)
                    .frame(minHeight: 46)
                    .selectionButtonGlass(Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("messageSelection.all")
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            // Equal-width side columns keep the bare count centered as the label changes.
            Text(L10n.format("已选 %@ 条", [String(count)]))
                .font(.body.weight(.semibold))
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(count)))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: count)
                .accessibilityIdentifier("messageSelection.count")

            Button {
                guard DrawerInlineActionTapGate.allowsAction else { return }
                confirmation = model.deletionBatch(in: selection.conversationID, selecting: selection.selected)
                if confirmation == nil { selectionChanged = true }
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 21, weight: .medium))
                    .frame(width: 46, height: 46)
                    .selectionButtonGlass(Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(selection.selected.isEmpty || model.selectedConversationIsStreaming || model.isCompressingContext)
            .accessibilityLabel(L10n.lookup("删除所选消息"))
            .accessibilityIdentifier("messageSelection.delete")
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .padding(.horizontal, 24)
        .padding(.bottom, 12)
    }

    var body: some View {
        Group {
            if #available(iOS 26.0, *) {
                GlassEffectContainer(spacing: 0) { actions }
            } else {
                actions
            }
        }
        // A scrolling row can pass directly under the count. Fade it out
        // against the chat theme without putting glass behind the number.
        .background {
            let surface = Color(uiColor: model.themeSurfaceUIColor)
            VStack(spacing: 0) {
                LinearGradient(colors: [surface.opacity(0), surface],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 36)
                surface
            }
            .padding(.top, -32)
            .ignoresSafeArea(edges: .bottom)
        }
        .sheet(item: $confirmation) { batch in
            BatchDeletionSheet(batch: batch) { includeVersions in
                guard selection.selected == batch.selected,
                      model.deleteMessages(batch, includingOtherVersions: includeVersions) else {
                    confirmation = nil
                    selectionChanged = true
                    return
                }
                confirmation = nil
                finish()
            }
        }
        .alert(L10n.lookup("无法删除所选消息"), isPresented: $selectionChanged) {
            Button(L10n.lookup("好")) { finish() }
        } message: {
            Text(L10n.lookup("请检查当前会话，重新选择后再试。"))
        }
    }
}

private struct BatchDeletionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let batch: MessageDeletionBatch
    let commit: (Bool) -> Void
    @State private var includeVersions = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if batch.additionalVersions > 0 {
                        Toggle(L10n.lookup("同时删除其他版本"), isOn: $includeVersions)
                            .accessibilityIdentifier("messageSelection.includeVersions")
                        Text(L10n.format(includeVersions
                            ? "还会删除这批消息的 %@ 个其他版本。"
                            : "只删除选中的当前版本，保留 %@ 个其他版本。",
                            [String(batch.additionalVersions)]))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Button(role: .destructive) {
                        commit(includeVersions)
                    } label: {
                        Text(L10n.format(
                            includeVersions ? "删除全部 %@ 个版本" : "删除选中的 %@ 条消息",
                            [String(includeVersions ? batch.versions.count : batch.selected.count)]
                        ))
                        .frame(maxWidth: .infinity)
                    }
                    .accessibilityIdentifier("messageSelection.confirm")
                } footer: {
                    Text(L10n.lookup("未选中的消息会保留。删除后无法撤销。"))
                }
            }
            .navigationTitle(L10n.lookup("删除所选消息"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.lookup("取消")) { dismiss() }
                        .accessibilityIdentifier("messageSelection.cancelDeletion")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
