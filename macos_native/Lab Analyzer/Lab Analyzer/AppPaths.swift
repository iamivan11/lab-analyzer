//
//  AppPaths.swift
//  Lab Analyzer
//
//  Filesystem layout under macOS Application Support. Mirrors
//  config/paths.py so the native app reads/writes the same locations as
//  the Python version (~/Library/Application Support/Lab Analyzer/).
//

import Foundation

enum AppPaths {
    static let appName = "Lab Analyzer"

    static var dataDir: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0]
        return base.appendingPathComponent(appName, isDirectory: true)
    }

    /// Bundled llama-server (signed helper in Contents/Helpers), or nil if absent.
    static var llamaServerURL: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/llama-server")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    static var modelsDir: URL {
        dataDir.appendingPathComponent("models", isDirectory: true)
    }

    static var documentsDir: URL {
        dataDir.appendingPathComponent("documents", isDirectory: true)
    }

    /// Raw parsed markdown, one file per document: parsing_output/<stem>.md
    static var parsingOutputDir: URL {
        dataDir.appendingPathComponent("parsing_output", isDirectory: true)
    }

    static func parsedMarkdownURL(forDocument name: String) -> URL {
        let stem = (name as NSString).deletingPathExtension
        return parsingOutputDir.appendingPathComponent("\(stem).md")
    }

    /// Sidecar with the document's report metadata (date, type).
    static func parsedMetaURL(forDocument name: String) -> URL {
        let stem = (name as NSString).deletingPathExtension
        return parsingOutputDir.appendingPathComponent("\(stem).meta.json")
    }

    /// Directory that holds a given approved model's files:
    /// `models/<DisplayName>/`.
    static func modelDir(for model: ApprovedModel) -> URL {
        modelsDir.appendingPathComponent(model.displayName, isDirectory: true)
    }

    /// Path to one of a model's files (primary GGUF by default, or the
    /// projector when `localName` is given).
    static func modelFileURL(for model: ApprovedModel, localName: String? = nil) -> URL {
        modelDir(for: model).appendingPathComponent(localName ?? model.modelFile)
    }
}
