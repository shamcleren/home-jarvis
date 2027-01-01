import Foundation

/// Incremental clause splitter for low-latency Chinese/English streaming TTS.
///
/// Design goals:
/// - Emit the **first** speakable clause as early as possible once it reaches `firstClauseMinChars`
///   effective characters and hits a soft pause punctuation (`，、；,;：:`), or immediately at any
///   strong sentence-ending punctuation (`。！？!?\n`).
/// - Keep subsequent clauses natural by splitting on strong sentence-ending punctuation or longer
///   soft-pause clauses (`subsequentClauseMaxChars`).
/// - Avoid splitting inside decimal numbers (`20.5`), clock times (`7:30`), or unclosed quotes/brackets.
/// - Guarantee zero dropped or duplicated characters across `append(_:)` + `flush()`.
public struct StreamingClauseBuffer: Sendable {
    private static let strongPunctuation: Set<Character> = ["。", "！", "？", "!", "?", "\n"]
    private static let softPunctuation: Set<Character> = ["，", "、", "；", ",", ";", "：", ":"]
    private static let trailingClosers: Set<Character> = ["”", "’", "」", "』", "）", ")", "】", "]", "》"]

    private static let openingBrackets: [Character: Character] = [
        "「": "」",
        "『": "』",
        "（": "）",
        "(": ")",
        "【": "】",
        "[": "]",
        "《": "》",
        "“": "”",
        "‘": "’"
    ]
    private static let closingBrackets: Set<Character> = Set(openingBrackets.values)

    public let firstClauseMinChars: Int
    public let subsequentClauseMaxChars: Int

    private var buffer = ""
    private var emittedFirstClause = false

    public init(firstClauseMinChars: Int = 10, subsequentClauseMaxChars: Int = 42) {
        self.firstClauseMinChars = max(1, firstClauseMinChars)
        self.subsequentClauseMaxChars = max(firstClauseMinChars, subsequentClauseMaxChars)
    }

    public var isEmpty: Bool {
        buffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Appends a streaming text delta and returns zero or more ready-to-speak clauses in order.
    public mutating func append(_ delta: String) -> [String] {
        guard !delta.isEmpty else { return [] }
        buffer.append(delta)

        var emitted = [String]()
        while let splitEnd = findNextSplitIndex(in: buffer) {
            let prefix = String(buffer[..<splitEnd])
            buffer.removeSubrange(..<splitEnd)

            let cleaned = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
            if Self.hasSpeakableContent(cleaned) {
                emitted.append(cleaned)
                emittedFirstClause = true
            }
        }
        return emitted
    }

    /// Flushes any remaining buffered text when the LLM stream finishes.
    public mutating func flush() -> [String] {
        let remainder = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        buffer.removeAll(keepingCapacity: false)
        guard Self.hasSpeakableContent(remainder) else { return [] }
        emittedFirstClause = true
        return [remainder]
    }

    // MARK: - Split Heuristics

    private func findNextSplitIndex(in text: String) -> String.Index? {
        let chars = Array(text)
        guard !chars.isEmpty else { return nil }

        var bracketStack = [Character]()
        var asciiDoubleQuoteOpen = false
        var effectiveCount = 0

        var i = 0
        while i < chars.count {
            let ch = chars[i]

            if let expectedClose = Self.openingBrackets[ch] {
                bracketStack.append(expectedClose)
            } else if Self.closingBrackets.contains(ch) {
                if let last = bracketStack.last, last == ch {
                    bracketStack.removeLast()
                }
            } else if ch == "\"" {
                asciiDoubleQuoteOpen.toggle()
            }

            if Self.isEffectiveCharacter(ch) {
                effectiveCount += 1
            }

            let insideUnclosedPair = !bracketStack.isEmpty || asciiDoubleQuoteOpen

            // 1. Strong sentence-ending punctuation
            if Self.strongPunctuation.contains(ch) {
                if ch == "\n" || !insideUnclosedPair {
                    var endIdx = i + 1
                    while endIdx < chars.count,
                          Self.strongPunctuation.contains(chars[endIdx]) && chars[endIdx] != "\n"
                          || Self.trailingClosers.contains(chars[endIdx]) {
                        let nextCh = chars[endIdx]
                        if let last = bracketStack.last, last == nextCh {
                            bracketStack.removeLast()
                        }
                        endIdx += 1
                    }
                    return text.index(text.startIndex, offsetBy: endIdx)
                }
            }

            // 2. Soft pause punctuation (early first-clause cut or long subsequent clause cut)
            if !insideUnclosedPair && Self.softPunctuation.contains(ch) {
                // Guard clock times such as `7:30` / `12：05` (including streaming boundary `7:` waiting for `30`).
                if (ch == ":" || ch == "："), i > 0, Self.isASCIIDigit(chars[i - 1]) {
                    if i + 1 >= chars.count || Self.isASCIIDigit(chars[i + 1]) {
                        i += 1
                        continue
                    }
                }

                let threshold = emittedFirstClause ? subsequentClauseMaxChars : firstClauseMinChars
                if effectiveCount >= threshold {
                    var endIdx = i + 1
                    while endIdx < chars.count, Self.trailingClosers.contains(chars[endIdx]) {
                        endIdx += 1
                    }
                    return text.index(text.startIndex, offsetBy: endIdx)
                }
            }

            i += 1
        }
        return nil
    }

    private static func isASCIIDigit(_ ch: Character) -> Bool {
        ch >= "0" && ch <= "9"
    }

    private static func isEffectiveCharacter(_ ch: Character) -> Bool {
        for scalar in ch.unicodeScalars {
            if !scalar.properties.isWhitespace && !CharacterSet.punctuationCharacters.contains(scalar) {
                return true
            }
        }
        return false
    }

    private static func hasSpeakableContent(_ text: String) -> Bool {
        text.contains(where: isEffectiveCharacter)
    }
}
