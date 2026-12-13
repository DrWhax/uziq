import AudioCodecAPI

// Text decoding with the standard library only (no Foundation).

enum Text {
    /// ISO-8859-1: every byte is the Unicode scalar of the same value.
    static func latin1(_ bytes: [UInt8]) -> String {
        var scalars = String.UnicodeScalarView()
        for b in bytes { scalars.append(Unicode.Scalar(b)) }
        return String(scalars)
    }

    /// UTF-8 (a leading BOM is dropped); invalid sequences become U+FFFD.
    static func utf8(_ bytes: [UInt8]) -> String {
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            return String(decoding: bytes[3...], as: UTF8.self)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// UTF-8 when the bytes are valid UTF-8, otherwise ISO-8859-1. For
    /// formats that do not declare an encoding (RIFF INFO, AIFF, APE keys).
    static func utf8OrLatin1(_ bytes: [UInt8]) -> String {
        if let s = String(validating: bytes, as: UTF8.self) { return s }
        return latin1(bytes)
    }

    /// UTF-16. A BOM decides the byte order; without one, `bigEndian` does,
    /// or (when nil) a guess from where the zero bytes are.
    static func utf16(_ bytes: [UInt8], bigEndian: Bool?) -> String {
        var start = 0
        var big: Bool
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] == 0xFE {
            big = false
            start = 2
        } else if bytes.count >= 2, bytes[0] == 0xFE, bytes[1] == 0xFF {
            big = true
            start = 2
        } else if let bigEndian {
            big = bigEndian
        } else {
            // Mostly-ASCII text has its zero bytes in the high half of each unit.
            var evenZeros = 0
            var oddZeros = 0
            var i = 0
            while i + 1 < bytes.count {
                if bytes[i] == 0 { evenZeros += 1 }
                if bytes[i + 1] == 0 { oddZeros += 1 }
                i += 2
            }
            big = evenZeros > oddZeros
        }
        var units: [UInt16] = []
        units.reserveCapacity((bytes.count - start) / 2)
        var i = start
        while i + 1 < bytes.count {
            units.append(big ? UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1]) : UInt16(bytes[i + 1]) << 8 | UInt16(bytes[i]))
            i += 2
        }
        return String(decoding: units, as: UTF16.self)
    }

    /// Splits at NUL bytes (single-byte encodings).
    static func splitNul8(_ bytes: [UInt8]) -> [[UInt8]] {
        bytes.split(separator: 0, omittingEmptySubsequences: false).map { Array($0) }
    }

    /// Splits at NUL code units (two zero bytes at an even offset).
    static func splitNul16(_ bytes: [UInt8]) -> [[UInt8]] {
        var parts: [[UInt8]] = []
        var start = 0
        var i = 0
        while i + 1 < bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0 {
                parts.append(Array(bytes[start..<i]))
                start = i + 2
            }
            i += 2
        }
        parts.append(Array(bytes[min(start, bytes.count)...]))
        return parts
    }

    private static func isTrimmed(_ s: Unicode.Scalar) -> Bool {
        s.value == 0 || s.value == 0xFEFF || s.properties.isWhitespace
    }

    /// Removes leading and trailing whitespace, NULs and stray BOMs.
    static func trim(_ s: String) -> String {
        let scalars = s.unicodeScalars
        var low = scalars.startIndex
        var high = scalars.endIndex
        while low < high, isTrimmed(scalars[low]) { low = scalars.index(after: low) }
        while high > low, isTrimmed(scalars[scalars.index(before: high)]) { high = scalars.index(before: high) }
        if low == scalars.startIndex, high == scalars.endIndex { return s }
        return String(scalars[low..<high])
    }

    /// Trimmed text, or nil when empty or above the text limit.
    static func clean(_ s: String?) -> String? {
        guard let s else { return nil }
        let t = trim(s)
        guard !t.isEmpty, t.utf8.count <= AudioCodecLimits.maximumTextBytes else { return nil }
        return t
    }

    /// Cleans several values; drops empty ones and exact duplicates.
    static func cleanAll(_ values: [String]) -> [String] {
        var out: [String] = []
        for v in values {
            if let c = clean(v), !out.contains(c) { out.append(c) }
        }
        return out
    }

    /// Several values joined with "; " (first value alone if the join is too long).
    static func joined(_ values: [String]) -> String? {
        let all = cleanAll(values)
        guard let first = all.first else { return nil }
        let j = all.joined(separator: "; ")
        return j.utf8.count <= AudioCodecLimits.maximumTextBytes ? j : first
    }

    static func first(_ values: [String]) -> String? { cleanAll(values).first }

    static func isASCIIDigit(_ c: Character) -> Bool { c >= "0" && c <= "9" }
}

/// Normalisation of individual values shared by every format.
enum TagValue {
    /// "3", "03", "3/12", " 3 of 12" → 3. Zero, negative and non-numeric → nil.
    static func number(_ raw: String?) -> Int? {
        guard let raw else { return nil }
        let t = Text.trim(raw)
        let digits = t.prefix(while: Text.isASCIIDigit)
        guard !digits.isEmpty, digits.count <= 9, let n = Int(digits), n > 0 else { return nil }
        return n
    }

    /// "-6.53 dB", "+2.1 dB", "-6,53" → dB, clamped to ±30. Non-finite → nil.
    static func decibels(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        var t = Text.trim(raw)
        guard t.utf8.count <= 64 else { return nil }
        let lower = t.lowercased()
        if lower.hasSuffix("db") { t = String(t.dropLast(2)) }
        t = Text.trim(t).replacing(",", with: ".")
        guard !t.isEmpty, let v = Double(t), v.isFinite else { return nil }
        return min(30, max(-30, v))
    }
}
