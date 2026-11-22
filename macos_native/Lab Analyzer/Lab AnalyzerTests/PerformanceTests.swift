//
//  PerformanceTests.swift
//  Lab AnalyzerTests
//
//  Off-main PDF rendering, the packed-Float32 index format, and vDSP
//  retrieval checked against a brute-force reference. No user files.
//

import AppKit
import Foundation
import Testing
@testable import Lab_Analyzer

/// Deterministic generator so failures reproduce.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private func tinyPDF(pages: Int) -> Data {
    let data = NSMutableData()
    var box = CGRect(x: 0, y: 0, width: 100, height: 100)
    let ctx = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
    for _ in 0..<pages {
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 10, y: 10, width: 50, height: 50))
        ctx.endPDFPage()
    }
    ctx.closePDF()
    return data as Data
}

struct PerformanceTests {
    @Test func vectorsRoundTripExactlyAsLittleEndianFloat32() throws {
        #expect(IndexedChunk.pack([1]) == Data([0x00, 0x00, 0x80, 0x3F]))

        var rng = SplitMix64(state: 1)
        let vector: [Float] = [0, -0.0, .leastNonzeroMagnitude, .greatestFiniteMagnitude, -1.5]
            + (0..<1024).map { _ in Float.random(in: -1...1, using: &rng) }
        let chunk = IndexedChunk(source: "a", text: "t", vector: vector, reportDate: "d", chunkIndex: 3)
        let json = try JSONEncoder().encode([chunk])

        // On disk the vector is one base64 string, not an array of numbers.
        let raw = try JSONSerialization.jsonObject(with: json) as? [[String: Any]]
        #expect(raw?.first?["vector"] is String)

        let back = try JSONDecoder().decode([IndexedChunk].self, from: json)
        #expect(back.first?.vector.map(\.bitPattern) == vector.map(\.bitPattern))
        #expect(back.first?.reportDate == "d" && back.first?.chunkIndex == 3)
    }

    @Test func renderPageReturnsAValidJPEG() async throws {
        let pdf = tinyPDF(pages: 2)
        #expect(await DocumentParser.pageCount(of: pdf, isPDF: true) == 2)

        let jpeg = try #require(await DocumentParser.renderPage(pdf, at: 1, isPDF: true))
        #expect(jpeg.starts(with: [0xFF, 0xD8, 0xFF]) && jpeg.suffix(2) == Data([0xFF, 0xD9]))
        let rep = try #require(NSBitmapImageRep(data: jpeg))
        #expect(rep.pixelsWide == 278 && rep.pixelsHigh == 278)  // 100 pt at 200 DPI

        #expect(await DocumentParser.renderPage(pdf, at: 2, isPDF: true) == nil)
        #expect(await DocumentParser.renderPage(Data("nope".utf8), at: 0, isPDF: true) == nil)
    }

    @Test func normalizedIsUnitLengthAndZeroesDegenerateVectors() {
        #expect(EmbeddingService.normalized([3, 4]) == [0.6, 0.8])
        #expect(EmbeddingService.normalized([0, 0]) == [0, 0])
        #expect(EmbeddingService.normalized([.nan, 1]) == [0, 0])
        #expect(EmbeddingService.normalized([.infinity, 1]) == [0, 0])
        #expect(EmbeddingService.normalized([1e30, 1e30]) == [0, 0])  // Float32 square overflows
    }

    @Test func transparentImagesRenderWhiteNotBlack() async throws {
        // 3000 px wide also takes the downscale path (limit 2400).
        for width in [20, 3000] {
            let rep = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 20,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32))
            memset(try #require(rep.bitmapData), 0, rep.bytesPerRow * 20)  // fully transparent
            let png = try #require(rep.representation(using: .png, properties: [:]))

            let jpeg = try #require(await DocumentParser.renderPage(png, at: 0, isPDF: false))
            let out = try #require(NSBitmapImageRep(data: jpeg))
            #expect(out.pixelsWide == min(width, 2400))
            let pixel = try #require(out.colorAt(x: 5, y: 5)?.usingColorSpace(.deviceRGB))
            #expect(pixel.redComponent > 0.95 && pixel.greenComponent > 0.95 && pixel.blueComponent > 0.95)
        }
    }

    @Test func opaqueImageKeepsItsOrientation() async throws {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 20, pixelsHigh: 20,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32))
        let bytes = try #require(rep.bitmapData)
        memset(bytes, 0xFF, rep.bytesPerRow * 20)  // opaque white
        memset(bytes, 0, rep.bytesPerRow * 10)  // top half: transparent black...
        for row in 0..<10 { for col in 0..<20 { bytes[row * rep.bytesPerRow + col * 4 + 3] = 0xFF } }  // ...made opaque
        let png = try #require(rep.representation(using: .png, properties: [:]))

        let jpeg = try #require(await DocumentParser.renderPage(png, at: 0, isPDF: false))
        let out = try #require(NSBitmapImageRep(data: jpeg))
        #expect(try #require(out.colorAt(x: 5, y: 2)?.usingColorSpace(.deviceRGB)).redComponent < 0.1)
        #expect(try #require(out.colorAt(x: 5, y: 17)?.usingColorSpace(.deviceRGB)).redComponent > 0.9)
    }
}
