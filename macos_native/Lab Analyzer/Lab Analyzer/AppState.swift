//
//  AppState.swift
//  Lab Analyzer
//
//  Small app-level flags. Tracks whether first-run onboarding is done,
//  mirroring the Python onboarding_complete setting.
//

import Foundation
import SwiftUI

@MainActor
@Observable
final class AppState {
    var onboardingComplete: Bool {
        didSet { UserDefaults.standard.set(onboardingComplete, forKey: key) }
    }

    private let key = "onboarding_complete"

    init() {
        onboardingComplete = UserDefaults.standard.bool(forKey: key)
    }
}
