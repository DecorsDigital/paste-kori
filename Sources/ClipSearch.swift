import Foundation

struct ClipSearch {
    let words: [String]
    let tags: [String]
    let favorites: Bool
    let day: DateInterval?
    let startMinute: Int?
    let endMinute: Int?
    let wholeHour: Bool

    private static let clock = #"(\p{Nd}{1,2})(?::(\p{Nd}{2}))?\s*([ap]\.?\s*m\.?|এ\s*এম|পি\s*এম)?"#
    private static let time = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}:])"# + clock + #"(?![\p{L}\p{N}:])"#,
        options: .caseInsensitive)
    private static let range = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}:])"# + clock
        + #"\s*[-–—]\s*"# + clock + #"(?![\p{L}\p{N}:])"#, options: .caseInsensitive)
    private static let date = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])(?:today|yesterday|আজ|গতকাল|\d{4}-\d{2}-\d{2})(?![\p{L}\p{N}])"#,
        options: .caseInsensitive)
    private static let filters = try! NSRegularExpression(
        pattern: #"(?<!\S)(?:tag:(?:"([^"]+)"|(\S+))|(is:favorite|is:pinned))(?!\S)"#,
        options: .caseInsensitive)

    init(_ query: String, now: Date = .now, calendar: Calendar = .current) {
        var remaining = query
        var tags: [String] = []
        var favorites = false
        for match in Self.matches(Self.filters, in: query).reversed() {
            guard let range = Range(match.range, in: remaining) else { continue }
            if let tag = Self.part(match, 1, in: remaining) ?? Self.part(match, 2, in: remaining) {
                tags.append(Self.tagKey(tag))
            } else {
                favorites = true
            }
            remaining.replaceSubrange(range, with: " ")
        }
        self.tags = tags
        self.favorites = favorites

        var day: DateInterval?
        for match in Self.matches(Self.date, in: remaining) {
            guard let range = Range(match.range, in: remaining),
                  let date = Self.day(String(remaining[range]), now: now, calendar: calendar),
                  let interval = calendar.dateInterval(of: .day, for: date) else { continue }
            day = interval
            remaining.replaceSubrange(range, with: " ")
            break
        }
        self.day = day

        var start: Int?
        var end: Int?
        for match in Self.matches(Self.range, in: remaining) {
            guard let range = Range(match.range, in: remaining),
                  let first = Self.minute(match, at: 1, in: remaining),
                  let last = Self.minute(match, at: 4, in: remaining), first != last else { continue }
            start = first
            end = last
            remaining.replaceSubrange(range, with: " ")
            break
        }
        var hourOnly = false
        if start == nil {
            for match in Self.matches(Self.time, in: remaining) {
                guard let range = Range(match.range, in: remaining),
                      let minute = Self.minute(match, at: 1, in: remaining) else { continue }
                start = minute
                hourOnly = match.range(at: 2).location == NSNotFound
                remaining.replaceSubrange(range, with: " ")
                break
            }
        }
        startMinute = start
        endMinute = end
        wholeHour = hourOnly
        words = remaining.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    static func tagKey(_ tag: String) -> String {
        tag.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func matches(_ regex: NSRegularExpression, in input: String) -> [NSTextCheckingResult] {
        regex.matches(in: input, range: NSRange(input.startIndex..., in: input))
    }

    private static func part(_ match: NSTextCheckingResult, _ index: Int, in input: String) -> String? {
        Range(match.range(at: index), in: input).map { String(input[$0]) }
    }

    private static func number(_ input: String) -> Int? {
        Int(input.compactMap(\.wholeNumberValue).map(String.init).joined())
    }

    private static func minute(_ match: NSTextCheckingResult, at index: Int, in input: String) -> Int? {
        guard let hours = part(match, index, in: input), var hour = number(hours), hour < 24 else { return nil }
        let minuteText = part(match, index + 1, in: input)
        let period = part(match, index + 2, in: input)?.lowercased()
        let minute = minuteText.flatMap(number) ?? 0
        guard minute < 60, minuteText != nil || period != nil else { return nil }
        if let period {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (period.hasPrefix("p") || period.hasPrefix("পি") ? 12 : 0)
        }
        return hour * 60 + minute
    }

    private static func day(_ token: String, now: Date, calendar: Calendar) -> Date? {
        switch token.lowercased() {
        case "today", "আজ": return now
        case "yesterday", "গতকাল": return calendar.date(byAdding: .day, value: -1, to: now)
        default:
            let parts = token.split(separator: "-").compactMap { number(String($0)) }
            guard parts.count == 3 else { return nil }
            let components = DateComponents(year: parts[0], month: parts[1], day: parts[2])
            guard components.isValidDate(in: calendar) else { return nil }
            return calendar.date(from: components)
        }
    }
}
