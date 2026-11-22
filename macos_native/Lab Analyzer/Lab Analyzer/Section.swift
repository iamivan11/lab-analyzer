//
//  Section.swift
//  Lab Analyzer
//
//  The app's top-level navigation sections. Order and labels mirror the
//  sidebar tiles of the Python/Qt version (ui/sections.py + screens.py):
//  Profile, Models, Documents, Chat, Health Report, Trends, Settings.
//

import SwiftUI

enum AppSection: String, CaseIterable, Identifiable {
    case profile = "My Profile"
    case models = "Models"
    case documents = "Medical Documents"
    case chat = "Chat with Documents"
    case healthReport = "Health Report"
    case trends = "Trends"
    case settings = "Settings"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .profile: return "person.crop.circle"
        case .models: return "cpu"
        case .documents: return "doc.text"
        case .chat: return "bubble.left.and.bubble.right"
        case .healthReport: return "heart.text.square"
        case .trends: return "chart.line.uptrend.xyaxis"
        case .settings: return "gearshape"
        }
    }
}
