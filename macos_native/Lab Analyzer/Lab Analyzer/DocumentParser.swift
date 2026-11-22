//
//  DocumentParser.swift
//  Lab Analyzer
//
//  Renders a document to page images and extracts their text with the
//  loaded vision model, mirroring the Python document_parser: PDFs are
//  rasterised at 200 DPI, images used as-is, each page sent to the
//  OpenAI-compatible multimodal endpoint with the same extraction prompt.
//

import AppKit
import Foundation
import PDFKit

enum DocumentParser {
    static let extractionPrompt = """
    Extract ALL text from this document image exactly as it appears. \
    Preserve the structure: headings, tables, values, units, reference ranges. \
    For tables, use plain text columns aligned with | separators. \
    Do not add commentary or interpretation — only extract what is written.
    """

    /// Second-pass prompt that strips administrative noise (branding,
    /// addresses, boilerplate) while preserving all clinical content and
    /// table structure. Ported from the Python _SANITIZATION_PROMPT.
    static let sanitizationPrompt = """
    Clean this parsed medical document before storage.

    Remove only obvious non-medical noise, such as:
    - lab/clinic branding and marketing text
    - postal addresses
    - phone numbers
    - email addresses
    - website URLs
    - legal boilerplate and disclaimers
    - software/version strings
    - purely administrative filler that does not affect medical interpretation

    Preserve all medically relevant content exactly, including:
    - patient names
    - doctor names
    - dates
    - sample type
    - method
    - specimen details
    - test names
    - results
    - flags
    - units
    - reference ranges
    - findings
    - impressions
    - conclusions
    - any other clinical context

    Formatting rules:
    - Preserve the original structure of the document.
    - If the input contains real markdown tables, keep them as markdown tables.
    - Preserve table columns, row order, and pipe separators.
    - Do not flatten tables into prose, lists, or key-value blocks.
    - Do not convert normal non-table text into fake markdown table rows.
    - Keep ordinary text as ordinary paragraphs or lines.

    Important:
    - Do not rewrite, summarize, interpret, or normalize medical content.
    - Do not delete content unless it is clearly noise.
    - When unsure, keep the content.

    Return only the cleaned document text.
    """

    /// Extracts report date + type from parsed text (ported from the
    /// Python _METADATA_PROMPT).
    static let metadataPrompt = """
    Extract document metadata from this parsed medical document.

    Return strict JSON with exactly these fields:
    - "report_date": document/report date in DD/MM/YYYY format, or "" if unknown
    - "report_type": concise report type like "blood test", "urine test", \
    "ultrasound", or "" if unknown

    Rules:
    - Return JSON only. No prose. No markdown.
    - Use only those 2 fields.
    - Preserve DD/MM/YYYY format for report_date.
    - If unsure, use an empty string.
    """

    private static let pdfDPI: CGFloat = 200
    private static let maxOutputTokens = 8192

