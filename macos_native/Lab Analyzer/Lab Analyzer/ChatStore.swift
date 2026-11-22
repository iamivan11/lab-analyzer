//
//  ChatStore.swift
//  Lab Analyzer
//
//  Persists chat conversations as chats/<id>.json under Application
//  Support, mirroring the Python chat_store. Holds the active chat's
//  messages in memory for the view to bind to, and a lightweight list of
//  summaries for the sidebar.
//

import Foundation
import SwiftUI

struct SavedChat: Codable {
    let id: UUID
    var title: String
    var createdAt: Date
    var updatedAt: Date
    var messages: [ChatMessage]
}

struct ChatSummary: Identifiable, Hashable {
    let id: UUID
    let title: String
    let updatedAt: Date
}

@MainActor
@Observable
final class ChatStore {
    /// Sidebar list, newest first.
    private(set) var summaries: [ChatSummary] = []
    private(set) var currentID: UUID
    /// Active chat's messages — the view binds to and mutates this.
    var messages: [ChatMessage]

    private var createdAt: [UUID: Date] = [:]
    /// Title of the active chat. Auto-derived from the first message until
    /// the user renames it, after which the override sticks.
    private var currentTitle = "New Chat"

    private var dir: URL { AppPaths.dataDir.appendingPathComponent("chats", isDirectory: true) }

    init() {
        // Start a fresh in-memory chat; existing ones load into the list.
        let id = UUID()
        currentID = id
        messages = []
        createdAt[id] = Date()
        reloadSummaries()
    }

    // MARK: List

    private func reloadSummaries() {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil
        )) ?? []
        var loaded: [ChatSummary] = []
        for url in files where url.pathExtension == "json" {
            guard let data = SecureFile.read(url),
                  let chat = try? JSONDecoder.iso.decode(SavedChat.self, from: data)
            else { continue }
            createdAt[chat.id] = chat.createdAt
            loaded.append(ChatSummary(id: chat.id, title: chat.title, updatedAt: chat.updatedAt))
        }
        summaries = loaded.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Re-read the chat list (e.g. after unlock).
    func reload() { reloadSummaries() }

    // MARK: Actions

    func newChat() {
        persist()
        let id = UUID()
        currentID = id
        messages = []
        currentTitle = "New Chat"
        createdAt[id] = Date()
    }

    func select(_ id: UUID) {
        guard id != currentID else { return }
        persist()
        currentID = id
        if let data = SecureFile.read(path(id)),
           let chat = try? JSONDecoder.iso.decode(SavedChat.self, from: data) {
            messages = chat.messages
            currentTitle = chat.title
        } else {
            messages = []
            currentTitle = "New Chat"
        }
    }

    func delete(_ id: UUID) {
        try? FileManager.default.removeItem(at: path(id))
        ChatService.summaries[id] = nil
        reloadSummaries()
        if id == currentID {
            currentID = UUID()
            messages = []
            currentTitle = "New Chat"
            createdAt[currentID] = Date()
        }
    }

    /// Delete every saved chat and start fresh (used by Clear User Data).
    func deleteAll() {
        for summary in summaries {
            try? FileManager.default.removeItem(at: path(summary.id))
        }
        summaries = []
        ChatService.summaries.removeAll()
        currentID = UUID()
        messages = []
        currentTitle = "New Chat"
        createdAt[currentID] = Date()
    }

    /// Give a chat a custom title.
    func rename(_ id: UUID, to title: String) {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if id == currentID {
            currentTitle = clean
            persist()
        } else if let data = SecureFile.read(path(id)),
                  var chat = try? JSONDecoder.iso.decode(SavedChat.self, from: data) {
            chat.title = clean
            if let out = try? JSONEncoder.iso.encode(chat) {
                SecureFile.write(out, to: path(id))
            }
            reloadSummaries()
        }
    }

    /// Write the active chat to disk. No-op while it has no messages, so
    /// empty "New Chat" placeholders don't litter the list.
    func persist() {
        guard !messages.isEmpty else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Derive a title from the first message only while still untitled;
        // a user rename takes precedence.
        if currentTitle == "New Chat" || currentTitle.isEmpty {
            currentTitle = titleFromMessages()
        }
        let chat = SavedChat(
            id: currentID,
            title: currentTitle,
            createdAt: createdAt[currentID] ?? Date(),
            updatedAt: Date(),
            messages: messages
        )
        if let data = try? JSONEncoder.iso.encode(chat) {
            SecureFile.write(data, to: path(currentID))
        }
        reloadSummaries()
    }

    // MARK: Helpers

    private func titleFromMessages() -> String {
        if let first = messages.first(where: { $0.role == .user }) {
            let words = first.content.split(separator: " ").prefix(5)
            if !words.isEmpty { return words.joined(separator: " ") }
        }
        return "New Chat"
    }

    private func path(_ id: UUID) -> URL {
        dir.appendingPathComponent("\(id.uuidString).json")
    }
}

private extension JSONEncoder {
    static var iso: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }
}

private extension JSONDecoder {
    static var iso: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
