import SwiftUI

struct ContextCompressionSheet: View {
    let input: ContextCompressionInput
    let onDecision: (CompressionRetention?) -> Void
    private let lastManualCount: Int
    @State private var automatic: Bool
    @State private var countText: String
    @FocusState private var enteringCount: Bool

    init(input: ContextCompressionInput, retention: CompressionRetention,
         onDecision: @escaping (CompressionRetention?) -> Void) {
        self.input = input
        self.onDecision = onDecision
        self.lastManualCount = retention.manualCount
        _automatic = State(initialValue: retention.automatic)
        _countText = State(initialValue: String(retention.manualCount))
    }

    var body: some View {
        let retention = CompressionRetention(automatic: automatic, manualCount: Int(countText) ?? lastManualCount)
        let plan = input.plan(retention)
        let valid = automatic || Int(countText) != nil
        NavigationStack {
            Form {
                Section {
                    Picker(L10n.lookup("保留最近的消息"), selection: $automatic) {
                        Text(L10n.lookup("自动计算")).tag(true)
                        Text(L10n.lookup("手动指定")).tag(false)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: automatic) {
                        if Int(countText) == nil { countText = String(lastManualCount) }
                        enteringCount = false
                    }
                    if !automatic {
                        HStack(spacing: 10) {
                            Text(L10n.lookup("至少保留"))
                            Spacer()
                            TextField("0", text: $countText)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .monospacedDigit()
                                .focused($enteringCount)
                                .frame(minWidth: 42, maxWidth: 95)
                                .accessibilityLabel(L10n.lookup("保留条数"))
                                .onChange(of: countText) {
                                    let digits = countText.compactMap { c -> String? in
                                        guard let n = c.wholeNumberValue, (0...9).contains(n) else { return nil }
                                        return String(n)
                                    }.joined()
                                    if countText != digits { countText = digits }
                                }
                            Text(L10n.lookup("条")).foregroundStyle(.secondary)
                            Stepper(L10n.lookup("保留条数"), value: Binding(
                                get: { retention.manualCount },
                                set: { countText = String($0) }
                            ), in: 0...max(input.messages.count, retention.manualCount))
                            .labelsHidden()
                        }
                    }
                } header: {
                    Text(L10n.lookup("保留最近的消息"))
                } footer: {
                    Text(automatic
                         ? L10n.lookup("按对话长度保留最近几轮原文。只有你确认后才会压缩。")
                         : L10n.lookup("按完整对话保留，实际条数可能略多。填 0 可全部压缩。Mocca 会记住上次确认的选择。"))
                }
                Section {
                    LabeledContent(L10n.lookup("压缩模型"), value: input.modelName)
                    if valid, plan.hasText {
                        LabeledContent(L10n.lookup("本次总结"), value: L10n.format("%@ 条", [String(plan.covered)]))
                        LabeledContent(L10n.lookup("保留原文"), value: L10n.format("%@ 条", [String(plan.retained)]))
                        LabeledContent(L10n.lookup("预计输入"), value: "≈ \(plan.estimatedInput.formatted()) tokens")
                    } else {
                        Text(!valid ? L10n.lookup("请输入保留条数") :
                            L10n.lookup("没有可压缩的早期文字。可减少保留条数，或稍后再试。"))
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 5) {
                        if valid && plan.hasText {
                            if let limit = input.historyLimit, plan.retained >= limit {
                                Text(L10n.format("助手每次只发送最近 %@ 条（含新消息），部分保留原文可能不会发送。", [String(limit)]))
                                    .foregroundStyle(.orange)
                            }
                            if plan.hasAttachments {
                                Text(L10n.lookup("只总结消息文字，不读取图片或文件内容。"))
                            }
                            Text(L10n.lookup("调用一次模型，费用按服务商计。原聊天记录会保留。"))
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle(L10n.lookup("压缩上下文"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button(L10n.lookup("完成")) { enteringCount = false }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.lookup("取消")) { onDecision(nil) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.lookup("压缩")) { onDecision(retention) }
                        .disabled(!valid || !plan.hasText)
                }
            }
        }
        .presentationDetents([.height(555), .large])
        .presentationDragIndicator(.visible)
    }
}

struct CompressionSummaryItem: Identifiable {
    let id: UUID
    let text: String
}

struct ContextSummarySheet: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingRestore = false
    let item: CompressionSummaryItem

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(verbatim: item.text)
                        .font(.body)
                        .lineSpacing(5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                    Divider()
                    Button(L10n.lookup("恢复上下文")) { confirmingRestore = true }
                        .disabled(appModel.isCompressingContext || appModel.selectedConversationIsStreaming)
                }
                .padding(20)
            }
            .navigationTitle(L10n.lookup("压缩摘要"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.lookup("完成")) { dismiss() }
                }
            }
            .alert(L10n.lookup("恢复上下文"), isPresented: $confirmingRestore) {
                Button(L10n.lookup("取消"), role: .cancel) {}
                Button(L10n.lookup("恢复上下文")) {
                    appModel.restoreCompressedContext(conversationID: item.id, summary: item.text)
                    dismiss()
                }
            } message: {
                Text(L10n.lookup("停止使用这份摘要，按助手的上下文设置重新发送原文。"))
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
