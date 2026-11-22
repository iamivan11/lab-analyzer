//
//  LLMGate.swift
//  Lab Analyzer
//
//  Single-slot gate for the main chat/vision llama-server. The server runs
//  with --parallel 1, so only one section (chat, health report, trends
//  extraction, document parsing) may use it at a time. Every such action
//  acquires the gate before starting and releases it when done. Because all
//  calls happen on the main actor, acquire() is an atomic test-and-set —
//  closing the race window the per-section flags left open. Mirrors the
//  Python is_llm_busy() global gate.
//

import SwiftUI

@MainActor
@Observable
final class LLMGate {
    /// What currently holds the slot, for status/diagnostics. nil = free.
    private(set) var holder: String?

    var isBusy: Bool { holder != nil }

    /// Try to take the slot. Returns true if acquired, false if already busy.
    func acquire(_ who: String) -> Bool {
        guard holder == nil else { return false }
        holder = who
        return true
    }

    func release() {
        holder = nil
    }
}
