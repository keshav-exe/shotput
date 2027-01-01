import Foundation

/// Finds secrets in recognised text. Pure: no OCR, no image. Ranges are UTF-16 NSRanges into
/// the original string so Vision can turn them into boxes.
enum SecretFinder {
    struct Match: Equatable {
        var range: NSRange
        var kind: Kind
    }

    enum Kind: String, Equatable {
        case email, phone, ip, card, jwt, privateKey, providerKey, bearer, urlSecret, assignment, entropy
    }

    /// Matches in one line or a blob of lines. Longer, more specific hits win when they overlap.
    static func matches(in text: String) -> [Match] {
        guard !text.isEmpty else { return [] }
        let ns = text as NSString
        var found: [Match] = []
        found += emails(in: ns)
        found += phones(in: ns)
        found += ips(in: ns)
        found += cards(in: ns)
        found += jwts(in: ns)
        found += privateKeys(in: ns)
        found += providerKeys(in: ns)
        found += bearers(in: ns)
        found += urlSecrets(in: ns)
        found += assignments(in: ns)
        found += entropyTokens(in: ns)
        return uniqued(found)
    }

    /// Matches for each line of a page. A private key runs over many lines that say nothing on
    /// their own, so those are followed from its first line to its last.
    static func matches(inLines lines: [String]) -> [[Match]] {
        var insideKey = false
        return lines.map { line in
            let whole = NSRange(location: 0, length: (line as NSString).length)
            if keyEdge("BEGIN", line) { insideKey = true }
            guard insideKey else { return matches(in: line) }
            if keyEdge("END", line) { insideKey = false }
            // The last line may be off the picture: stop at anything that reads as words.
            else if !line.contains("-----"), line.contains(" "), !line.contains(":") {
                insideKey = false
                return matches(in: line)
            }
            return [Match(range: whole, kind: .privateKey)]
        }
    }

    private static func keyEdge(_ word: String, _ line: String) -> Bool {
        let upper = line.uppercased()
        return upper.contains(word) && upper.contains("PRIVATE KEY") && upper.contains("--")
    }

    // MARK: Patterns

    private static func emails(in ns: NSString) -> [Match] {
        // Spaces around @ survive OCR; the local part still has to look like an address.
        hits(email, in: ns, kind: .email) { text in
            let compact = text.replacingOccurrences(of: " ", with: "")
            return compact.contains("@") && compact.contains(".")
        }
    }

