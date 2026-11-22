//
//  AppLog.swift
//  Lab Analyzer
//
//  Minimal plaintext file logger at logs/native.log. Used to capture
//  server lifecycle and parse failures so issues that only reproduce in
//  the running app (not in isolated llama-server tests) can be diagnosed.
//

import Foundation

enum AppLog {
    private static let queue = DispatchQueue(label: "com.labanalyzer.applog")

    private static let url: URL = {
        let dir = AppPaths.dataDir.appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("native.log")
    }()

    static func log(_ tag: String, _ message: String) {
        let line = "[\(timestamp())] [\(tag)] \(message)\n"
        queue.async {
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }

    private static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f.string(from: Date())
    }
}
