import Foundation

/// Plain stdout has no record boundary. Publish text on each read instead of
/// blocking on the next LF. Hold only an unfinished scalar or one line ending
/// so the transcript retains its historical CRLF and trailing newline rules.
struct PlainTextStream {
    private(set) var carry = Data()

    mutating func consume(_ data: Data, final: Bool = false) -> String {
        var input = data
        if !carry.isEmpty {
            input = carry
            carry = Data()
            input.append(data)
        }
        return input.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> String in
            var end = bytes.count
            guard end > 0 else { return "" }
            if bytes[end - 1] == 0x0A {
                end -= 1
                if end > 0 && bytes[end - 1] == 0x0D { end -= 1 }
            } else if !final {
                if bytes[end - 1] == 0x0D {
                    end -= 1
                } else if bytes[end - 1] >= 0x80 {
                    end -= Self.unfinishedBytes(bytes)
                }
            }
            if !final && end != bytes.count { carry = Data(bytes[end...]) }
            let prefix = bytes[..<end]
            let decoded = String(decoding: prefix, as: UTF8.self)
            if prefix.contains(0x0D) {
                return decoded.replacingOccurrences(of: "\r\n", with: "\n", options: .literal)
            }
            return decoded
        }
    }

    private static func unfinishedBytes(_ bytes: UnsafeRawBufferPointer) -> Int {
        let count = bytes.count
        // At most three trailing bytes can belong to an unfinished UTF-8
        // scalar. Complete and malformed sequences go through Swift's decoder.
        for n in 1...min(3, count) {
            switch bytes[count - n] {
            case 0x80...0xBF: continue
            case 0xC2...0xDF: return n < 2 ? n : 0
            case 0xE0...0xEF: return n < 3 ? n : 0
            case 0xF0...0xF4: return n < 4 ? n : 0
            default: return 0
            }
        }
        return 0
    }
}
