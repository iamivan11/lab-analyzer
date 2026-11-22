//
//  Theme.swift
//  Lab Analyzer
//
//  Catppuccin Mocha palette — mirrors the dark theme of the Python/Qt
//  version so the native rewrite stays visually consistent.
//

import SwiftUI

enum Theme {
    static let base = Color(hex: 0x1E1E2E)        // window background
    static let mantle = Color(hex: 0x181825)      // sidebar background
    static let surface = Color(hex: 0x313244)      // chips / cards
    static let overlay = Color(hex: 0x45475A)      // borders / grid
    static let text = Color(hex: 0xCDD6F4)         // primary text
    static let subtext = Color(hex: 0x6C7086)      // muted/status text
    static let blue = Color(hex: 0x89B4FA)         // accent / user
    static let green = Color(hex: 0xA6E3A1)        // ok / assistant
    static let red = Color(hex: 0xF38BA8)          // error / destructive
}

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }
}