    /// Best-effort report metadata extraction. Returns empty strings on any
    /// failure — metadata is supplementary, not required.
    /// Only cancellation propagates, so a cancelled parse saves nothing.
    static func extractMetadata(
        text: String, baseURL: URL
    ) async throws -> (reportDate: String, reportType: String) {
        let content: String
        do {
            content = try await LLMStream.complete(
                system: metadataPrompt, user: text, baseURL: baseURL, maxTokens: 256)
        } catch let cancel as CancellationError {
            throw cancel
        } catch {
            return ("", "")
        }
        guard let obj = jsonObject(content) else { return ("", "") }
        let date = normalizeReportDate((obj["report_date"] as? String) ?? "")
        let type = ((obj["report_type"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (date, type)
    }

    /// ISO (yyyy-MM-dd) → DD/MM/YYYY; pass DD/MM/YYYY through; else "".
    private static func normalizeReportDate(_ value: String) -> String {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let m = try? Regex("^([0-9]{4})-([0-9]{2})-([0-9]{2})$").firstMatch(in: v) {
            return "\(m[3].substring ?? "")/\(m[2].substring ?? "")/\(m[1].substring ?? "")"
        }
        if v.wholeMatch(of: try! Regex("^[0-9]{2}/[0-9]{2}/[0-9]{4}$")) != nil { return v }
        return ""
    }

    private static func jsonObject(_ text: String) -> [String: Any]? {
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}"), start < end else { return nil }
        let slice = String(text[start...end])
        return (try? JSONSerialization.jsonObject(with: Data(slice.utf8))) as? [String: Any]
    }

    /// Parse a document file into markdown. `onPage` reports (done, total)
    /// as each page completes. Throws on render or network failure.
    static func parse(
        fileURL: URL, baseURL: URL,
        onPage: @MainActor (Int, Int) -> Void = { _, _ in }
    ) async throws -> String {
        let images = try pageImages(for: fileURL)
        guard !images.isEmpty else {
            throw LlamaError.message("Could not render any pages from this document.")
        }

        var pages: [String] = []
        for (index, jpeg) in images.enumerated() {
            try Task.checkCancellation()
            let text = try await extract(jpeg: jpeg, page: index + 1, baseURL: baseURL)
            pages.append(try await sanitize(page: text, baseURL: baseURL))
            let done = index + 1
            await MainActor.run { onPage(done, images.count) }
        }
        return pages.joined(separator: "\n\n")
    }

    /// Second pass: strip administrative noise and keep clinical content +
    /// tables (mirrors the Python filtering_output step). Runs per page so
    /// one capped call can never silently drop later pages. Best-effort —
    /// any failure keeps the page's raw text; only cancellation propagates.
    private static func sanitize(page raw: String, baseURL: URL) async throws -> String {
        guard !raw.isEmpty else { return raw }
        do {
            let (cleaned, reason) = try await LLMStream.completion(
                system: sanitizationPrompt, user: raw, baseURL: baseURL,
                maxTokens: maxOutputTokens)
            return keepSanitized(cleaned, finishReason: reason, raw: raw) ? cleaned : raw
        } catch let cancel as CancellationError {
            throw cancel
        } catch {
            return raw
        }
    }

    /// Accept the cleaned text only if the model finished cleanly ("stop")
    /// and kept at least 40% of the raw length (less suggests real content
    /// was dropped).
    static func keepSanitized(_ cleaned: String, finishReason: String?, raw: String) -> Bool {
        finishReason == "stop"
            && !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && cleaned.count >= raw.count * 2 / 5
    }

    // MARK: Rendering

    /// JPEG data for each page (PDF) or the single image. Loads the file
    /// through SecureFile so encrypted-at-rest documents decrypt in memory
    /// (no temp file) before rendering.
    private static func pageImages(for url: URL) throws -> [Data] {
        guard let fileData = SecureFile.read(url) else {
            throw LlamaError.message("Could not read the document.")
        }
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" {
            guard let doc = PDFDocument(data: fileData) else {
                throw LlamaError.message("Could not open PDF.")
            }
            let scale = pdfDPI / 72
            var out: [Data] = []
            for i in 0..<doc.pageCount {
                guard let page = doc.page(at: i) else { continue }
                let bounds = page.bounds(for: .mediaBox)
                let w = Int((bounds.width * scale).rounded())
                let h = Int((bounds.height * scale).rounded())
                if let data = rasterize(page: page, bounds: bounds, pixelsWide: w, pixelsHigh: h) {
                    out.append(data)
                }
            }
            return out
        } else {
            guard let image = NSImage(data: fileData), let data = jpegData(image) else {
                throw LlamaError.message("Could not read image.")
            }
            return [data]
        }
    }

    /// Largest image edge (px) sent to the vision encoder. The encoder
    /// dispatches one Metal threadgroup thread per image patch; too many
    /// patches overflow Metal's 65535-per-dimension limit and crash the
    /// server (assertion in validateBuiltinArguments). 200-DPI A4 (~1654x2339)
    /// is well under it; this cap protects oversized inputs (e.g. phone
    /// photos, or a Retina-doubled render).
    private static let maxImageEdge: CGFloat = 2400

    /// Rasterize a PDF page to exactly `pixelsWide x pixelsHigh` pixels.
    /// Drawing into an explicit bitmap rep (not PDFPage.thumbnail) avoids the
    /// display's backing-scale factor silently doubling the pixel count on
    /// Retina screens, which is what pushed the encoder past the Metal limit.
    private static func rasterize(
        page: PDFPage, bounds: CGRect, pixelsWide: Int, pixelsHigh: Int
    ) -> Data? {
        var w = pixelsWide, h = pixelsHigh
        let longest = CGFloat(max(w, h))
        if longest > maxImageEdge {
            let s = maxImageEdge / longest
            w = Int((CGFloat(w) * s).rounded()); h = Int((CGFloat(h) * s).rounded())
        }
        guard w > 0, h > 0,
              let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        rep.size = NSSize(width: w, height: h)
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        let cg = ctx.cgContext
        cg.setFillColor(NSColor.white.cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: w, height: h))
        cg.scaleBy(x: CGFloat(w) / bounds.width, y: CGFloat(h) / bounds.height)
        cg.translateBy(x: -bounds.minX, y: -bounds.minY)
        page.draw(with: .mediaBox, to: cg)
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9])
    }

    /// JPEG for a standalone image, downscaled so its longest edge stays
    /// within the vision encoder's Metal limit (see maxImageEdge).
    private static func jpegData(_ image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        let longest = CGFloat(max(rep.pixelsWide, rep.pixelsHigh))
        let target: NSBitmapImageRep
        if longest > maxImageEdge {
            let s = maxImageEdge / longest
            let w = Int((CGFloat(rep.pixelsWide) * s).rounded())
            let h = Int((CGFloat(rep.pixelsHigh) * s).rounded())
            guard w > 0, h > 0, let scaled = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            else { return nil }
            scaled.size = NSSize(width: w, height: h)
            guard let ctx = NSGraphicsContext(bitmapImageRep: scaled) else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            rep.draw(in: CGRect(x: 0, y: 0, width: w, height: h))
            NSGraphicsContext.restoreGraphicsState()
            target = scaled
        } else {
            target = rep
        }
        return target.representation(using: .jpeg, properties: [.compressionFactor: 0.9])
    }

    // MARK: Vision request

    private static func extract(jpeg: Data, page: Int, baseURL: URL) async throws -> String {
        let dataURI = "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
        let body: [String: Any] = [
            "model": "local",
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "image_url", "image_url": ["url": dataURI]],
                    ["type": "text", "text": extractionPrompt],
                ],
            ]],
            "stream": false,
            "max_tokens": maxOutputTokens,
            "chat_template_kwargs": ["enable_thinking": false],
        ]

        var request = URLRequest(url: baseURL.appendingPathComponent("v1/chat/completions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 600

        let (data, response) = try await LLMStream.withRetries {
            try await URLSession.shared.data(for: request)
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            let body = String(data: data, encoding: .utf8) ?? ""
            throw LlamaError.message(LLMStream.serverError(status: code, body: body))
        }
        guard
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let choices = obj["choices"] as? [[String: Any]],
            let message = choices.first?["message"] as? [String: Any],
            let content = message["content"] as? String
        else {
            throw LlamaError.message("Could not read the model's response.")
        }
        // Truncated text would be saved as if complete; fail the document instead.
        guard choices.first?["finish_reason"] as? String == "stop" else {
            throw LlamaError.message("Page \(page) cut off at the output limit; document not saved.")
        }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
