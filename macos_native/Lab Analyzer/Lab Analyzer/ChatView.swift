//
//  ChatView.swift
//  Lab Analyzer
//
//  Streaming chat against the loaded model, with a history sidebar backed
//  by the ChatStore. RAG over indexed documents arrives once parsing /
//  indexing is built; the patient profile already folds into the prompt.
//

import SwiftUI

struct ChatView: View {
    @Environment(LlamaServer.self) private var server
    @Environment(ProfileStore.self) private var profileStore
    @Environment(SettingsStore.self) private var settings
    @Environment(ChatStore.self) private var chats
    @Environment(DocumentStore.self) private var documents
    @Environment(DocumentIndex.self) private var index
    @Environment(Embedder.self) private var embedder
    @Environment(LLMGate.self) private var gate

    @State private var input = ""
    @State private var streamTask: Task<Void, Never>?
    @State private var isStreaming = false
    @State private var useDocuments = true
    @State private var search = ""
    @State private var showSidebar = true
    @State private var hoveredChat: UUID?
    @State private var renamingChat: UUID?
    @State private var renameText = ""

    /// System-prompt block telling the model the user has no parsed documents, so it
    /// does not invent lab values. Wording ported verbatim from
    /// lab_analyzer/core/llm_engine.py:264-270.
    static func knowledgeBaseNote(useDocuments: Bool, noDocuments: Bool) -> String {
        guard useDocuments, noDocuments else { return "" }
        return "--- KNOWLEDGE BASE STATUS ---\n"
            + "The user has not uploaded any lab test documents yet. If their question "
            + "requires historical lab data, tell them to upload documents via the "
            + "Documents window in the app, then retry the question."
    }

