import Foundation

/// The listener's custom pronunciations: a word or phrase and the spelling the
/// voice should read instead, applied to a script just before it reaches the
/// engine. The script, History and every stored transcript keep the original
/// text; only the text the model speaks is rewritten.
///
/// The text form is one rule per line, `word -> replacement` (or `→`).
/// Whitespace around both sides is ignored, as are lines without a separator
/// or without a word. When a word appears more than once, the last line wins.
public struct PronunciationCorrections: Equatable, Sendable {
    public struct Rule: Equatable, Sendable {
        /// The word or phrase to match, with its inner whitespace collapsed.
        public let word: String
        /// What the voice reads instead; may be empty, which drops the word.
        public let say: String

        public init(word: String, say: String) {
            self.word = word
            self.say = say
        }
    }

    /// Separators between a word and how to say it, e.g. `Dachary -> dakahri`.
    public static let separators = ["->", "→"]

    public let rules: [Rule]

    public var isEmpty: Bool { rules.isEmpty }

    public init(rules: [Rule]) {
        self.rules = rules
    }

    public init(parsing text: String) {
        var rules: [Rule] = []
        for line in text.split(whereSeparator: \.isNewline) {
            guard let (rawWord, rawSay) = Self.cut(line) else { continue }
            let fields = rawWord.split(whereSeparator: \.isWhitespace)
            guard !fields.isEmpty else { continue }
            let word = fields.joined(separator: " ")
            rules.removeAll { $0.word.caseInsensitiveCompare(word) == .orderedSame }
            rules.append(Rule(word: word, say: rawSay.trimmingCharacters(in: .whitespaces)))
        }
        self.rules = rules
    }

    /// Splits a line at its first separator.
    private static func cut(_ line: Substring) -> (word: Substring, say: Substring)? {
        var first: Range<Substring.Index>?
        for separator in separators {
            guard let range = line.range(of: separator) else { continue }
            if first.map({ range.lowerBound < $0.lowerBound }) ?? true {
                first = range
            }
        }
        guard let separator = first else { return nil }
        return (line[..<separator.lowerBound], line[separator.upperBound...])
    }

    /// Replaces each rule's word in `text` with its replacement. Matching
    /// ignores case, and words only match whole: `cat -> kat` changes "Cat"
    /// but not "category". Spaces inside a phrase match any run of
    /// whitespace, so "New York" still matches across a line break. Longer
    /// words take precedence over shorter ones they overlap, and replacements
    /// are never themselves rewritten by other rules.
    public func apply(to text: String) -> String {
        guard !rules.isEmpty, !text.isEmpty else { return text }
        let ordered = rules.enumerated().sorted { lhs, rhs in
            let (left, right) = (lhs.element.word.utf8.count, rhs.element.word.utf8.count)
            return left == right ? lhs.offset < rhs.offset : left > right
        }

        var spans: [(range: Range<String.Index>, say: String)] = []
        let whole = NSRange(text.startIndex..., in: text)
        for (_, rule) in ordered {
            let pattern = rule.word
                .split(separator: " ")
                .map { NSRegularExpression.escapedPattern(for: String($0)) }
                .joined(separator: "\\s+")
            guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                continue
            }
            for match in expression.matches(in: text, range: whole) {
                guard let range = Range(match.range, in: text), !range.isEmpty,
                      Self.isWholeWord(range, in: text),
                      !spans.contains(where: { $0.range.overlaps(range) })
                else { continue }
                spans.append((range, rule.say))
            }
        }
        guard !spans.isEmpty else { return text }
        spans.sort { $0.range.lowerBound < $1.range.lowerBound }

        var output = ""
        var last = text.startIndex
        for span in spans {
            output += text[last..<span.range.lowerBound]
            output += span.say
            last = span.range.upperBound
        }
        output += text[last...]
        return output
    }

    /// Whether `range` isn't part of a longer word. A match that begins or
    /// ends with punctuation (e.g. "C++") only needs a boundary on its
    /// word-character sides.
    private static func isWholeWord(_ range: Range<String.Index>, in text: String) -> Bool {
        let scalars = text.unicodeScalars
        guard let first = scalars[range].first, let last = scalars[range].last else { return false }
        if isWordScalar(first), range.lowerBound > scalars.startIndex,
           isWordScalar(scalars[scalars.index(before: range.lowerBound)]) {
            return false
        }
        if isWordScalar(last), range.upperBound < scalars.endIndex,
           isWordScalar(scalars[range.upperBound]) {
            return false
        }
        return true
    }

    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "_" { return true }
        let properties = scalar.properties
        if properties.isAlphabetic || properties.numericType != nil { return true }
        switch properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: return true
        default: return false
        }
    }
}
