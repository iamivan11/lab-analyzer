//
//  EmbeddingService.swift
//  Lab Analyzer
//
//  Vector math for retrieval. Embeddings themselves now come from the
//  jina model via `Embedder`; only the similarity helper lives here.
//

import Foundation

enum EmbeddingService {
    static func cosineSimilarity(_ a: [Double], _ b: [Double]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot = 0.0, na = 0.0, nb = 0.0
        for i in a.indices {
            dot += a[i] * b[i]
            na += a[i] * a[i]
            nb += b[i] * b[i]
        }
        let denom = (na.squareRoot() * nb.squareRoot())
        return denom == 0 ? 0 : dot / denom
    }
}
