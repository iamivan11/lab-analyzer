//
//  Profile.swift
//  Lab Analyzer
//
//  Patient profile: the basic context folded into the model's system
//  prompt. Persisted as profile.json under Application Support, mirroring
//  the Python version's PROFILE_FILE.
//

import Foundation
import SwiftUI

struct Profile: Codable, Equatable {
    var name = ""
    var age = ""
    var gender = ""          // "Male" | "Female" | ""
    var weight = ""          // kg
    var height = ""          // cm
    var smoking = ""         // "Yes" | "No" | ""
    var alcohol = ""         // "Yes" | "No" | ""
    var surgeries = ""
    var allergies = ""
    var medicine = ""
    var other = ""

    /// Required onboarding fields that are still empty (Name, Age, Gender) —
    /// mirrors the Python ProfileForm.missing_required_fields.
    var missingRequiredFields: [String] {
        var missing: [String] = []
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { missing.append("Name") }
        if age.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { missing.append("Age") }
        if gender.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { missing.append("Gender") }
        return missing
    }

    /// A compact, human-readable context block for the system prompt.
    /// Empty fields are omitted; returns "" when nothing is filled in.
    var contextString: String {
        var lines: [String] = []
        func add(_ label: String, _ value: String) {
            let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !v.isEmpty { lines.append("\(label): \(v)") }
        }
        add("Name", name)
        add("Age", age)
        add("Gender", gender)
        add("Weight (kg)", weight)
        add("Height (cm)", height)
        add("Smoking", smoking)
        add("Alcohol", alcohol)
        add("Surgeries", surgeries)
        add("Allergies", allergies)
        add("Medications", medicine)
        add("Other", other)
        guard !lines.isEmpty else { return "" }
        return "Patient profile:\n" + lines.joined(separator: "\n")
    }
}

@MainActor
@Observable
final class ProfileStore {
    var profile: Profile {
        didSet { save() }
    }

    private var fileURL: URL {
        AppPaths.dataDir.appendingPathComponent("profile.json")
    }

    init() {
        let url = AppPaths.dataDir.appendingPathComponent("profile.json")
        if let data = SecureFile.read(url),
           let decoded = try? JSONDecoder().decode(Profile.self, from: data) {
            profile = decoded
        } else {
            profile = Profile()
        }
    }

    /// Re-read from disk (e.g. after the data store is unlocked).
    func reload() {
        if let data = SecureFile.read(fileURL),
           let decoded = try? JSONDecoder().decode(Profile.self, from: data) {
            profile = decoded
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(profile) {
            SecureFile.write(data, to: fileURL)
        }
    }
}
