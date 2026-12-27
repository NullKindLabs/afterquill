import Foundation

struct HistoryDayGroup: Equatable, Identifiable {
    let day: Date
    let entries: [HistoryEntry]

    var id: Date { day }
}

/// Accepts revisioned history snapshots in order. A slower background append snapshot that
/// arrives after a newer clear/delete/retention snapshot is ignored rather than reviving old UI.
struct HistoryRevisionGate: Equatable, Sendable {
    private(set) var lastApplied: UInt64 = 0

    mutating func accept(revision: UInt64) -> Bool {
        guard revision >= lastApplied else { return false }
        lastApplied = revision
        return true
    }

    mutating func reset() {
        lastApplied = 0
    }
}

/// Pure search and date-grouping helpers for the dedicated History destination.
enum HistoryQuery {
    static func filter(_ entries: [HistoryEntry], search: String) -> [HistoryEntry] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return entries }
        let queryBytes = Array(query.utf8)
        guard queryBytes.allSatisfy(isPrintableASCII) else {
            return entries.filter { entry in
                entry.text.lowercased().contains(query)
                    || (entry.appName ?? "").lowercased().contains(query)
            }
        }
        // Only U+212A (Kelvin sign, -> 'k') and U+0130 (İ -> "i\u{0307}", blocked by its
        // combining mark) lowercase from non-ASCII to any ASCII byte.
        let needleContainsK = queryBytes.contains(0x6B)
        return queryBytes.withUnsafeBufferPointer { needle in
            entries.filter { entry in
                if containsASCII(entry.text, needle: needle, needleContainsK: needleContainsK, query: query) {
                    return true
                }
                if let appName = entry.appName,
                   containsASCII(appName, needle: needle, needleContainsK: needleContainsK, query: query) {
                    return true
                }
                return false
            }
        }
    }

    /// Exact-equivalent fast path for printable ASCII lowercased queries (0x20...0x7E).
    /// Matches touching a non-printable/non-ASCII boundary byte, or misses when the query
    /// contains 'k' and U+212A (UTF-8 E2 84 AA) is present, fall back to
    /// `String.lowercased().contains(_:)` for identical Unicode grapheme-cluster semantics.
    private static func containsASCII(
        _ text: String,
        needle: UnsafeBufferPointer<UInt8>,
        needleContainsK: Bool,
        query: String
    ) -> Bool {
        let qLen = needle.count
        guard qLen > 0, let first = needle.first else { return true }
        var copy = text
        let result: Bool? = copy.withUTF8 { buf in
            let n = buf.count
            guard qLen <= n, let base = buf.baseAddress, let nBase = needle.baseAddress else {
                return false
            }
            let last = n - qLen
            var i = 0
            while i <= last {
                var b = base[i]
                if b >= 0x41 && b <= 0x5A { b &+= 32 }
                if b == first {
                    var j = 1
                    while j < qLen {
                        var bj = base[i + j]
                        if bj >= 0x41 && bj <= 0x5A { bj &+= 32 }
                        if bj != nBase[j] { break }
                        j &+= 1
                    }
                    if j == qLen {
                        let leftSafe = i == 0 || isPrintableASCII(base[i - 1])
                        let rightSafe = i + qLen == n || isPrintableASCII(base[i + qLen])
                        return (leftSafe && rightSafe) ? true : nil
                    }
                }
                i &+= 1
            }
            if needleContainsK && n >= qLen + 2 {
                // U+212A (Kelvin sign, UTF-8 E2 84 AA) lowercases to 'k'.
                var k = 0
                let kLast = n - 3
                while k <= kLast {
                    if base[k] == 0xE2 && base[k + 1] == 0x84 && base[k + 2] == 0xAA {
                        return nil
                    }
                    k &+= 1
                }
            }
            return false
        }
        return result ?? text.lowercased().contains(query)
    }

    @inline(__always)
    private static func isPrintableASCII(_ b: UInt8) -> Bool {
        b >= 0x20 && b <= 0x7E
    }

    /// Newest first, grouped by local calendar day; entries within a day are newest first.
    static func groupedByDay(
        _ entries: [HistoryEntry],
        calendar: Calendar = .current
    ) -> [HistoryDayGroup] {
        let sorted = entries.sorted { lhs, rhs in
            if lhs.createdAtUnix != rhs.createdAtUnix { return lhs.createdAtUnix > rhs.createdAtUnix }
            return lhs.id > rhs.id
        }
        var order: [Date] = []
        var bucketEntries: [[HistoryEntry]] = []
        var bucketIndex: [Date: Int] = [:]
        // Reuse the current calendar day's [start, end) interval across consecutive entries;
        // Calendar computes both bounds so DST 23h/25h days remain exact.
        var currentBucket = -1
        var currentStart: TimeInterval = 0
        var currentEnd: TimeInterval = 0
        let maxExactTimestamp: UInt64 = 1 << 52

        for entry in sorted {
            let ts = entry.createdAtUnix
            let t = TimeInterval(ts)
            if currentBucket >= 0 && ts < maxExactTimestamp && t >= currentStart && t < currentEnd {
                bucketEntries[currentBucket].append(entry)
                continue
            }
            let day = calendar.startOfDay(for: Date(timeIntervalSince1970: t))
            if let idx = bucketIndex[day] {
                bucketEntries[idx].append(entry)
                currentBucket = idx
            } else {
                let idx = order.count
                order.append(day)
                bucketEntries.append([entry])
                bucketIndex[day] = idx
                currentBucket = idx
            }
            if ts < maxExactTimestamp,
               let nextDay = calendar.date(byAdding: .day, value: 1, to: day) {
                let start = day.timeIntervalSince1970
                let end = calendar.startOfDay(for: nextDay).timeIntervalSince1970
                if end > start {
                    currentStart = start
                    currentEnd = end
                } else {
                    currentBucket = -1
                }
            } else {
                currentBucket = -1
            }
        }
        return zip(order, bucketEntries).map { HistoryDayGroup(day: $0, entries: $1) }
    }

    static func dayTitle(_ day: Date, calendar: Calendar = .current, now: Date = Date()) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(day, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        return day.formatted(date: .long, time: .omitted)
    }
}
