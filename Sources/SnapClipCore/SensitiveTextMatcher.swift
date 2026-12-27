import Foundation

/// Categories of text that usually should not be shared by accident.
public enum SensitiveTextKind: String, CaseIterable, Sendable {
    case secret, email, card, nationalID, bankAccount, phone

    public var label: String {
        switch self {
        case .secret: "Password or key"
        case .email: "Email address"
        case .card: "Card number"
        case .nationalID: "Thai ID number"
        case .bankAccount: "Bank account number"
        case .phone: "Phone number"
        }
    }
}

struct SensitiveTextMatch: Equatable, Sendable {
    let line: Int
    let range: Range<String.Index>
    let kind: SensitiveTextKind
}

/// Finds emails, phone numbers, card, ID, and bank account numbers, and credentials in recognized lines of text.
enum SensitiveTextMatcher {
    static func matches(in lines: [String]) -> [SensitiveTextMatch] {
        var found = lines.indices.flatMap { line in matches(in: lines[line], line: line) }
        for line in privateKeyLines(in: lines).union(wrappedSecretLines(in: lines, found: found)) {
            found.removeAll { $0.line == line }
            found.append(SensitiveTextMatch(line: line, range: lines[line].fullRange, kind: .secret))
        }
        for match in labelledNumbers(in: lines)
        where !found.contains(where: { $0.line == match.line && $0.range.overlaps(match.range) }) {
            found.append(match)
        }
        return found.sorted { ($0.line, $0.range.lowerBound.utf16Offset(in: lines[$0.line]))
            < ($1.line, $1.range.lowerBound.utf16Offset(in: lines[$1.line])) }
    }

    private static func matches(in text: String, line: Int) -> [SensitiveTextMatch] {
        var result: [SensitiveTextMatch] = []
        for rule in rules {
            for candidate in rule.candidates(in: text) {
                // `user:password@host` also looks like an email address. One match covers both and keeps the first kind.
                if let index = result.firstIndex(where: { $0.range.overlaps(candidate) }) {
                    let known = result[index]
                    let range = min(known.range.lowerBound, candidate.lowerBound)
                        ..< max(known.range.upperBound, candidate.upperBound)
                    result[index] = SensitiveTextMatch(line: line, range: range, kind: known.kind)
                } else {
                    result.append(SensitiveTextMatch(line: line, range: candidate, kind: rule.kind))
                }
            }
        }
        return result
    }

    // MARK: - Text spanning several lines

    private static func privateKeyLines(in lines: [String]) -> Set<Int> {
        var result: Set<Int> = []
        var isInsideKey = false
        for (index, line) in lines.enumerated() {
            if line.contains("BEGIN"), line.contains("PRIVATE KEY") { isInsideKey = true }
            guard isInsideKey else { continue }
            let isMarker = line.contains("PRIVATE KEY")
            guard isMarker || isTokenLike(line) else {
                isInsideKey = false
                continue
            }
            result.insert(index)
            if isMarker, line.contains("END") { isInsideKey = false }
        }
        return result
    }

    /// Long tokens wrap in terminals and chat windows, so a token that touches the end of a line covers the next one.
    private static func wrappedSecretLines(in lines: [String], found: [SensitiveTextMatch]) -> Set<Int> {
        var result: Set<Int> = []
        for match in found where match.kind == .secret {
            let text = lines[match.line]
            guard match.range.upperBound == text.endIndex, text[match.range].count >= 20 else { continue }
            var next = match.line + 1
            while next < lines.count, isTokenLike(lines[next]), lines[next].contains(where: \.isNumber) {
                result.insert(next)
                next += 1
            }
        }
        return result
    }

    /// Plain digits could be a timestamp or an order number, so they count only right after a label,
    /// on the same line or alone on the next one, as in a form.
    private static func labelledNumbers(in lines: [String]) -> [SensitiveTextMatch] {
        labelRules.flatMap { rule in
            lines.indices.flatMap { index -> [SensitiveTextMatch] in
                let text = lines[index]
                return rule.label.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { label in
                    guard let end = Range(label.range, in: text)?.upperBound else { return nil }
                    if let digit = text[end...].firstIndex(where: \.isNumber) {
                        guard text.distance(from: end, to: digit) <= 30 else { return nil }
                        return rule.number(in: text, from: digit, mustEndLine: false).map {
                            SensitiveTextMatch(line: index, range: $0, kind: rule.kind)
                        }
                    }
                    guard index + 1 < lines.count,
                          let start = lines[index + 1].firstIndex(where: { !$0.isWhitespace }) else { return nil }
                    return rule.number(in: lines[index + 1], from: start, mustEndLine: true).map {
                        SensitiveTextMatch(line: index + 1, range: $0, kind: rule.kind)
                    }
                }
            }
        }
    }

    private struct LabelRule: Sendable {
        let kind: SensitiveTextKind
        let label: NSRegularExpression
        let isValid: @Sendable ([Int]) -> Bool

