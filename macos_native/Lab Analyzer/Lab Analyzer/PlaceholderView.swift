//
//  PlaceholderView.swift
//  Lab Analyzer
//
//  Temporary empty section screen. Each real section (Chat, Documents,
//  Trends, ...) replaces this as it gets built out.
//

import SwiftUI

struct PlaceholderView: View {
    let section: AppSection

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: section.systemImage)
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text(section.rawValue)
                .font(.title2.weight(.semibold))
            Text("Coming soon")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#Preview {
    PlaceholderView(section: .chat)
}
