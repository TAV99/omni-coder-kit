import Darwin
import Foundation

public enum IPCError: Error, Equatable, Sendable {
    case unsafeHome, invalidRequest, invalidResponse, invalidCursor, cliOnly
    case incompatibleProtocol(Int)
    case unsupported(String)
    /// The connection cannot accept a worker policy as reviewed. The text says why, in Vietnamese.
    case workerPolicy(String)
    case transport(Int32)
    case remote(code: Int, message: String)
}

enum RPC {
    static let requestLimit = 256 * 1024
    static let responseLimit = 4 * 1024 * 1024

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    private struct Request<P: Encodable>: Encodable {
        let jsonrpc = "2.0"
        let id, method: String
        let params: P
    }

    private struct Response<R: Decodable>: Decodable {
        struct Failure: Decodable { let code: Int; let message: String }
        let jsonrpc, id: String
        let result: R?
        let error: Failure?
    }

    static func decode<R: Decodable>(_ frame: Data, id: String) throws -> R {
        guard frame.count <= responseLimit, frame.last == 10, !frame.dropLast().contains(10),
              let reply = try? decoder().decode(Response<R>.self, from: frame),
              reply.jsonrpc == "2.0", reply.id == id else { throw IPCError.invalidResponse }
        switch (reply.result, reply.error) {
        case (let result?, nil): return result
        case (nil, let error?): throw IPCError.remote(code: error.code, message: error.message)
        default: throw IPCError.invalidResponse
        }
    }

    static func call<P: Encodable & Sendable, R: Decodable & Sendable>(
        home: URL, method: String, params: P
    ) async throws -> R {
        try Task.checkCancellation()
        let id = UUID().uuidString
        // Socket reads and large graph decodes must stay off the main actor.
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    let encoder = JSONEncoder()
                    encoder.keyEncodingStrategy = .convertToSnakeCase
                    var data = try encoder.encode(Request(id: id, method: method, params: params))
                    data.append(10)
                    guard data.count <= requestLimit else { throw IPCError.invalidRequest }
                    let seconds = method == "v1.mcp_configure" ? 180 : (method == "v1.git_delivery" ? 150 : 30)
                    let reply = try exchange(home: home, data: data, timeoutSeconds: seconds)
                    return try decode(reply, id: id)
                })
            }
        }
    }

    private static func exchange(home: URL, data: Data, timeoutSeconds: Int) throws -> Data {
        var info = stat()
        guard home.isFileURL, lstat(home.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0 else { throw IPCError.unsafeHome }

        var address = sockaddr_un()
        let path = Array(home.appendingPathComponent("core.sock").path.utf8) + [0]
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw IPCError.invalidRequest }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IPCError.transport(errno) }
        defer { close(fd) }
        var yes: Int32 = 1
        var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0
        else { throw IPCError.transport(errno) }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw IPCError.transport(errno) }
        var uid = uid_t(), gid = gid_t()
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { throw IPCError.unsafeHome }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = send(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw IPCError.transport(errno) }
                offset += n
            }
        }
        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while reply.count < responseLimit {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw IPCError.transport(errno) }
            guard n > 0, reply.count + n <= responseLimit else { throw IPCError.invalidResponse }
            reply.append(contentsOf: buffer.prefix(n))
            if buffer.prefix(n).contains(10) { return reply }
        }
        throw IPCError.invalidResponse
    }
}

extension IPCError: LocalizedError {
    /// Core's fixed English replies that a person can meet from the desktop. Other replies stay verbatim.
    static let remoteText = [
        "Run is not active": "Run này không còn chạy, nên không thể tạm dừng, tiếp tục hay hủy.",
    ]

    public var errorDescription: String? {
        switch self {
        case .unsafeHome: "Thư mục Core không an toàn hoặc chưa tồn tại. Kiểm tra OMNI_NATIVE_HOME và chạy omni-core up."
        case .invalidRequest: "Kiểm tra cấu hình project, preset, chế độ chạy và trạng thái run."
        case .invalidResponse, .invalidCursor: "Dữ liệu trả về từ Core không hợp lệ."
        case .cliOnly: "Ứng dụng chỉ dùng CLI."
        case .incompatibleProtocol, .unsupported: "Phiên bản Core chưa hỗ trợ thao tác này."
        case .transport(let code): "Không kết nối được Core (\(code)). Kiểm tra omni-core health."
        case .remote(_, let message): Self.remoteText[message] ?? message
        case .workerPolicy(let reason): reason
        }
    }
}
