import Foundation
import Network
final class NativeLoopbackCheck: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let request: Data
    private var completion: (@Sendable (Bool) -> Void)?
    private var buffer = Data()
    private var finished = false
    private(set) var failureCode = 0

    init(port: NWEndpoint.Port, path: String, queue: DispatchQueue) {
        self.queue = queue
        connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        request = Data("GET \(path) HTTP/1.1\r\nHost: localhost\r\nRange: bytes=0-31\r\nX-Probe-Self-Check: 1\r\nConnection: close\r\n\r\n".utf8)
    }

    func start(_ callback: @escaping @Sendable (Bool) -> Void) {
        completion = callback
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.finished else { return }
            switch state {
            case .ready:
                self.connection.send(content: self.request, completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    if error != nil { self.finish(false, code: 3) } else { self.receive() }
                })
            case .failed, .cancelled: self.finish(false, code: 2)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 15) { [weak self] in self?.finish(false, code: 1) }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, done, error in
            guard let self, !self.finished else { return }
            if let data { self.buffer.append(data) }
            guard self.buffer.count <= 8192 else { self.finish(false); return }
            let separator = Data("\r\n\r\n".utf8)
            if let range = self.buffer.range(of: separator),
               let header = String(data: self.buffer[..<range.lowerBound], encoding: .utf8),
               self.buffer.count - range.upperBound >= 32 {
                let valid = header.hasPrefix("HTTP/1.1 206 ") && header.contains("Content-Length: 32") && header.contains("Content-Range: bytes 0-31/")
                self.finish(valid, code: valid ? 0 : 4)
            } else if done || error != nil { self.finish(false, code: 5) }
            else { self.receive() }
        }
    }

    func cancel() { finish(false) }
    private func finish(_ passed: Bool, code: Int = 0) {
        guard !finished else { return }
        finished = true; failureCode = code
        let callback = completion; completion = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        callback?(passed)
    }
}
