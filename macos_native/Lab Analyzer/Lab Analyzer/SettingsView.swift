//
//  SettingsView.swift
//  Lab Analyzer
//
//  App settings — mirrors the Python Settings layout: per-setting blocks
//  (subheader + control + description) for Context Window, Default Model,
//  Answer Detail, plus Clear User Data. Same native grouped Form pattern
//  as the other sections.
//
//  Not yet ported (depend on subsystems still to be built): Reindex
//  (needs the document index) and password protection (needs the
//  encryption layer).
//

import SwiftUI

struct SettingsView: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(ModelStore.self) private var modelStore
    @Environment(ProfileStore.self) private var profileStore
    @Environment(DocumentStore.self) private var documentStore
    @Environment(DocumentIndex.self) private var index
    @Environment(SecurityStore.self) private var security
    @Environment(Embedder.self) private var embedder
    @Environment(BiomarkerStore.self) private var biomarkers
    @Environment(HealthReportStore.self) private var report
    @Environment(ChatStore.self) private var chats

    @State private var confirmClear = false
    @State private var clearedMessage = false
    @State private var reindexing = false

    // Password fields (kept local; never persisted).
    @State private var newPassword = ""
    @State private var confirmPassword = ""
    @State private var currentPassword = ""
    @State private var securityMessage = ""

    private var parsedDocuments: [(name: String, text: String)] {
        documentStore.files.compactMap { file in
            let url = AppPaths.parsedMarkdownURL(forDocument: file.name)
            guard let text = SecureFile.readString(url),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            return (file.name, text)
        }
    }

    private var defaultChoices: [ApprovedModel] {
        ModelCatalog.defaultChoiceIDs.compactMap { ModelCatalog.model(id: $0) }
    }

    var body: some View {
        @Bindable var settings = settings
        @Bindable var modelStore = modelStore
        Form {
            // ── Models ────────────────────────────────────────────────
            Section {
                Picker("Context Window", selection: $settings.contextSize) {
                    ForEach(SettingsStore.contextChoices, id: \.self) {
                        Text(SettingsStore.contextLabel($0)).tag($0)
                    }
                }
            } header: {
                Text("Models")
            } footer: {
                Text("Controls how much text the model can read at once. "
                     + "Higher values use more memory and apply after model reload.")
            }

            Section {
                Picker("Default Model", selection: $modelStore.defaultID) {
                    ForEach(defaultChoices) { Text($0.displayName).tag($0.id) }
                }
            } footer: {
                Text("Used for document parsing, health report, trends, and "
                     + "other system functionality.")
            }

            // ── Chat with Documents ───────────────────────────────────
            Section {
                Picker("Answer Detail", selection: $settings.answerDetail) {
                    ForEach(AnswerDetail.allCases) { Text($0.label).tag($0) }
                }
            } header: {
                Text("Chat with Documents")
            } footer: {
                Text("Controls only chat response length and detail. Does not "
                     + "affect reports, trends, parsing, or indexing.")
            }

            // ── Medical Documents ─────────────────────────────────────
            Section {
                LabeledContent("Index") {
                    if reindexing || index.state != .idle {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Reindex") { reindex() }
                            .disabled(parsedDocuments.isEmpty)
                    }
                }
            } header: {
                Text("Medical Documents")
            } footer: {
                Text("Rebuild document search from your parsed documents.")
            }

            // ── Security ──────────────────────────────────────────────
            securitySection

            // ── Clear User Data ───────────────────────────────────────
            Section {
                Button("Clear Everything", role: .destructive) {
                    confirmClear = true
                }
                .tint(.red)
            } header: {
                Text("Clear User Data")
            } footer: {
                Text(clearedMessage
                     ? "User data cleared. Downloaded models were kept."
                     : "Deletes uploaded documents and your profile. "
                       + "Downloaded models are kept.")
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: 620)
        .frame(maxWidth: .infinity)
        .confirmationDialog(
            "Clear all user data? Documents and profile will be deleted. This cannot be undone.",
            isPresented: $confirmClear, titleVisibility: .visible
        ) {
            Button("Clear Everything", role: .destructive) {
                // Wipe all user-created data, keeping downloaded models —
                // mirrors the Python clear_user_data scope.
                documentStore.deleteAll()
                biomarkers.deleteAll()
                report.delete()
                chats.deleteAll()
                index.clear()
                profileStore.profile = Profile()
                clearedMessage = true
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func reindex() {
        reindexing = true
        Task {
            await index.rebuild(documents: parsedDocuments, embedder: embedder)
            reindexing = false
        }
    }

    // MARK: Security

    @ViewBuilder
    private var securitySection: some View {
        Section {
            if security.isConfigured {
                SecureField("Current password", text: $currentPassword)
                SecureField("New password", text: $newPassword)
                Button("Change Password") { changePassword() }
                    .disabled(currentPassword.isEmpty || newPassword.isEmpty)
                Button("Disable Protection", role: .destructive) { disableProtection() }
                    .disabled(currentPassword.isEmpty)
            } else {
                SecureField("New password", text: $newPassword)
                SecureField("Confirm password", text: $confirmPassword)
                Button("Enable Protection") { enableProtection() }
                    .disabled(newPassword.isEmpty)
            }
            if !securityMessage.isEmpty {
                Text(securityMessage).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Security")
        } footer: {
            Text("Encrypts your documents, profile, chats, and reports with a "
                 + "password. You'll be asked for it each time the app starts.")
        }
    }

    private func enableProtection() {
        guard newPassword == confirmPassword else {
            securityMessage = "Passwords do not match."
            return
        }
        do {
            try security.enable(password: newPassword)
            securityMessage = "Password protection enabled."
            clearPasswordFields()
        } catch {
            securityMessage = error.localizedDescription
        }
    }

    private func changePassword() {
        do {
            try security.changePassword(current: currentPassword, new: newPassword)
            securityMessage = "Password changed."
            clearPasswordFields()
        } catch {
            securityMessage = error.localizedDescription
        }
    }

    private func disableProtection() {
        do {
            try security.disable(password: currentPassword)
            securityMessage = "Password protection disabled."
            clearPasswordFields()
        } catch {
            securityMessage = error.localizedDescription
        }
    }

    private func clearPasswordFields() {
        newPassword = ""; confirmPassword = ""; currentPassword = ""
    }
}

#Preview {
    SettingsView()
        .environment(SettingsStore())
        .environment(ModelStore())
        .environment(ProfileStore())
        .environment(DocumentStore())
        .environment(DocumentIndex())
        .environment(SecurityStore())
        .environment(Embedder())
        .environment(BiomarkerStore())
        .environment(HealthReportStore())
        .environment(ChatStore())
}
