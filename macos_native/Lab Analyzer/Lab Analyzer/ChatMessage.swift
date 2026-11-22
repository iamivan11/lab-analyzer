//
//  ChatMessage.swift
//  Lab Analyzer
//

import Foundation

struct ChatMessage: Identifiable, Equatable, Codable {
    enum Role: String, Codable { case user, assistant }

    var id = UUID()
    let role: Role
    var content: String
}
