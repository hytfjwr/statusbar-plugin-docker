import Darwin
import Foundation

/// A blocking HTTP/1.1 GET over a unix domain socket.
enum UnixSocketHTTP {
    enum Failure: LocalizedError, Equatable {
        case pathTooLong
        case system(call: String, errno: Int32)
        case timedOut
        case status(Int)
        case malformedResponse

        var errorDescription: String? { "UnixSocketHTTP: \(self)" }
    }

    /// Returns the body of a 200 response. `timeout` bounds the whole exchange, not each read.
    static func get(_ path: String, socketPath: String, timeout: TimeInterval) throws -> Data {
        let deadline = DispatchTime.now() + timeout
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw Failure.system(call: "socket", errno: errno)
        }
        defer { close(descriptor) }

        try connectSocket(descriptor, to: socketPath, deadline: deadline)
        // HTTP/1.0 is no shortcut: OrbStack's proxy answers it with chunked 1.1 and keeps the connection open.
        let request = "GET \(path) HTTP/1.1\r\nHost: docker\r\nConnection: close\r\n\r\n"
        try writeAll(Array(request.utf8), to: descriptor, deadline: deadline)
        return try parseBody(readToEnd(descriptor, deadline: deadline))
    }

    static func parseBody(_ response: Data) throws -> Data {
        guard let headerEnd = response.range(of: Data("\r\n\r\n".utf8)) else {
            throw Failure.malformedResponse
        }
        let head = String(decoding: response[response.startIndex..<headerEnd.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")

        let statusLine = lines[0].split(separator: " ")
        guard statusLine.count >= 2, statusLine[0].hasPrefix("HTTP/"), let status = Int(statusLine[1]) else {
            throw Failure.malformedResponse
        }
        guard status == 200 else {
            throw Failure.status(status)
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                continue
            }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
        }

        let body = response[headerEnd.upperBound...]
        if headers["transfer-encoding"]?.hasSuffix("chunked") == true {
            return try decodeChunked(body)
        }
        if let value = headers["content-length"] {
            guard let length = Int(value), length >= 0, length <= body.count else {
                throw Failure.malformedResponse
            }
            return Data(body.prefix(length))
        }
        return Data(body)
    }

    private static func decodeChunked(_ body: Data) throws -> Data {
        let lineBreak = Data("\r\n".utf8)
        var decoded = Data()
        var index = body.startIndex
        while true {
            guard let lineEnd = body.range(of: lineBreak, in: index..<body.endIndex) else {
                throw Failure.malformedResponse
            }
            let sizeField = body[index..<lineEnd.lowerBound].prefix { $0 != UInt8(ascii: ";") }
            let sizeText = String(decoding: sizeField, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            guard let size = Int(sizeText, radix: 16), size >= 0 else {
                throw Failure.malformedResponse
            }
            index = lineEnd.upperBound
            if size == 0 {
                return decoded
            }
            // Subtract from what is left instead of adding to `size`, which could overflow.
            guard size <= body.endIndex - index - lineBreak.count else {
                throw Failure.malformedResponse
            }
            decoded.append(body[index..<index + size])
            index += size
            guard body[index..<index + lineBreak.count] == lineBreak else {
                throw Failure.malformedResponse
            }
            index += lineBreak.count
        }
    }

    private static func connectSocket(_ descriptor: Int32, to path: String, deadline: DispatchTime) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        // One byte stays zero to terminate the path.
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw Failure.pathTooLong
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }

        // Without this, writing to a closed peer raises SIGPIPE and kills the host app.
        var enabled: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw Failure.system(call: "setsockopt", errno: errno)
        }
        // Non-blocking, so that only poll waits and it can honor the deadline.
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else {
            throw Failure.system(call: "fcntl", errno: errno)
        }

        let status = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard status != 0 else {
            return
        }
        // An interrupted connect carries on in the background, like a pending one.
        guard errno == EINPROGRESS || errno == EINTR else {
            throw Failure.system(call: "connect", errno: errno)
        }
        try wait(descriptor, for: POLLOUT, deadline: deadline)
        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &length) == 0 else {
            throw Failure.system(call: "getsockopt", errno: errno)
        }
        guard error == 0 else {
            throw Failure.system(call: "connect", errno: error)
        }
    }

    private static func writeAll(_ bytes: [UInt8], to descriptor: Int32, deadline: DispatchTime) throws {
        var sent = 0
        while sent < bytes.count {
            try wait(descriptor, for: POLLOUT, deadline: deadline)
            let count = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress! + sent, $0.count - sent) }
            if count >= 0 {
                sent += count
            } else if errno != EINTR, errno != EAGAIN {
                throw Failure.system(call: "write", errno: errno)
            }
        }
    }

    private static func readToEnd(_ descriptor: Int32, deadline: DispatchTime) throws -> Data {
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            try wait(descriptor, for: POLLIN, deadline: deadline)
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                response.append(contentsOf: buffer[..<count])
            } else if count == 0 {
                return response
            } else if errno != EINTR, errno != EAGAIN {
                throw Failure.system(call: "read", errno: errno)
            }
        }
    }

    private static func wait(_ descriptor: Int32, for events: Int32, deadline: DispatchTime) throws {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline.uptimeNanoseconds else {
                throw Failure.timedOut
            }
            let milliseconds = (deadline.uptimeNanoseconds - now) / 1_000_000 + 1
            var request = pollfd(fd: descriptor, events: Int16(events), revents: 0)
            let ready = poll(&request, 1, Int32(clamping: milliseconds))
            if ready > 0 {
                return
            }
            if ready < 0, errno != EINTR {
                throw Failure.system(call: "poll", errno: errno)
            }
        }
    }
}