    private static func phones(in ns: NSString) -> [Match] {
        hits(phone, in: ns, kind: .phone) { text in
            // Dates and bare counters are digits too. A phone number has a plus or is broken up.
            guard text.hasPrefix("+") || text.contains(where: { " ().-".contains($0) }),
                  date.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) == nil else { return false }
            let digits = text.filter(\.isNumber)
            return (10 ... 15).contains(digits.count)
        }
    }

    private static func ips(in ns: NSString) -> [Match] {
        var found = hits(ipv4, in: ns, kind: .ip) { text in
            let parts = text.split(separator: ".").compactMap { Int($0) }
            guard parts.count == 4, parts.allSatisfy({ (0 ... 255).contains($0) }) else { return false }
            let dotted = parts.map(String.init).joined(separator: ".")
            if dotted == "127.0.0.1" || dotted == "0.0.0.0" { return false }
            return true
        }
        found += hits(ipv6, in: ns, kind: .ip) { text in
            // OCR mixes up 0 and O, 1 and l. A sentence can also end an address with a colon.
            var compact = String(text.map { "Oo".contains($0) ? "0" : "Il".contains($0) ? "1" : $0 })
            if compact.hasSuffix(":"), !compact.hasSuffix("::") { compact.removeLast() }
            guard compact != "::1", compact.contains(where: \.isNumber) else { return false }
            var address = in6_addr()
            return inet_pton(AF_INET6, compact, &address) == 1
        }
        return found
    }

    private static func cards(in ns: NSString) -> [Match] {
        hits(card, in: ns, kind: .card) { text in
            let digits = text.compactMap { ocrDigit($0) }
            guard (13 ... 19).contains(digits.count) else { return false }
            return luhn(digits)
        }
    }

    private static func jwts(in ns: NSString) -> [Match] {
        hits(jwt, in: ns, kind: .jwt) { text in
            let parts = text.split(separator: ".")
            return parts.count == 3 && (parts[0].hasPrefix("eyJ") || parts[0].hasPrefix("ey"))
        }
    }

    private static func privateKeys(in ns: NSString) -> [Match] {
        hits(privateKey, in: ns, kind: .privateKey)
    }

    private static func providerKeys(in ns: NSString) -> [Match] {
        hits(provider, in: ns, kind: .providerKey)
    }

    private static func bearers(in ns: NSString) -> [Match] {
        var found: [Match] = []
        bearer.enumerateMatches(in: ns as String, range: NSRange(location: 0, length: ns.length)) { result, _, _ in
            guard let result, result.numberOfRanges >= 2 else { return }
            let token = result.range(at: 1)
            guard token.length >= 8 else { return }
            found.append(Match(range: token, kind: .bearer))
        }
        return found
    }

    private static func urlSecrets(in ns: NSString) -> [Match] {
        var found: [Match] = []
        urlUser.enumerateMatches(in: ns as String, range: NSRange(location: 0, length: ns.length)) { result, _, _ in
            guard let result, result.numberOfRanges >= 2 else { return }
            found.append(Match(range: result.range(at: 1), kind: .urlSecret))
        }
        urlQuery.enumerateMatches(in: ns as String, range: NSRange(location: 0, length: ns.length)) { result, _, _ in
            guard let result, result.numberOfRanges >= 3 else { return }
            let value = result.range(at: 2)
            let text = ns.substring(with: value)
            guard looksLikeToken(text) else { return }
            found.append(Match(range: value, kind: .urlSecret))
        }
        return found
    }

    private static func assignments(in ns: NSString) -> [Match] {
        var found: [Match] = []
        assignment.enumerateMatches(in: ns as String, range: NSRange(location: 0, length: ns.length)) { result, _, _ in
            guard let result else { return }
            let name = ns.substring(with: result.range(at: 1)).lowercased()
            // Quoted values can hold spaces; the quotes themselves can stay.
            guard let value = (2 ... 4).map(result.range(at:)).first(where: { $0.location != NSNotFound }), value.length > 0 else { return }
            let text = ns.substring(with: value)
            let isPassword = name.contains("pass") || name.contains("pwd")
            guard !isCode(text), isPassword || (text.count >= 6 && Int(text) == nil) else { return }
            found.append(Match(range: value, kind: .assignment))
        }
        return found
    }

    /// The right-hand side of source code rather than a value: a type, a literal, a lookup.
    private static func isCode(_ text: String) -> Bool {
        let word = text.trimmingCharacters(in: CharacterSet(charactersIn: "?!;,()[]{}")).lowercased()
        let words: Set = ["", "string", "str", "text", "varchar", "bool", "boolean", "int", "number", "any", "data", "null", "nil", "none",
                          "true", "false", "undefined", "required", "optional"]
        return words.contains(word) || text.contains("(")
            || ["process.env", "os.environ", "env.", "import.meta", "${", "$(", "{{", "<"].contains { text.hasPrefix($0) }
    }

    private static func entropyTokens(in ns: NSString) -> [Match] {
        hits(entropy, in: ns, kind: .entropy) { text in
            isHighEntropy(text)
        }
    }

    // MARK: Entropy and filters

    /// 24+ mixed characters that are not a SHA, UUID, path, or ordinary word.
    static func isHighEntropy(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 24 else { return false }
        if uuid.matches(text) { return false }
        if sha.matches(text) { return false }
        // Base64 has slashes too. A path has short, readable pieces; a key has long, mixed ones.
        if text.contains("/") {
            let pieces = text.split(separator: "/")
            guard !text.hasPrefix("/"), text.count >= 36, text.count / max(pieces.count, 1) >= 9,
                  text.filter(\.isNumber).count >= 2, text.contains(where: \.isUppercase), text.contains(where: \.isLowercase)
            else { return false }
        }
        if text.contains(".") && text.split(separator: ".").allSatisfy({ $0.allSatisfy(\.isLetter) }) { return false }
        let letters = text.filter(\.isLetter)
        let digits = text.filter(\.isNumber)
        let other = text.filter { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "_" }
        // A long lowercase word, or words joined by hyphens, is not a token.
        if digits.isEmpty, other.isEmpty, letters.count == text.filter({ $0 != "-" && $0 != "_" }).count,
           text == text.lowercased() || text == text.uppercased() && letters.count == text.count {
            if shannon(text.lowercased()) < 3.6 { return false }
        }
        let classes = [text.contains(where: \.isLowercase), text.contains(where: \.isUppercase),
                       text.contains(where: \.isNumber), other.isEmpty == false].filter { $0 }.count
        guard classes >= 2 || digits.count >= 4 else { return false }
        return shannon(text) >= 3.4
    }

    private static func shannon(_ text: String) -> Double {
        guard !text.isEmpty else { return 0 }
        var counts: [Character: Int] = [:]
        for ch in text { counts[ch, default: 0] += 1 }
        let n = Double(text.count)
        return counts.values.reduce(0) { sum, count in
            let p = Double(count) / n
            return sum - p * log2(p)
        }
    }

    private static func looksLikeToken(_ text: String) -> Bool {
        if text.count >= 16, isHighEntropy(text) || text.count >= 20 { return true }
        if text.count >= 12, text.contains(where: \.isNumber), text.contains(where: \.isLetter) { return true }
        return false
    }

    private static func luhn(_ digits: [Int]) -> Bool {
        var sum = 0
        for (i, digit) in digits.reversed().enumerated() {
            var d = digit
            if i % 2 == 1 {
                d *= 2
                if d > 9 { d -= 9 }
            }
            sum += d
        }
        return sum % 10 == 0
    }

    /// OCR swaps O/0 and l/1/I. Treat those as digits when reading a card or similar.
    private static func ocrDigit(_ ch: Character) -> Int? {
        switch ch {
        case "0", "O", "o", "D": 0
        case "1", "l", "I", "|": 1
        case "2": 2
        case "3": 3
        case "4": 4
        case "5", "S", "s": 5
        case "6": 6
        case "7": 7
        case "8", "B": 8
        case "9", "g": 9
        default: nil
        }
    }

    // MARK: Regex helpers

    private static func hits(
        _ regex: NSRegularExpression, in ns: NSString, kind: Kind, keep: (String) -> Bool = { _ in true }
    ) -> [Match] {
        var found: [Match] = []
        regex.enumerateMatches(in: ns as String, range: NSRange(location: 0, length: ns.length)) { result, _, _ in
            guard let result else { return }
            let range = result.range
            guard range.length > 0, keep(ns.substring(with: range)) else { return }
            found.append(Match(range: range, kind: kind))
        }
        return found
    }

    /// Overlapping matches become one that covers them all, so no end of a secret is left showing.
    private static func uniqued(_ matches: [Match]) -> [Match] {
        var kept: [Match] = []
        for match in matches.sorted(by: { $0.range.location < $1.range.location }) {
            guard let last = kept.last, NSIntersectionRange(last.range, match.range).length > 0 else {
                kept.append(match)
                continue
            }
            let kind = match.range.length > last.range.length ? match.kind : last.kind
            kept[kept.count - 1] = Match(range: NSUnionRange(last.range, match.range), kind: kind)
        }
        return kept
    }

    private static func rx(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    // OCR: optional spaces, O/0 and l/1 in the right places.
    private static let email = rx(
        #"[A-Z0-9._%+\-]+ ?@ ?[A-Z0-9.\-]+ ?\. ?[A-Z]{2,}"#,
        [.caseInsensitive]
    )
    private static let date = rx(#"^\d{4}-\d{2}-\d{2}"#)
    private static let phone = rx(
        #"(?:\+|00)?[\dOIl][\dOIl\s().\-]{8,18}[\dOIl]"#
    )
    private static let ipv4 = rx(
        #"\b(?:\d{1,3}|[OIl]{1,3})\.(?:\d{1,3}|[OIl]{1,3})\.(?:\d{1,3}|[OIl]{1,3})\.(?:\d{1,3}|[OIl]{1,3})\b"#
    )
    private static let ipv6 = rx(
        #"(?<![A-Z0-9:])[A-F0-9OIl]{0,4}(?::[A-F0-9OIl]{0,4}){2,8}(?![A-Z0-9:])"#,
        [.caseInsensitive]
    )
    private static let card = rx(
        #"\b(?:\d[ \-OIl]?){12,18}\d\b"#
    )
    private static let jwt = rx(
        #"\bey[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\b"#
    )
    private static let privateKey = rx(
        #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#
    )
    // Provider prefixes, tolerant of O/0 and l/1 in the prefix itself.
    private static let provider = rx(
        #"""
        \b(?:
        A[K][I1l]A[0-9A-Z]{16}|
        A[S5][I1l]A[0-9A-Z]{16}|
        gh[pousr]_[A-Za-z0-9]{20,}|
        github_pat_[A-Za-z0-9_]{20,}|
        sk-[A-Za-z0-9_\-]{20,}|
        sk-ant-[A-Za-z0-9_\-]{20,}|
        xox[baprs]-[A-Za-z0-9\-]{10,}|
        [sr]k_live_[A-Za-z0-9]{10,}|
        [sr]k_test_[A-Za-z0-9]{10,}|
        AIza[0-9A-Za-z_\-]{20,}|
        npm_[A-Za-z0-9]{20,}|
        ya29\.[A-Za-z0-9_\-]{20,}|
        AKIA[0-9A-Z]{16}
        )\b
        """#,
        [.allowCommentsAndWhitespace]
    )
    private static let bearer = rx(
        #"\bBearer\s+([A-Za-z0-9._\-+/=]{8,})"#,
        [.caseInsensitive]
    )
    private static let urlUser = rx(
        #"[a-z][a-z0-9+.\-]*://([^/\s:@]+:[^/\s:@]+)@"#,
        [.caseInsensitive]
    )
    private static let urlQuery = rx(
        #"[?&](access_token|api[_-]?key|auth|token|secret|password|passwd|key|sig|signature)=([^&\s]+)"#,
        [.caseInsensitive]
    )
    /// The word can sit inside a longer name, as in DB_PASSWORD and AWS_SECRET_ACCESS_KEY.
    private static let assignment = rx(
        #"(?i)([a-z0-9_.\-]*(?:password|passwd|passphrase|pwd|secret|api[_-]?key|access[_-]?key|private[_-]?key|token|credential)[a-z0-9_\-]*)["']?\s*[:=]\s*(?:"([^"]+)"|'([^']+)'|([^\s,;"']+))"#
    )
    private static let entropy = rx(
        #"[A-Za-z0-9_\-+/]{24,}"#
    )
    private static let uuid = rx(
        #"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$"#
    )
    private static let sha = rx(
        #"^[0-9A-Fa-f]{7,40}$"#
    )
}

private extension NSRegularExpression {
    func matches(_ text: String) -> Bool {
        firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }
}
