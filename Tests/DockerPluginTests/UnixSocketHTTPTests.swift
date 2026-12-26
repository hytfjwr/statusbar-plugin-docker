import Darwin
import Foundation
import Testing
@testable import DockerPlugin

struct UnixSocketHTTPParseBodyTests {
    @Test
    func contentLengthDropsTheExcess() throws {
        #expect(try body("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello, extra") == "hello")
    }

    @Test
    func chunksAreJoined() throws {
        let response = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n8\r\n, world!\r\n0\r\n\r\n"

        #expect(try body(response) == "hello, world!")
    }

    @Test
    func chunkExtensionsAreIgnored() throws {
        let response = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nA;name=value\r\n0123456789\r\n0;last\r\n\r\n"

        #expect(try body(response) == "0123456789")
    }

    @Test
    func headerNamesAndValuesAreCaseInsensitive() throws {
        #expect(try body("HTTP/1.1 200 OK\r\ntransfer-encoding: Chunked\r\n\r\n2\r\nhi\r\n0\r\n\r\n") == "hi")
        #expect(try body("HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nhi!") == "hi")
    }

    @Test
    func withoutLengthTheRestIsTheBody() throws {
        #expect(try body("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n[]\r\n") == "[]\r\n")
    }

    @Test(arguments: [
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhel",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhello\r\n0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n7fffffffffffffff\r\nhello\r\n0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nffffffffffffffffffff\r\nhello\r\n0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n-5\r\nhello\r\n0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhello",
        "HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\nhello",
        "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n",
        "",
    ])
    func brokenResponsesThrow(response: String) {
        #expect(throws: UnixSocketHTTP.Failure.malformedResponse) {
            try body(response)
        }
    }

    @Test
    func otherStatusThrows() {
        #expect(throws: UnixSocketHTTP.Failure.status(500)) {
            try body("HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n")
        }
    }

    private func body(_ response: String) throws -> String {
        String(decoding: try UnixSocketHTTP.parseBody(Data(response.utf8)), as: UTF8.self)
    }
}

struct UnixSocketHTTPGetTests {
    @Test
    func largeBodyArrivesWhole() throws {
        let payload = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 % 251) })
        let server = try UnixSocketServer()
        server.serve { connection in
            connection.send(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
            for start in stride(from: 0, to: payload.count, by: 32_768) {
                let chunk = payload[start..<min(start + 32_768, payload.count)]
                connection.send(Data("\(String(chunk.count, radix: 16))\r\n".utf8) + chunk + Data("\r\n".utf8))
            }
            connection.send(Data("0\r\n\r\n".utf8))
        }

        let body = try UnixSocketHTTP.get("/containers/json?all=1", socketPath: server.path, timeout: 5)

        #expect(body == payload)
    }

    @Test
    func requestAsksTheServerToClose() throws {
        let server = try UnixSocketServer()
        server.serve { connection in
            // Echo the request back as the body.
            connection.send(Data("HTTP/1.1 200 OK\r\n\r\n".utf8) + connection.request)
        }

        let body = try UnixSocketHTTP.get("/containers/json?all=1", socketPath: server.path, timeout: 5)

        #expect(
            String(decoding: body, as: UTF8.self)
                == "GET /containers/json?all=1 HTTP/1.1\r\nHost: docker\r\nConnection: close\r\n\r\n"
        )
    }

    @Test
    func socketNobodyListensOnThrows() throws {
        let server = try UnixSocketServer()
        server.stopListening()

        #expect(throws: UnixSocketHTTP.Failure.system(call: "connect", errno: ECONNREFUSED)) {
            try UnixSocketHTTP.get("/", socketPath: server.path, timeout: 1)
        }
    }

    @Test
    func missingSocketThrows() {
        #expect(throws: UnixSocketHTTP.Failure.system(call: "connect", errno: ENOENT)) {
            try UnixSocketHTTP.get("/", socketPath: "/nonexistent/docker.sock", timeout: 1)
        }
    }

    @Test
    func silentServerTimesOut() throws {
        // The connection waits in the backlog and nothing ever answers.
        let server = try UnixSocketServer()

        #expect(throws: UnixSocketHTTP.Failure.timedOut) {
            try UnixSocketHTTP.get("/", socketPath: server.path, timeout: 0.3)
        }
    }

    @Test
    func tricklingServerTimesOut() throws {
        let server = try UnixSocketServer()
        server.serve { connection in
            // Ends when the client hangs up, or after 5 seconds.
            for _ in 0..<100 where connection.send(Data("x".utf8)) {
                usleep(50_000)
            }
        }

        #expect(throws: UnixSocketHTTP.Failure.timedOut) {
            try UnixSocketHTTP.get("/", socketPath: server.path, timeout: 0.3)
        }
    }

    @Test
    func tooLongPathThrows() {
        #expect(throws: UnixSocketHTTP.Failure.pathTooLong) {
            try UnixSocketHTTP.get("/", socketPath: "/tmp/" + String(repeating: "a", count: 200), timeout: 1)
        }
    }
}

/// A listening unix socket in a temporary directory that answers at most one connection.
private final class UnixSocketServer: @unchecked Sendable {
    struct Connection {
        let descriptor: Int32
        let request: Data

        /// Returns false once the client is gone.
        @discardableResult
        func send(_ data: Data) -> Bool {
            data.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let count = write(descriptor, bytes.baseAddress! + sent, bytes.count - sent)
                    guard count > 0 else {
                        return false
                    }
                    sent += count
                }
                return true
            }
        }
    }

    let path: String
    private let directory: URL
    private var listener: Int32

    init() throws {
        // Short names: a socket path is limited to 104 bytes.
        directory = FileManager.default.temporaryDirectory.appending(path: "dp-\(UUID().uuidString.prefix(8))")
        path = directory.appending(path: "s").path
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        try #require(bytes.count < MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }

        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(listener >= 0)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
        try #require(listen(listener, 1) == 0)
    }

    deinit {
        stopListening()
        try? FileManager.default.removeItem(at: directory)
    }

    func stopListening() {
        if listener >= 0 {
            close(listener)
            listener = -1
        }
    }

    /// Accepts one connection on its own thread, reads the request and hands it to `respond`.
    func serve(_ respond: @escaping @Sendable (Connection) -> Void) {
        let listener = listener
        Thread.detachNewThread {
            let descriptor = accept(listener, nil, nil)
            guard descriptor >= 0 else {
                return
            }
            defer { close(descriptor) }
            var enabled: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))

            var request = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while request.range(of: Data("\r\n\r\n".utf8)) == nil {
                let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
                guard count > 0 else {
                    return
                }
                request.append(contentsOf: buffer[..<count])
            }
            respond(Connection(descriptor: descriptor, request: request))
        }
    }
}
