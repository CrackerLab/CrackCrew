using System.Globalization;
using System.Text;

namespace CrackCrew.Core;

/// <summary>
/// Galaxy text utilities shared by the preparer and the index store (Swift: GalaxySearchText).
/// The semantic vector is a 128-d multi-scale feature-hashed bag of tokens; the dot product is the
/// cosine similarity of the L2-normalized vectors.
/// </summary>
public static class GalaxySearchText
{
    public const int VectorDim = 128;

    public static List<string> FirstDistinctTerms(IReadOnlyList<string> tokens, int limit)
    {
        var capacity = Math.Min(tokens.Count, limit);
        if (capacity <= 0) return [];
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var terms = new List<string>(capacity);
        // A lazy collection can reevaluate its predicate while deriving slice bounds.
        foreach (var token in tokens)
        {
            if (!seen.Add(token)) continue;
            terms.Add(token);
            if (terms.Count == limit) break;
        }
        return terms;
    }

    // WIN: Apple's NLTokenizer has no Windows equivalent (PORTING.md). Indexing and querying both go
    // through NlTokenizer, which emits Latin/digit words and overlapping CJK character bigrams and
    // applies the same lowercasing / punctuation-and-whitespace trimming / length >= 2 (or a single
    // Han character) acceptance rule and the same 160-token cap as the Swift engine — so retrieval
    // stays self-consistent even though term statistics differ from the macOS build.
    public static List<string> ExtractTokens(string text) => NlTokenizer.ExtractTokens(text);

    public static float[] ComputeSemanticVector(string text, IReadOnlyList<string> tokens)
    {
        var vec = new float[VectorDim];
        if (tokens.Count == 0) return vec;

        // 1. Multi-scale word + character bigram feature hashing (works 100% offline for CJK & English)
        foreach (var tok in tokens)
        {
            AddHashedFeature(tok, 1.0f, vec);
            if (Text.Count(tok) >= 3)
            {
                // Swift slices Array(tok) into grapheme-cluster Characters; keep the same unit here.
                var elements = new List<string>();
                var groups = StringInfo.GetTextElementEnumerator(tok);
                while (groups.MoveNext()) elements.Add((string)groups.Current!);
                for (var i = 0; i + 1 < elements.Count; i++)
                {
                    var bigram = elements[i] + elements[i + 1];
                    AddHashedFeature(bigram, 0.45f, vec);
                }
            }
        }

        // 2. L2 normalize with fixed-order lane-wise accumulation (the SIMD4 sum order, kept exactly:
        //    each lane accumulates independently, then the lanes are combined pairwise).
        float sumSq0 = 0, sumSq1 = 0, sumSq2 = 0, sumSq3 = 0;
        for (var i = 0; i < VectorDim; i += 4)
        {
            sumSq0 += vec[i] * vec[i];
            sumSq1 += vec[i + 1] * vec[i + 1];
            sumSq2 += vec[i + 2] * vec[i + 2];
            sumSq3 += vec[i + 3] * vec[i + 3];
        }
        var sumSq = (sumSq0 + sumSq1) + (sumSq2 + sumSq3);
        var norm = MathF.Sqrt(sumSq);
        if (norm > 1e-6f)
        {
            var invNorm = 1.0f / norm;
            for (var i = 0; i < VectorDim; i += 4)
            {
                vec[i] *= invNorm;
                vec[i + 1] *= invNorm;
                vec[i + 2] *= invNorm;
                vec[i + 3] *= invNorm;
            }
        }
        return vec;
    }

    private static void AddHashedFeature(string feature, float weight, float[] vec)
    {
        unchecked
        {
            // FNV-1a 64-bit deterministic hash (stable across launches)
            var hash = 14695981039346656037UL;
            foreach (var b in Encoding.UTF8.GetBytes(feature))
            {
                hash ^= b;
                hash *= 1099511628211UL;
            }
            var idx1 = (int)(hash % (ulong)VectorDim);
            var sign1 = ((hash >> 32) & 1) == 0 ? 1.0f : -1.0f;
            vec[idx1] += weight * sign1;

            var idx2 = (int)((hash >> 16) % (ulong)VectorDim);
            var sign2 = ((hash >> 48) & 1) == 0 ? 1.0f : -1.0f;
            vec[idx2] += (weight * 0.5f) * sign2;
        }
    }

    /// `dotProductSIMD` — the same lane-ordered accumulation without the SIMD type.
    public static float DotProduct(float[] a, float[] b)
    {
        if (a.Length != VectorDim || b.Length != VectorDim) return 0;
        float acc0 = 0, acc1 = 0, acc2 = 0, acc3 = 0;
        for (var i = 0; i < VectorDim; i += 4)
        {
            acc0 += a[i] * b[i];
            acc1 += a[i + 1] * b[i + 1];
            acc2 += a[i + 2] * b[i + 2];
            acc3 += a[i + 3] * b[i + 3];
        }
        return (acc0 + acc1) + (acc2 + acc3);
    }
}
