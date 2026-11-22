//
//  UnlockView.swift
//  Lab Analyzer
//
//  Shown at launch when password protection is enabled and the data store
//  is still locked. A correct password unwraps the data key for the
//  session, after which the data stores reload their decrypted contents.
//

import SwiftUI

struct UnlockView: View {
    @Environment(SecurityStore.self) private var security

    @State private var password = ""
    @State private var error = false

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.shield").font(.system(size: 52)).foregroundStyle(.tint)
            Text("Lab Analyzer is locked").font(.title2.weight(.semibold))
            Text("Enter your password to unlock your data.")
                .foregroundStyle(.secondary)

            SecureField("Password", text: $password)
                .textFieldStyle(.roundedBorder)
                .frame(width: 260)
                .onSubmit(unlock)

            if error {
                Text("Incorrect password.").font(.caption).foregroundStyle(.red)
            }

            Button("Unlock", action: unlock)
                .buttonStyle(.borderedProminent)
                .disabled(password.isEmpty)
        }
        .padding(40)
        .frame(minWidth: 460, minHeight: 380)
    }

    private func unlock() {
        guard !password.isEmpty else { return }
        if security.unlock(password: password) {
            error = false
        } else {
            error = true
            password = ""
        }
    }
}
