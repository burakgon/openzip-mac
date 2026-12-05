/// Patterns with * and ?, as in "*.tmp": the same rules as the app's, which hands them over.
struct PatternSet {
    private let masks: [[Unicode.Scalar]]

    init(_ patterns: [String]) {
        masks = patterns.map { Array($0.lowercased().unicodeScalars) }
    }

    var isEmpty: Bool { masks.isEmpty }

    func matches(_ name: String) -> Bool {
        guard !masks.isEmpty else { return false }
        let text = Array(name.lowercased().unicodeScalars)
        return masks.contains { Wildcard.matches(text, mask: $0) }
    }
}

enum Wildcard {
    static func matches(_ name: String, anyOf patterns: [String]) -> Bool {
        patterns.contains { matches(name, pattern: $0) }
    }

    /// Whether the whole name fits the pattern. Upper and lower case are the same.
    static func matches(_ name: String, pattern: String) -> Bool {
        matches(Array(name.lowercased().unicodeScalars), mask: Array(pattern.lowercased().unicodeScalars))
    }

    static func matches(_ text: [Unicode.Scalar], mask: [Unicode.Scalar]) -> Bool {
        var textIndex = 0, maskIndex = 0
        var star = -1, mark = 0
        while textIndex < text.count {
            if maskIndex < mask.count, mask[maskIndex] == "?" || mask[maskIndex] == text[textIndex] {
                textIndex += 1
                maskIndex += 1
            } else if maskIndex < mask.count, mask[maskIndex] == "*" {
                star = maskIndex
                mark = textIndex
                maskIndex += 1
            } else if star >= 0 {
                maskIndex = star + 1
                mark += 1
                textIndex = mark
            } else {
                return false
            }
        }
        while maskIndex < mask.count, mask[maskIndex] == "*" { maskIndex += 1 }
        return maskIndex == mask.count
    }
}
