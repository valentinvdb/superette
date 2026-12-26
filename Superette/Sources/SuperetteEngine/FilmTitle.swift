import Foundation

/// What a scan's file name says about the film, for people: "1989-04-12_-_Summer_fair_pt2"
/// is "Summer fair · Part 2", filmed on 12 Apr 1989. The file keeps its name.
public struct FilmTitle: Equatable, Sendable {
    public var title: String
    public var year: Int?
    public var month: Int?
    public var day: Int?

    public init(fileName name: String) {
        var rest = Substring(name)
        if let y = Organiser.year(startOf: name) {
            year = y
            rest = rest.dropFirst(4)
            // "-04", then "-12", when they are a month and a day
            if let m = Self.number(after: "-", in: rest, 1 ... 12) {
                month = m
                rest = rest.dropFirst(3)
                if let d = Self.number(after: "-", in: rest, 1 ... 31) {
                    day = d
                    rest = rest.dropFirst(3)
                }
            }
        }
        var t = rest.replacingOccurrences(of: "_", with: " ")
        t = t.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: " -"))
        if let r = t.range(of: #"[ ,-]+(pt|part)\.? ?(\d+)$"#, options: [.regularExpression, .caseInsensitive]) {
            let n = t[r].filter(\.isNumber)
            t = "\(t[..<r.lowerBound]) · Part \(n)"
        }
        if let c = t.first, c.isLowercase { t = c.uppercased() + t.dropFirst() }
        title = t
        if t.isEmpty { title = date ?? name }
    }

    /// The part a file name says it is: "1986-06_Garden_pt2" is part 2 of "1986-06_Garden".
    /// The film's other parts have the same `base` (but for its case).
    public static func part(of name: String) -> (base: String, number: Int)? {
        guard let r = name.range(of: #"[ _,-]+(pt|part)\.?[ _]?\d+$"#, options: [.regularExpression, .caseInsensitive]),
              r.lowerBound > name.startIndex, let n = Int(name[r].filter(\.isNumber)) else { return nil }
        return (String(name[..<r.lowerBound]), n)
    }

    /// Two digits after `sign`, not followed by another digit.
    private static func number(after sign: Character, in s: Substring, _ range: ClosedRange<Int>) -> Int? {
        guard s.first == sign else { return nil }
        let digits = s.dropFirst().prefix { $0.isASCII && $0.isNumber }
        guard digits.count == 2, let n = Int(digits), range.contains(n) else { return nil }
        return n
    }

    /// "12 Apr 1989", "April 1989" or "1989": as much as the name says.
    public var date: String? {
        guard let year else { return nil }
        guard let month else { return String(year) }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        guard let day else { return "\(f.standaloneMonthSymbols[month - 1]) \(year)" }
        return "\(day) \(f.shortMonthSymbols[month - 1]) \(year)"
    }
}