    private var parsedDocuments: [(name: String, text: String)] {
        documents.files.compactMap { file in
            let url = AppPaths.parsedMarkdownURL(forDocument: file.name)
            guard let text = SecureFile.readString(url),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            return (file.name, text)
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            if showSidebar {
                historyList
                Divider()
            }
            conversation
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert("Rename chat", isPresented: Binding(
            get: { renamingChat != nil },
            set: { if !$0 { renamingChat = nil } }
        )) {
            TextField("Title", text: $renameText)
            Button("Rename") {
                if let id = renamingChat { chats.rename(id, to: renameText) }
                renamingChat = nil
            }
            Button("Cancel", role: .cancel) { renamingChat = nil }
        }
    }

    // MARK: History sidebar

    private var filteredSummaries: [ChatSummary] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return chats.summaries }
        return chats.summaries.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }

    private var historyList: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search", text: $search)
                    .textFieldStyle(.plain)
            }
            .padding(8)

            Divider()

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(filteredSummaries) { summary in
                        chatRow(summary)
                    }
                }
                .padding(8)
            }

            Divider()

            Button {
                if !isStreaming { chats.newChat() }
            } label: {
                Label("New Chat", systemImage: "square.and.pencil")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.borderless)
            .padding(10)
            .disabled(isStreaming)
        }
        .frame(width: 220)
        .background(.background)
    }

    private func chatRow(_ summary: ChatSummary) -> some View {
        let isCurrent = summary.id == chats.currentID
        return HStack(spacing: 6) {
            Text(summary.title.isEmpty ? "New Chat" : summary.title)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            Menu {
                Button("Rename") {
                    renameText = summary.title
                    renamingChat = summary.id
                }
                Button("Delete", role: .destructive) { chats.delete(summary.id) }
            } label: {
                Image(systemName: "ellipsis")
            }
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .fixedSize()
            .opacity(hoveredChat == summary.id ? 1 : 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(isCurrent ? Color.secondary.opacity(0.25) : .clear)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture { if !isStreaming { chats.select(summary.id) } }
        .onHover { hoveredChat = $0 ? summary.id : (hoveredChat == summary.id ? nil : hoveredChat) }
    }

    // MARK: Conversation pane

    private var conversation: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { showSidebar.toggle() }
                } label: {
                    Image(systemName: "sidebar.left").imageScale(.large)
                }
                .buttonStyle(.borderless)
                .help(showSidebar ? "Hide chat list" : "Show chat list")
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)

            transcript
            if server.baseURL == nil {
                noModelBanner
            }
            Divider()
            composer
        }
    }

    private var noModelBanner: some View {
        Text("No model loaded — open Models and Load one.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 6)
            .background(.thinMaterial)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if chats.messages.isEmpty {
                        Text("Ask a question about your lab results.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 60)
                    }
                    ForEach(chats.messages) { message in
                        MessageBubble(message: message).id(message.id)
                    }
                }
                .padding(20)
            }
            .onChange(of: chats.messages.last?.content) {
                if let last = chats.messages.last {
                    withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }

    private var composer: some View {
        VStack(spacing: 8) {
            HStack {
                Toggle("Use Documents", isOn: $useDocuments)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .disabled(parsedDocuments.isEmpty)
                    .help(parsedDocuments.isEmpty
                          ? "Parse documents to search them in chat"
                          : "Include relevant excerpts from your documents")
                Spacer()
            }

            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message", text: $input, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...6)
                    .onSubmit(send)
                    .disabled(!canType)

                if isStreaming {
                    Button(role: .destructive, action: stop) {
                        Image(systemName: "stop.circle.fill").font(.title2)
                    }
                    .buttonStyle(.plain)
                } else {
                    Button(action: send) {
                        Image(systemName: "arrow.up.circle.fill").font(.title2)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var canType: Bool { server.baseURL != nil }
    private var canSend: Bool {
        canType && !gate.isBusy
            && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: Actions

    private func send() {
        guard canSend, let base = server.baseURL else { return }
        // Atomically claim the single-slot model; if another section grabbed
        // it first, leave the input untouched and bail.
        guard gate.acquire("chat generation") else { return }
        let prompt = input.trimmingCharacters(in: .whitespacesAndNewlines)
        input = ""
        chats.messages.append(ChatMessage(role: .user, content: prompt))
        // Save the user turn + title right away, before the empty assistant
        // placeholder exists, so a quit mid-prefill can't restore an empty bubble.
        chats.persist()

        let assistant = ChatMessage(role: .assistant, content: "")
        chats.messages.append(assistant)
        let assistantID = assistant.id
        isStreaming = true

        streamTask = Task {
            defer {
                isStreaming = false
                gate.release()
                chats.persist()
            }
            do {
                let history = chats.messages.filter { $0.id != assistantID }
                // The n_ctx the running server actually launched with.
                let ctx = server.contextSize
                let chatID = chats.currentID
                var context = profileStore.profile.contextString
                let docs = parsedDocuments
                if useDocuments, !docs.isEmpty {
                    // Embed only what parse-time indexing has not covered yet
                    // (failed documents are skipped), then pull the most
                    // relevant excerpts for this query.
                    await index.sync(documents: docs, embedder: embedder)
                    try Task.checkCancellation()  // Stop while waiting on the index
                    let docContext = await index.context(
                        for: prompt, embedder: embedder, baseURL: base, contextSize: ctx)
                    if !docContext.isEmpty {
                        context += (context.isEmpty ? "" : "\n\n") + docContext
                    }
                }
                let note = Self.knowledgeBaseNote(useDocuments: useDocuments, noDocuments: docs.isEmpty)
                if !note.isEmpty { context += (context.isEmpty ? "" : "\n\n") + note }
                // Build messages, summarizing older turns if the chat is long.
                var apiMessages = await ChatService.prepareMessages(
                    history: history, profileContext: context,
                    answerDetail: settings.answerDetail,
                    contextSize: ctx, maxTokens: settings.maxTokens, baseURL: base,
                    chatID: chatID)
                var compressedRetry = false
                while true {
                    do {
                        try await LLMStream.stream(
                            messages: apiMessages, baseURL: base, maxTokens: settings.maxTokens
                        ) { delta in
                            if let idx = chats.messages.firstIndex(where: { $0.id == assistantID }) {
                                chats.messages[idx].content += delta
                            }
                        }
                        break
                    } catch {
                        // If the prompt overflowed the context and nothing was
                        // streamed yet, retry once with aggressive compression
                        // (keep only the current turn + a summary) — mirrors the
                        // Python auto-compression on context overflow.
                        let empty = chats.messages
                            .first(where: { $0.id == assistantID })?.content.isEmpty ?? true
                        if !compressedRetry, empty, ChatService.isContextOverflow(error) {
                            compressedRetry = true
                            apiMessages = await ChatService.prepareMessages(
                                history: history, profileContext: context,
                                answerDetail: settings.answerDetail,
                                contextSize: ctx, maxTokens: settings.maxTokens,
                                baseURL: base, chatID: chatID, aggressive: true)
                            continue
                        }
                        throw error
                    }
                }
                // Stream finished cleanly but the model produced nothing.
                if let idx = chats.messages.firstIndex(where: { $0.id == assistantID }),
                   chats.messages[idx].content.isEmpty {
                    chats.messages[idx].content = Messages.chatEmptyResponse
                }
            } catch is CancellationError {
                // Quit: leave a note (persisted) so it's visible after
                // reopening. User Stop: keep whatever streamed so far, and
                // drop the bubble if nothing did (stopped during prefill).
                if let idx = chats.messages.firstIndex(where: { $0.id == assistantID }),
                   chats.messages[idx].content.isEmpty {
                    if AppLifecycle.isTerminating {
                        chats.messages[idx].content = Messages.chatInterruptedOnClose
                    } else {
                        chats.messages.remove(at: idx)
                    }
                }
            } catch let error as FriendlyError {
                // Already a finished user-facing message (e.g. token-limit /
                // no-response) — show it verbatim, don't reclassify.
                if let idx = chats.messages.firstIndex(where: { $0.id == assistantID }),
                   chats.messages[idx].content.isEmpty {
                    chats.messages[idx].content = error.message
                }
            } catch {
                // Map the in-flight error to an actionable message (mirrors the
                // Python chat error classifier); fall back to the raw text.
                if let idx = chats.messages.firstIndex(where: { $0.id == assistantID }) {
                    let partial = chats.messages[idx].content
                    if partial.isEmpty {
                        chats.messages[idx].content =
                            Messages.classifyGenerationError(error.localizedDescription)
                            ?? "Error: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    private func stop() {
        streamTask?.cancel()
        streamTask = nil
        isStreaming = false
    }
}

private struct MessageBubble: View {
    let message: ChatMessage

    private var isUser: Bool { message.role == .user }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(isUser ? "You" : "Assistant")
                .font(.caption.weight(.semibold))
                .foregroundStyle(isUser ? Color.accentColor : .green)
            Text(message.content.isEmpty ? "…" : message.content)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#Preview {
    ChatView()
        .environment(LlamaServer())
        .environment(ProfileStore())
        .environment(SettingsStore())
        .environment(ChatStore())
        .environment(DocumentStore())
        .environment(DocumentIndex())
        .environment(Embedder())
        .environment(ModelStore())
        .environment(LLMGate())
}
