//
//  EmbeddingService.swift
//  Lab Analyzer
//
//  Vector math for retrieval. Embeddings themselves now come from the
//  jina model via `Embedder`; only the similarity helpers live here.
//

import Accelerate
import Foundation

enum EmbeddingService {
    /// Float32 copy scaled to unit length, so cosine similarity against another
    /// unit vector is a plain dot product. A zero, NaN or overflowing vector
    /// becomes all zeros (similarity 0) rather than poisoning every score.
    static func normalized(_ v: [Double]) -> [Float] {
        let f = v.map(Float.init)
        let norm = vDSP.dot(f, f).squareRoot()
        return norm.isFinite && norm > 0 ? vDSP.multiply(1 / norm, f) : [Float](repeating: 0, count: f.count)
    }

    /// Dot product; 0 when the lengths differ or are empty.
    static func dot(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        return vDSP.dot(a, b)
    }

    /// Indices of the `k` vectors most similar to `query`, best first.
    /// All inputs must be unit length.
    static func topK(_ k: Int, of vectors: [[Float]], for query: [Float]) -> [Int] {
        vectors.indices
            .map { ($0, dot(query, vectors[$0])) }
            .sorted { $0.1 > $1.1 }
            .prefix(k)
            .map(\.0)
    }
}
