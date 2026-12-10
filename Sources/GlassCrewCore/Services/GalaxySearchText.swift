import Foundation
import NaturalLanguage

enum GalaxySearchText {
    static let vectorDim = 128

    static func firstDistinctTerms(_ tokens: [String], limit: Int) -> [String] {
        let capacity = min(tokens.count, limit)
        guard capacity > 0 else { return [] }
        var seen = Set<String>(minimumCapacity: capacity)
        var terms: [String] = []
        terms.reserveCapacity(capacity)
        // A lazy collection can reevaluate its predicate while deriving slice bounds.
        for token in tokens where seen.insert(token).inserted {
            terms.append(token)
            if terms.count == limit { break }
        }
        return terms
    }

    static func extractTokens(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = trimmed
        var tokens: [String] = []
        tokenizer.enumerateTokens(in: trimmed.startIndex..<trimmed.endIndex) { range, _ in
            let tok = trimmed[range].lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
            if tok.count >= 2 || (tok.count == 1 && tok.unicodeScalars.first.map({ $0.value >= 0x4E00 && $0.value <= 0x9FFF }) == true) {
                tokens.append(tok)
            }
            return tokens.count < 160
        }
        return tokens
    }

    static func computeSemanticVector(text: String, tokens: [String]) -> [Float] {
        var vec = [Float](repeating: 0, count: vectorDim)
        guard !tokens.isEmpty else { return vec }

        // 1. Multi-scale word + character bigram feature hashing (works 100% offline for CJK & English)
        for tok in tokens {
            addHashedFeature(tok, weight: 1.0, into: &vec)
            let chars = Array(tok)
            if chars.count >= 3 {
                for i in 0..<(chars.count - 1) {
                    let bigram = String(chars[i...i + 1])
                    addHashedFeature(bigram, weight: 0.45, into: &vec)
                }
            }
        }

        // 2. L2 normalize with fixed-order SIMD4 accumulation (alignment-independent on Intel & Apple Silicon)
        var sumSqAcc = SIMD4<Float>.zero
        for i in stride(from: 0, to: vectorDim, by: 4) {
            let v = SIMD4<Float>(vec[i], vec[i + 1], vec[i + 2], vec[i + 3])
            sumSqAcc += v * v
        }
        let sumSq = (sumSqAcc[0] + sumSqAcc[1]) + (sumSqAcc[2] + sumSqAcc[3])
        let norm = sqrt(sumSq)
        if norm > 1e-6 {
            let invNorm = 1.0 / norm
            for i in stride(from: 0, to: vectorDim, by: 4) {
                let scaled = SIMD4<Float>(vec[i], vec[i + 1], vec[i + 2], vec[i + 3]) * invNorm
                vec[i] = scaled[0]
                vec[i + 1] = scaled[1]
                vec[i + 2] = scaled[2]
                vec[i + 3] = scaled[3]
            }
        }
        return vec
    }

    private static func addHashedFeature(_ feature: String, weight: Float, into vec: inout [Float]) {
        // FNV-1a 64-bit deterministic hash (stable across launches)
        var hash: UInt64 = 14695981039346656037
        for b in feature.utf8 {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        let idx1 = Int(hash % UInt64(vectorDim))
        let sign1: Float = ((hash >> 32) & 1) == 0 ? 1.0 : -1.0
        vec[idx1] += weight * sign1

        let idx2 = Int((hash >> 16) % UInt64(vectorDim))
        let sign2: Float = ((hash >> 48) & 1) == 0 ? 1.0 : -1.0
        vec[idx2] += (weight * 0.5) * sign2
    }

    static func dotProductSIMD(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == vectorDim, b.count == vectorDim else { return 0 }
        var acc = SIMD4<Float>.zero
        for i in stride(from: 0, to: vectorDim, by: 4) {
            let va = SIMD4<Float>(a[i], a[i + 1], a[i + 2], a[i + 3])
            let vb = SIMD4<Float>(b[i], b[i + 1], b[i + 2], b[i + 3])
            acc += va * vb
        }
        return (acc[0] + acc[1]) + (acc[2] + acc[3])
    }
}
