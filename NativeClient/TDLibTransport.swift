// Own source; requires separately built target-native TDLib. Not yet compiled.
import Foundation
import CTDJSON

final class TDLibTransport: TDJSONTransport, @unchecked Sendable {
    private let client: UnsafeMutableRawPointer
    private let lock = NSLock()
    private let receiver = DispatchQueue(label: "local.prototype.telegram.receive")
    private var closing = false
    private var cacheMaintenance = false
    // Session-local ownership evidence. Swift cancellation/timeout only detaches
    // its waiter; TDLib may still finish that download, so never drop these IDs.
    private var sentDownloadFileIDs = Set<Int32>()
    private var pending: [String: CheckedContinuation<[String: Any], Error>] = [:]
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    private var destroyed = false
    private let update: @Sendable ([String: Any]) -> Void

    init(update: @escaping @Sendable ([String: Any]) -> Void) throws {
        guard let client = td_json_client_create() else { throw TelegramClientFailure.notReady }
        self.client = client; self.update = update
        // Turn off TDLib logs before initialization or any personal API call.
        "{\"@type\":\"setLogVerbosityLevel\",\"new_verbosity_level\":0}".withCString {
            _ = td_json_client_execute(client, $0)
        }
        receiver.async { [self] in receiveLoop() }
    }

    func request(_ object: [String: Any]) async throws -> [String: Any] {
        guard object["@extra"] == nil else { throw TelegramClientFailure.invalidConfiguration }
        let downloadID: Int32?
        if object["@type"] as? String == "downloadFile" {
            guard let value = object["file_id"] as? NSNumber,
                  value.doubleValue.isFinite, value.doubleValue >= 1,
                  value.doubleValue <= Double(Int32.max),
                  value.doubleValue == Double(value.int32Value) else {
                throw TelegramClientFailure.invalidConfiguration
            }
            downloadID = value.int32Value
        } else { downloadID = nil }
        let id = UUID().uuidString
        var command = object; command["@extra"] = id
        let bytes = try JSONSerialization.data(withJSONObject: command)
        guard let json = String(data: bytes, encoding: .utf8) else {
            throw TelegramClientFailure.invalidConfiguration
        }
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if closing || Task.isCancelled {
                    lock.unlock(); continuation.resume(throwing: CancellationError()); return
                }
                if let downloadID {
                    guard !cacheMaintenance else {
                        lock.unlock(); continuation.resume(throwing: CancellationError()); return
                    }
                    // Atomic with maintenance admission and the actual send below.
                    sentDownloadFileIDs.insert(downloadID)
                }
                pending[id] = continuation
                json.withCString { td_json_client_send(client, $0) }
                lock.unlock()
                // No automatic retry, including rate limits or slow authentication.
                DispatchQueue.global().asyncAfter(deadline: .now() + 15) { [weak self] in
                    self?.finish(id, result: .failure(TelegramClientFailure.notReady))
                }
            }
        }, onCancel: { [weak self] in
            self?.finish(id, result: .failure(CancellationError()))
        })
    }

    // The controller serializes maintenance operations. This pauses admission,
    // not TDLib itself; cancelDownloadFile/getFile/deleteFile remain available.
    func beginCacheMaintenance() -> [Int32] {
        lock.lock(); defer { lock.unlock() }
        cacheMaintenance = true
        return sentDownloadFileIDs.sorted()
    }

    func endCacheMaintenance() {
        lock.lock(); cacheMaintenance = false; lock.unlock()
    }

    private func finish(_ id: String, result: Result<[String: Any], Error>) {
        lock.lock(); let continuation = pending.removeValue(forKey: id); lock.unlock()
        continuation?.resume(with: result)
    }

    private func receiveLoop() {
        while true {
            lock.lock(); let shouldStop = closing; lock.unlock()
            if shouldStop { break }
            // Only this serial queue calls receive/destroy. Copy before next receive.
            guard let pointer = td_json_client_receive(client, 0.5) else { continue }
            let bytes = Data(String(cString: pointer).utf8)
            guard let reply = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else { continue }
            if let id = reply["@extra"] as? String {
                if reply["@type"] as? String == "error" {
                    // Never retain or return Telegram error messages containing inputs.
                    let code = (reply["code"] as? NSNumber)?.intValue ?? -1
                    let reason = NativeFileDiagnostic.reason(reply["message"] as? String ?? "")
                    finish(id, result: .failure(NSError(domain: "ChatCinema.Telegram", code: code, userInfo: ["file_reason": reason])))
                } else { finish(id, result: .success(reply)) }
            } else {
                lock.lock(); let stopped = closing; lock.unlock()
                if !stopped { update(reply) }
            }
        }
        td_json_client_destroy(client)
        lock.lock(); destroyed = true; let waiters = closeWaiters; closeWaiters.removeAll(); lock.unlock()
        for waiter in waiters { waiter.resume() }
    }

    func close() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if destroyed { lock.unlock(); continuation.resume(); return }
            closing = true; closeWaiters.append(continuation)
            let cancelled = Array(pending.values); pending.removeAll()
            lock.unlock()
            for task in cancelled { task.resume(throwing: CancellationError()) }
        }
    }
}