        init(_ kind: SensitiveTextKind, _ label: String, isValid: @escaping @Sendable ([Int]) -> Bool) {
            self.kind = kind
            self.label = try! NSRegularExpression(pattern: label)
            self.isValid = isValid
        }

        func number(in text: String, from start: String.Index, mustEndLine: Bool) -> Range<String.Index>? {
            guard let range = text.range(
                of: #"^[0-9](?:[ -]?[0-9])+(?![0-9])"#, options: .regularExpression, range: start..<text.endIndex
            ), isValid(text[range].compactMap(\.wholeNumberValue)) else { return nil }
            return mustEndLine && text[range.upperBound...].contains { !$0.isWhitespace } ? nil : range
        }
    }

    private static let labelRules: [LabelRule] = [
        LabelRule(.nationalID, #"ประชาชน|(?i:\b(?:national|citizen|thai)\s+id\b|\bid\s+card\b)"#, isValid: isNationalID),
        // บัญชีผู้ใช้ is a user account, not a bank account.
        LabelRule(.bankAccount, #"บัญชี(?!ผู้ใช้)|(?i:\b(?:bank\s+account|account\s+(?:no|number))\b|\ba/c\b)"#) {
            (10...12).contains($0.count)
        }
    ]

    private static func isTokenLike(_ line: String) -> Bool {
        line.range(of: #"^\s*[A-Za-z0-9_+/=.\-]{8,}\s*$"#, options: .regularExpression) != nil
    }

    // MARK: - Rules

    private struct Rule: Sendable {
        let kind: SensitiveTextKind
        let expression: NSRegularExpression
        /// Narrows or rejects a raw match. Receives the text and the matched groups.
        let refine: @Sendable (String, [Range<String.Index>?]) -> Range<String.Index>?

        init(
            _ kind: SensitiveTextKind,
            _ pattern: String,
            refine: @escaping @Sendable (String, [Range<String.Index>?]) -> Range<String.Index>? = { $1[0] }
        ) {
            self.kind = kind
            self.expression = try! NSRegularExpression(pattern: pattern)
            self.refine = refine
        }

        func candidates(in text: String) -> [Range<String.Index>] {
            expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
                refine(text, (0..<match.numberOfRanges).map { Range(match.range(at: $0), in: text) })
            }
        }
    }

    private static let rules: [Rule] = [
        Rule(.secret, #"(?<![A-Za-z0-9])(?:"# + [
            "(?:AKIA|ASIA)[A-Z0-9]{16}",
            "gh[pousr]_[A-Za-z0-9]{20,}",
            "github_pat_[A-Za-z0-9_]{20,}",
            "glpat-[A-Za-z0-9_-]{16,}",
            "npm_[A-Za-z0-9]{30,}",
            "hf_[A-Za-z0-9]{20,}",
            "xox[abeprs]-[A-Za-z0-9-]{10,}",
            "sk-[A-Za-z0-9_-]{16,}",
            "[prs]k_(?:live|test)_[A-Za-z0-9]{10,}",
            "whsec_[A-Za-z0-9]{16,}",
            "AIza[A-Za-z0-9_-]{30,}",
            #"ya29\.[A-Za-z0-9_-]{20,}"#,
            #"SG\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}"#,
            #"eyJ[A-Za-z0-9_-]{10,}(?:\.[A-Za-z0-9_-]*){0,2}"#
        ].joined(separator: "|") + ")"),
        Rule(.secret, #"(?i)\bbearer\s+([A-Za-z0-9._~+/=-]{16,})"#) { $1[1] },
        Rule(.secret, #"[A-Za-z][A-Za-z0-9+.-]*://[^\s/:@]*:([^\s/@]+)@"#) { $1[1] },
        Rule(
            .secret,
            #"(?i)(?:(passw(?:or)?d|pwd|passcode)|secret|token|api[_ -]?key|access[_ -]?key|private[_ -]?key)["']?\s*[:=]\s*["']?([^\s"',;]{6,})"#
        ) { text, groups in
            guard let value = groups[2], isCredentialValue(text[value], allowsDigitsOnly: groups[1] != nil) else {
                return nil
            }
            return value
        },
        Rule(.secret, #"(?<![A-Za-z0-9_/+.=-])[A-Za-z0-9_+-]{32,}={0,2}(?![A-Za-z0-9_/])"#) { text, groups in
            guard let range = groups[0] else { return nil }
            let value = text[range]
            let isRandom = value.contains(where: \.isUppercase) && value.contains(where: \.isLowercase)
                && value.filter(\.isNumber).count >= 3
            return isRandom ? range : nil
        },
        Rule(.email, #"(?<![A-Za-z0-9._%+-])([A-Za-z0-9._%+-]+)@(?:[A-Za-z0-9-]+\.)+([A-Za-z]{2,})(?![A-Za-z0-9-])"#) { text, groups in
            guard let name = groups[1], let suffix = groups[2],
                  text[name] != "git", !fileSuffixes.contains(text[suffix].lowercased()) else { return nil }
            return groups[0]
        },
        Rule(.card, #"(?<![0-9-])(?:[0-9]{4}([ -])[0-9]{4}\1[0-9]{4}\1[0-9]{4}|[0-9]{4}[ -][0-9]{6}[ -][0-9]{4,5}|[0-9]{14,19})(?![0-9])"#) { text, groups in
            groups[0].flatMap { isCardNumber(text[$0]) ? $0 : nil }
        },
        // Thai words for "password", then the value with or without a colon.
        Rule(.secret, #"(?:รหัสผ่าน|รหัสลับ|พาสเวิร์ด)\s*(?:คือ\s*)?[:=]?\s*["']?([!-~]{6,})"#) { text, groups in
            guard let value = groups[1], isCredentialValue(text[value], allowsDigitsOnly: true) else { return nil }
            return value
        },
        // The way an ID number and a bank account are printed is distinctive enough without a label.
        Rule(.nationalID, #"(?<![0-9-])[1-8]([ -])[0-9]{4}\1[0-9]{5}\1[0-9]{2}\1[0-9](?![0-9-])"#) { text, groups in
            groups[0].flatMap { isNationalID(text[$0].compactMap(\.wholeNumberValue)) ? $0 : nil }
        },
        Rule(.bankAccount, #"(?<![0-9-])[0-9]{3}-[0-9]-[0-9]{5}-[0-9](?![0-9-])"#),
        // Thai mobile and landline numbers.
        Rule(.phone, #"(?<![0-9.-])(?:0[689][0-9][- ]?[0-9]{3}[- ]?[0-9]{4}|0[689]-[0-9]{4}-[0-9]{4}|0[2-57][- ][0-9]{3}[- ][0-9]{4}|0[3-57][0-9][- ][0-9]{3}[- ][0-9]{3})(?![0-9])"#),
        Rule(.phone, #"(?<![A-Za-z0-9+])\+[1-9][0-9 ().-]{7,24}"#) { text, groups in
            groups[0].flatMap { internationalNumber(in: text, range: $0) }
        },
        Rule(.phone, #"(?<![0-9.-])(?:1[-. ])?(?:\([0-9]{3}\) ?|[0-9]{3}[-.])[0-9]{3}[-.][0-9]{4}(?![0-9-])"#)
    ]

    /// `icon@2x.png` and similar asset names look like email addresses.
    private static let fileSuffixes: Set<String> = ["png", "jpg", "jpeg", "gif", "svg", "webp", "heic", "pdf", "css", "js"]

    private static func isCredentialValue(_ value: Substring, allowsDigitsOnly: Bool) -> Bool {
        // Code such as `token = makeToken()` or `password: ${DB_PASSWORD}` holds no secret.
        guard !value.hasPrefix("$"), !value.contains(where: { "(<{[".contains($0) }) else { return false }
        if value.allSatisfy(\.isNumber) { return allowsDigitsOnly }
        return value.contains { $0.isNumber || "!@#$%^&*+?~".contains($0) }
    }

    private static func isCardNumber(_ text: Substring) -> Bool {
        let digits = text.compactMap(\.wholeNumberValue)
        let number = digits.map(String.init).joined()
        let scheme = #"^(?:4[0-9]{15}(?:[0-9]{3})?|5[1-5][0-9]{14}|2[2-7][0-9]{14}|3[47][0-9]{13}|3(?:0[0-5]|[689][0-9])[0-9]{11}|35[0-9]{14}|6(?:011|4[4-9]|5|2)[0-9]{12,17})$"#
        guard number.range(of: scheme, options: .regularExpression) != nil else { return false }
        let sum = digits.reversed().enumerated().reduce(0) { total, item in
            guard item.offset % 2 == 1 else { return total + item.element }
            let doubled = item.element * 2
            return total + (doubled > 9 ? doubled - 9 : doubled)
        }
        return sum % 10 == 0
    }

    /// The last of the 13 digits is a check digit.
    @Sendable private static func isNationalID(_ digits: [Int]) -> Bool {
        guard digits.count == 13, (1...8).contains(digits[0]) else { return false }
        let sum = digits.prefix(12).enumerated().reduce(0) { $0 + $1.element * (13 - $1.offset) }
        return (11 - sum % 11) % 10 == digits[12]
    }

    /// Keeps at most the 15 digits an international number can have, ending on a digit.
    private static func internationalNumber(in text: String, range: Range<String.Index>) -> Range<String.Index>? {
        var digits = 0
        var end = range.lowerBound
        var index = range.lowerBound
        while index < range.upperBound, digits < 15 {
            let next = text.index(after: index)
            if text[index].isNumber {
                digits += 1
                end = next
            }
            index = next
        }
        return digits >= 9 ? range.lowerBound..<end : nil
    }
}

private extension String {
    var fullRange: Range<String.Index> { startIndex..<endIndex }
}
