import Foundation

// One loader belongs to one authorized session/catalog. It writes no files itself;
// bounded downloads use the existing TDLib-managed cache through NativeRangeReader.
@MainActor final class NativeThumbnailLoader {
    private final class Job {
        let id = UUID()
        let key: NativeThumbnail
        let item: NativeVideoItem
        var waiters: [UUID: CheckedContinuation<Data?, Error>] = [:]
        init(key: NativeThumbnail, item: NativeVideoItem) { self.key = key; self.item = item }
    }
    private struct Cached {
        let key: NativeThumbnail
        // nil is a bounded negative-cache entry, not an invitation to retry.
        let bytes: Data?
    }
    private let transport: TDJSONTransport
    private var suspended = false
    private var jobs: [NativeThumbnail: Job] = [:]
    private var waiting: [NativeThumbnail] = []
    private var activeID: UUID?
    private var activeTask: Task<Void, Never>?
    private var cache: [Cached] = [] // Most recent first; <=32 entries and 4 MiB.
    private let maximumQueued = 12
    private let maximumCacheBytes = 4 * 1024 * 1024

    init(transport: TDJSONTransport) { self.transport = transport }

    func data(for item: NativeVideoItem) async throws -> Data? {
        try Task.checkCancellation()
        guard !suspended else { throw CancellationError() }
        guard let key = item.thumbnail, key.fileID > 0, key.fileID != item.fileID,
              key.byteCount > 0, key.byteCount <= 524_288,
              key.width > 0, key.height > 0, key.width <= 2048, key.height <= 2048 else { return nil }
        if let index = cache.firstIndex(where: { $0.key == key }) {
            let found = cache.remove(at: index); cache.insert(found, at: 0)
            guard let bytes = found.bytes else { throw NativeMediaFailure.unavailable }
            return bytes
        }
        let waiterID = UUID()
        let bytes = try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
                guard !Task.isCancelled, !suspended else {
                    continuation.resume(throwing: CancellationError()); return
                }
                if let job = jobs[key] {
                    guard job.waiters.count < 32 else {
                        continuation.resume(throwing: NativeMediaFailure.queueFull); return
                    }
                    job.waiters[waiterID] = continuation
                } else {
                    guard waiting.count < maximumQueued else {
                        continuation.resume(throwing: NativeMediaFailure.queueFull); return
                    }
                    let job = Job(key: key, item: item)
                    job.waiters[waiterID] = continuation
                    jobs[key] = job; waiting.append(key)
                }
                startNext()
            }
        }, onCancel: { [weak self] in
            Task { @MainActor in self?.cancel(waiterID, key: key) }
        })
        try Task.checkCancellation()
        return bytes
    }

    func suspend() {
        suspended = true
        activeTask?.cancel()
        let pending = jobs.values.flatMap { Array($0.waiters.values) }
        jobs.removeAll(); waiting.removeAll()
        for continuation in pending { continuation.resume(throwing: CancellationError()) }
        // Keep activeID/task until its cancellation completes: resume cannot
        // overlap a replacement download with the old TDLib request.
    }
    func resume() { suspended = false; startNext() }
    func clear() { suspend(); cache.removeAll() }
    // Called only by an explicit user refresh, never by automatic catalog events.
    func retryFailed() { cache.removeAll { $0.bytes == nil } }
    func discardCachedImage(for item: NativeVideoItem) {
        guard let thumbnail = item.thumbnail else { return }
        cache.removeAll { $0.key.fileID == thumbnail.fileID }
    }

    private func cancel(_ waiterID: UUID, key: NativeThumbnail) {
        guard let job = jobs[key], let continuation = job.waiters.removeValue(forKey: waiterID) else { return }
        continuation.resume(throwing: CancellationError())
        if job.waiters.isEmpty {
            jobs.removeValue(forKey: key); waiting.removeAll { $0 == key }
            if activeID == job.id { activeTask?.cancel() }
        }
    }
    private func startNext() {
        guard !suspended, activeTask == nil else { return }
        while !waiting.isEmpty {
            let key = waiting.removeFirst()
            guard let job = jobs[key], !job.waiters.isEmpty else { continue }
            activeID = job.id
            let transport = transport
            activeTask = Task { [weak self] in
                let result: Result<Data, Error>
                do {
                    try Task.checkCancellation()
                    let thumbnailItem = NativeVideoItem(chatID: job.item.chatID, messageID: job.item.messageID,
                        fileID: key.fileID, byteCount: key.byteCount, title: "thumbnail", mimeType: "image/jpeg")
                    let reader = NativeRangeReader(item: thumbnailItem, transport: transport, downloadPriority: 1)
                    let bytes = try await reader.read(offset: 0, count: Int(key.byteCount))
                    try Task.checkCancellation()
                    result = .success(bytes)
                } catch { result = .failure(error) }
                self?.finished(job, result: result)
            }
            return
        }
    }
    private func finished(_ job: Job, result: Result<Data, Error>) {
        guard activeID == job.id else { return }
        activeID = nil; activeTask = nil
        // suspend/clear or the last canceled waiter may already have removed it.
        guard jobs[job.key]?.id == job.id else { startNext(); return }
        jobs.removeValue(forKey: job.key)
        switch result {
        case .success(let bytes): remember(job.key, bytes: bytes)
        case .failure(let error):
            if !(error is CancellationError) { remember(job.key, bytes: nil) }
        }
        for continuation in job.waiters.values {
            switch result {
            case .success(let bytes): continuation.resume(returning: bytes)
            case .failure(let error): continuation.resume(throwing: error)
            }
        }
        job.waiters.removeAll()
        startNext()
    }
    private func remember(_ key: NativeThumbnail, bytes: Data?) {
        cache.removeAll { $0.key == key }; cache.insert(Cached(key: key, bytes: bytes), at: 0)
        var size = cache.reduce(0) { $0 + ($1.bytes?.count ?? 0) }
        while cache.count > 32 || size > maximumCacheBytes {
            size -= cache.removeLast().bytes?.count ?? 0
        }
    }
}
