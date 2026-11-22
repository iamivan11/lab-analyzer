//
//  ProfileView.swift
//  Lab Analyzer
//
//  Patient profile form. Uses a native grouped Form so the section
//  cards, label alignment, and tab order come for free and feel like
//  System Settings. Edits bind to the ProfileStore, which persists on
//  every change — no Save button.
//

import SwiftUI

struct ProfileView: View {
    @Environment(ProfileStore.self) private var store

    var body: some View {
        Form {
            basics
            body_
            lifestyle
            history
        }
        .formStyle(.grouped)
        .frame(maxWidth: 620)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var basics: some View {
        @Bindable var store = store
        Section {
            TextField("Name", text: $store.profile.name)
            TextField("Age", text: digits($store.profile.age, max: 120))
            segmented("Gender", selection: $store.profile.gender, options: ["Male", "Female"])
        }
    }

    @ViewBuilder
    private var body_: some View {
        @Bindable var store = store
        Section {
            measurement("Weight", text: $store.profile.weight, unit: "kg", max: 500)
            measurement("Height", text: $store.profile.height, unit: "cm", max: 300)
        }
    }

    @ViewBuilder
    private var lifestyle: some View {
        @Bindable var store = store
        Section {
            segmented("Smoking", selection: $store.profile.smoking, options: ["Yes", "No"])
            segmented("Alcohol", selection: $store.profile.alcohol, options: ["Yes", "No"])
        }
    }

    @ViewBuilder
    private var history: some View {
        @Bindable var store = store
        Section {
            notes("Surgeries", text: $store.profile.surgeries)
            notes("Allergies", text: $store.profile.allergies)
            notes("Medicine", text: $store.profile.medicine)
            notes("Other", text: $store.profile.other)
        }
    }

    // MARK: Row builders

    private func measurement(_ label: String, text: Binding<String>, unit: String, max: Double) -> some View {
        LabeledContent(label) {
            HStack(spacing: 6) {
                TextField("", text: decimals(text, max: max))
                    .multilineTextAlignment(.trailing)
                    .frame(width: 70)
                Text(unit).foregroundStyle(.secondary)
            }
        }
    }

    private func segmented(_ label: String, selection: Binding<String>, options: [String]) -> some View {
        Picker(label, selection: selection) {
            Text("Not set").tag("")
            ForEach(options, id: \.self) { Text($0).tag($0) }
        }
        .pickerStyle(.segmented)
    }

    private func notes(_ label: String, text: Binding<String>) -> some View {
        TextField(label, text: text, axis: .vertical)
            .lineLimit(2...6)
    }

    // MARK: Filtered bindings

    private func digits(_ source: Binding<String>, max: Int) -> Binding<String> {
        Binding(
            get: { source.wrappedValue },
            set: { new in
                let digits = new.filter(\.isNumber)
                if digits.isEmpty { source.wrappedValue = ""; return }
                if let value = Int(digits), value > max {
                    source.wrappedValue = String(max)
                } else {
                    source.wrappedValue = digits
                }
            }
        )
    }

    private func decimals(_ source: Binding<String>, max: Double) -> Binding<String> {
        Binding(
            get: { source.wrappedValue },
            set: { new in
                let filtered = new.filter { $0.isNumber || $0 == "." }
                if let value = Double(filtered), value > max {
                    source.wrappedValue = String(Int(max))
                } else {
                    source.wrappedValue = filtered
                }
            }
        )
    }
}

#Preview {
    ProfileView().environment(ProfileStore())
}
