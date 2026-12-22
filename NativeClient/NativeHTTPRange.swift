import Foundation

struct NativeHTTPRange: Equatable {
    let offset: Int64
    let count: Int64
    let partial: Bool
    static func parse(size: Int64, method: String, header: String?) throws -> Self {
        guard size > 0, size <= 9_007_199_254_740_991, ["GET", "HEAD"].contains(method) else {
            throw NativeMediaFailure.invalidRange
        }
        guard method == "GET", let header else { return Self(offset: 0, count: size, partial: false) }
        guard header.hasPrefix("bytes="), !header.contains(",") else { throw NativeMediaFailure.invalidRange }
        let parts = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw NativeMediaFailure.invalidRange }
        if parts[0].isEmpty {
            guard let suffix = Int64(parts[1]), suffix > 0 else { throw NativeMediaFailure.invalidRange }
            let count = min(size, suffix)
            return Self(offset: size-count, count: count, partial: true)
        }
        guard let start = Int64(parts[0]), start >= 0, start < size else { throw NativeMediaFailure.invalidRange }
        if parts[1].isEmpty { return Self(offset: start, count: size-start, partial: true) }
        guard let last = Int64(parts[1]), last >= start else { throw NativeMediaFailure.invalidRange }
        let end = min(last, size-1)
        return Self(offset: start, count: end-start+1, partial: true)
    }
}
