//
//  AppLifecycle.swift
//  Lab Analyzer
//
//  Tracks whether the app is terminating, so an in-flight chat generation
//  that gets cancelled during quit can be distinguished from a user-pressed
//  Stop — and surface the Python app's CHAT_INTERRUPTED_ON_CLOSE message.
//

import AppKit

@MainActor
enum AppLifecycle {
    private(set) static var isTerminating = false
    private static var started = false

    /// Register the terminate observer once, at app launch.
    static func start() {
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { isTerminating = true }
        }
    }
}
