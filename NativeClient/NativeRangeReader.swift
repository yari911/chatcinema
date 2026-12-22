// Own native file adapter. No login, download or network call occurs on construction.
import Foundation

enum NativeMediaFailure: Error { case invalidRange, unavailable, malformedReply, queueFull }

enum NativeFileDiagnostic {
    // Exact official constants only. Never retain raw server errors or paths.
    static func reason(_ text: String) -> Int {
        switch text {
        case "File identifier is invalid": return 1
        case "File not found": return 2
        case "There is not enough downloaded bytes in the file to read": return 3
        case "File is not inside the cache": return 4
        case "Failed to read the file": return 5
        case "File download has failed or was canceled": return 6
        default: return 0
        }
    }
}

private actor NativeReadGate {
    private var busy = false
    private var waiting: [(UUID, CheckedContinuation<Void, Error>)] = []
    func run(_ operation: @escaping @Sendable () async throws -> Data) async throws -> Data {
        let id = UUID()
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { c.resume(throwing: CancellationError()) }
                else if !busy { busy = true; c.resume() }
                else if waiting.count >= 16 { c.resume(throwing: NativeMediaFailure.queueFull) }
                else { waiting.append((id, c)) }
            }
        }, onCancel: { Task { await self.cancel(id) } })
        defer { release() }
        try Task.checkCancellation()
        return try await operation()
    }
    private func cancel(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.0 == id }) else { return }
        waiting.remove(at: index).1.resume(throwing: CancellationError())
    }
    private func release() {
        if waiting.isEmpty { busy = false }
        else { waiting.removeFirst().1.resume() }
    }
}

final class NativeRangeReader: @unchecked Sendable {
    let item: NativeVideoItem
    private let transport: TDJSONTransport
    private let downloadPriority: Int
    private let gate = NativeReadGate()
    static let maximumChunk = 1_048_576
    private struct VerifiedRange {
        let offset: Int64
        let bytes: Data
    }
    // Access only while holding gate. Two verified chunks retain at most 2 MiB;
    // no disk metadata, prefetch, or state shared with another playback reader.
    private var verifiedRanges: [VerifiedRange] = []
    init(item: NativeVideoItem, transport: TDJSONTransport, downloadPriority: Int = 32) {
        self.item = item; self.transport = transport
        self.downloadPriority = min(32, max(1, downloadPriority))
    }

    // Serial downloads are essential: TDLib cancels a synchronous download when
    // another request changes its offset/limit. Never use limit=0 (whole file).
    func read(offset: Int64, count: Int) async throws -> Data {
        guard offset >= 0, offset < item.byteCount, count > 0,
              count <= Self.maximumChunk, Int64(count) <= item.byteCount-offset,
              item.byteCount <= 9_007_199_254_740_991 else { throw NativeMediaFailure.invalidRange }
        return try await gate.run { [self] in
            try Task.checkCancellation()
            if let bytes = verifiedBytes(offset: offset, count: count) {
                try Task.checkCancellation()
                return bytes
            }
            // downloadFile validates the physical cache location even when stored
            // downloaded-prefix metadata says this window is already cached.
            // Keep a positive bound: TDLib reuses valid cached bytes itself.
            let downloaded = try await fileRequest([
                "@type": "downloadFile", "file_id": item.fileID,
                "priority": downloadPriority, "offset": offset, "limit": count, "synchronous": true
            ], stage: 2)
            guard downloaded["@type"] as? String == "file",
                  (downloaded["id"] as? NSNumber)?.int32Value == item.fileID else {
                throw NativeMediaFailure.malformedReply
            }
            try Task.checkCancellation()
            let prefix = try await downloadedPrefix(offset: offset)
            guard prefix >= Int64(count) else { throw NativeMediaFailure.unavailable }
            let response = try await fileRequest([
                "@type": "readFilePart", "file_id": item.fileID, "offset": offset, "count": count
            ], stage: 3)
            guard response["@type"] as? String == "data", let raw = response["data"] as? String,
                  let bytes = Data(base64Encoded: raw), bytes.count == count else {
                throw NativeMediaFailure.malformedReply
            }
            try Task.checkCancellation()
            rememberVerified(offset: offset, bytes: bytes)
            return bytes
        }
    }
    private func verifiedBytes(offset: Int64, count: Int) -> Data? {
        guard let index = verifiedRanges.firstIndex(where: {
            offset >= $0.offset && offset + Int64(count) <= $0.offset + Int64($0.bytes.count)
        }) else { return nil }
        let entry = verifiedRanges.remove(at: index)
        verifiedRanges.insert(entry, at: 0)
        let lower = Int(offset - entry.offset)
        if lower == 0, count == entry.bytes.count { return entry.bytes }
        return entry.bytes.subdata(in: lower..<(lower + count))
    }
    private func rememberVerified(offset: Int64, bytes: Data) {
        // A larger validated read replaces smaller entries it fully contains.
        verifiedRanges.removeAll {
            $0.offset >= offset && $0.offset + Int64($0.bytes.count) <= offset + Int64(bytes.count)
        }
        verifiedRanges.insert(VerifiedRange(offset: offset, bytes: bytes), at: 0)
        if verifiedRanges.count > 2 { verifiedRanges.removeLast(verifiedRanges.count - 2) }
    }
    private func fileRequest(_ object: [String: Any], stage: Int) async throws -> [String: Any] {
        do { return try await transport.request(object) }
        catch is CancellationError { throw CancellationError() }
        catch {
            let e = error as NSError
            throw NSError(domain: e.domain, code: e.code,
                          userInfo: ["file_stage": stage, "file_reason": e.userInfo["file_reason"] as? Int ?? 0])
        }
    }
    private func downloadedPrefix(offset: Int64) async throws -> Int64 {
        let response = try await fileRequest([
            "@type": "getFileDownloadedPrefixSize", "file_id": item.fileID, "offset": offset
        ], stage: 1)
        guard response["@type"] as? String == "fileDownloadedPrefixSize",
              let size = (response["size"] as? NSNumber)?.int64Value, size >= 0 else {
            throw NativeMediaFailure.malformedReply
        }
        return size
    }
}
