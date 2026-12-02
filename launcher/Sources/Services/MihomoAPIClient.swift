import Darwin
import Foundation
import Yams

struct MihomoAPIClient {
    private enum Endpoint {
        case unixSocket(String)
        case tcp(host: String, port: Int)
    }

    private struct HTTPResponse {
        let status: Int
        let body: Data
    }

    private struct ProxiesResponse: Decodable {
        let proxies: [String: MihomoProxy]
    }

    private struct ProxyProvider: Decodable {
        let proxies: [MihomoProxy]
    }

    private struct ProvidersResponse: Decodable {
        let providers: [String: ProxyProvider]
    }

    private struct ConfigResponse: Decodable {
        let mixedPort: Int?
        let socksPort: Int?
        let httpPort: Int?

        enum CodingKeys: String, CodingKey {
            case mixedPort = "mixed-port"
            case socksPort = "socks-port"
            case httpPort = "port"
        }
    }

    private let endpoint: Endpoint
    private let secret: String?

    static func discover() throws -> MihomoAPIClient {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/io.github.clash-verge-rev.clash-verge-rev")
        var socketCandidates: [String] = [
            "/var/run/clash-verge-service/users/\(getuid())/verge-mihomo.sock"
        ]
        var tcpEndpoint: (host: String, port: Int)?
        var discoveredSecret: String?

        for name in ["clash-verge.yaml", "config.yaml"] {
            let url = directory.appendingPathComponent(name)
            guard let text = try? String(contentsOf: url, encoding: .utf8),
                  let root = try? Yams.load(yaml: text) as? [String: Any] else { continue }
            if discoveredSecret == nil, let secret = root["secret"] as? String, !secret.isEmpty {
                discoveredSecret = secret
            }
            if let path = root["external-controller-unix"] as? String, !path.isEmpty {
                socketCandidates.append(path)
            }
            if tcpEndpoint == nil,
               let controller = root["external-controller"] as? String,
               let parsed = parseTCPController(controller) {
                tcpEndpoint = parsed
            }
        }

        socketCandidates.append(contentsOf: [
            "/var/run/clash-verge-service/users/\(getuid())/verge-mihomo.sock",
            NSTemporaryDirectory() + "verge-mihomo.sock",
            "/tmp/verge/verge-mihomo.sock"
        ])
        var seen = Set<String>()
        for path in socketCandidates where seen.insert(path).inserted {
            if FileManager.default.fileExists(atPath: path) {
                let client = MihomoAPIClient(endpoint: .unixSocket(path), secret: discoveredSecret)
                if (try? client.version()) != nil {
                    return client
                }
            }
        }
        if let tcpEndpoint {
            return MihomoAPIClient(
                endpoint: .tcp(host: tcpEndpoint.host, port: tcpEndpoint.port),
                secret: discoveredSecret
            )
        }
        throw ClashVergeError.controllerUnavailable
    }

    func version() throws -> String {
        struct Version: Decodable { let version: String }
        return try request("GET", path: "/version", decode: Version.self).version
    }

    func runtimeSnapshot(manifest: ClashVergeManifest) throws -> ClashVergeRuntimeSnapshot {
        let proxies = try request("GET", path: "/proxies", decode: ProxiesResponse.self).proxies
        let providerProxies = (try? request("GET", path: "/providers/proxies", decode: ProvidersResponse.self))?
            .providers.values.flatMap(\.proxies) ?? []
        var nodeDetails = proxies
        for proxy in providerProxies {
            if let name = proxy.name {
                nodeDetails[name] = proxy
            }
        }
        let configs = try request("GET", path: "/configs", decode: ConfigResponse.self)
        var groups: [String: MihomoProxyGroup] = [:]
        let names = [manifest.masterGroupName] + manifest.subscriptions.map(\.groupName)
        for name in names {
            guard let proxy = proxies[name], proxy.type.lowercased() == "selector" else { continue }
            let nodes = (proxy.all ?? []).compactMap { nodeName -> MihomoNode? in
                guard !["DIRECT", "REJECT", "REJECT-DROP", "PASS", "COMPATIBLE"].contains(nodeName.uppercased()) else {
                    return nil
                }
                return MihomoNode(name: nodeName, delay: nodeDetails[nodeName]?.latestDelay)
            }
            groups[name] = MihomoProxyGroup(name: name, now: proxy.now ?? "", nodes: nodes)
        }
        return ClashVergeRuntimeSnapshot(
            masterGroupName: manifest.masterGroupName,
            subscriptions: manifest.subscriptions,
            groups: groups,
            mixedPort: usablePort(configs.mixedPort),
            socksPort: usablePort(configs.socksPort),
            httpPort: usablePort(configs.httpPort)
        )
    }

    func select(group: String, node: String) throws {
        let proxies = try request("GET", path: "/proxies", decode: ProxiesResponse.self).proxies
        guard let target = proxies[group], target.type.lowercased() == "selector",
              target.all?.contains(node) == true else {
            throw ClashVergeError.requestFailed("节点已不在策略组“\(group)”中，请刷新后重试")
        }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        let path = "/proxies/" + (group.addingPercentEncoding(withAllowedCharacters: allowed) ?? group)
        let body = try JSONSerialization.data(withJSONObject: ["name": node])
        _ = try request("PUT", path: path, body: body)
    }

    private func usablePort(_ port: Int?) -> Int? {
        guard let port, (1...65535).contains(port) else { return nil }
        return port
    }

    private func request<T: Decodable>(_ method: String, path: String, decode: T.Type) throws -> T {
        let response = try request(method, path: path, body: nil)
        guard (200...299).contains(response.status) else {
            throw ClashVergeError.requestFailed("Mihomo 请求失败（HTTP \(response.status)）")
        }
        do {
            return try JSONDecoder().decode(T.self, from: response.body)
        } catch {
            throw ClashVergeError.invalidResponse
        }
    }

    private func request(_ method: String, path: String, body: Data?) throws -> HTTPResponse {
        let response: HTTPResponse
        switch endpoint {
        case .unixSocket(let socketPath):
            response = try unixRequest(method: method, path: path, body: body, socketPath: socketPath)
        case .tcp(let host, let port):
            response = try tcpRequest(method: method, path: path, body: body, host: host, port: port)
        }
        if response.status == 401 || response.status == 403 {
            throw ClashVergeError.requestFailed("Mihomo 控制器鉴权失败，请检查 Clash Verge 的控制器设置")
        }
        if !(200...299).contains(response.status) {
            throw ClashVergeError.requestFailed("Mihomo 请求失败（HTTP \(response.status)）")
        }
        return response
    }

    private func tcpRequest(method: String, path: String, body: Data?, host: String, port: Int) throws -> HTTPResponse {
        guard ["127.0.0.1", "localhost", "::1"].contains(host.lowercased()),
              let url = URL(string: "http://\(host):\(port)\(path)") else {
            throw ClashVergeError.requestFailed("仅允许连接本机 Mihomo 控制器")
        }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let secret, !secret.isEmpty {
            request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        }

        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<(Data, URLResponse), Error>?
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                result = .failure(error)
            } else if let data, let response {
                result = .success((data, response))
            } else {
                result = .failure(ClashVergeError.invalidResponse)
            }
            semaphore.signal()
        }
        task.resume()
        guard semaphore.wait(timeout: .now() + 12) == .success else {
            task.cancel()
            throw ClashVergeError.timeout
        }
        switch result {
        case .success(let value):
            let (data, response) = value
            guard let http = response as? HTTPURLResponse else { throw ClashVergeError.invalidResponse }
            return HTTPResponse(status: http.statusCode, body: data)
        case .failure(let error):
            throw ClashVergeError.requestFailed("无法连接 Mihomo：\(error.localizedDescription)")
        case nil:
            throw ClashVergeError.invalidResponse
        }
    }

    private func unixRequest(method: String, path: String, body: Data?, socketPath: String) throws -> HTTPResponse {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ClashVergeError.controllerUnavailable }
        defer { close(descriptor) }

        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < 104 else {
            throw ClashVergeError.invalidConfiguration("Mihomo Unix Socket 路径过长")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: pathBytes)
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw ClashVergeError.controllerUnavailable }

        var headers = "\(method) \(path) HTTP/1.1\r\nHost: localhost\r\nAccept: application/json\r\nContent-Type: application/json\r\nConnection: close\r\n"
        if let secret, !secret.isEmpty {
            headers += "Authorization: Bearer \(secret)\r\n"
        }
        headers += "Content-Length: \(body?.count ?? 0)\r\n\r\n"
        var requestData = Data(headers.utf8)
        if let body { requestData.append(body) }
        try requestData.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var sent = 0
            while sent < requestData.count {
                let count = send(descriptor, base.advanced(by: sent), requestData.count - sent, 0)
                guard count > 0 else { throw ClashVergeError.controllerUnavailable }
                sent += count
            }
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while data.count <= 16 * 1_024 * 1_024 {
            let count = recv(descriptor, &buffer, buffer.count, 0)
            if count == 0 { break }
            guard count > 0 else { throw ClashVergeError.controllerUnavailable }
            data.append(buffer, count: count)
        }
        guard data.count <= 16 * 1_024 * 1_024,
              let headerRange = data.range(of: Data("\r\n\r\n".utf8)),
              let header = String(data: data[..<headerRange.lowerBound], encoding: .utf8) else {
            throw ClashVergeError.invalidResponse
        }
        let lines = header.components(separatedBy: "\r\n")
        let statusParts = lines.first?.split(separator: " ") ?? []
        guard statusParts.count >= 2, let status = Int(statusParts[1]) else {
            throw ClashVergeError.invalidResponse
        }
        var bodyData = Data(data[headerRange.upperBound...])
        if lines.contains(where: { $0.lowercased().contains("transfer-encoding:") && $0.lowercased().contains("chunked") }) {
            bodyData = try decodeChunked(bodyData)
        }
        return HTTPResponse(status: status, body: bodyData)
    }

    private func decodeChunked(_ data: Data) throws -> Data {
        var cursor = data.startIndex
        var decoded = Data()
        while cursor < data.endIndex {
            guard let lineEnd = data.range(of: Data("\r\n".utf8), in: cursor..<data.endIndex),
                  let sizeText = String(data: data[cursor..<lineEnd.lowerBound], encoding: .utf8),
                  let size = Int(sizeText.split(separator: ";").first ?? "", radix: 16) else {
                throw ClashVergeError.invalidResponse
            }
            if size == 0 { return decoded }
            let start = lineEnd.upperBound
            guard let end = data.index(start, offsetBy: size, limitedBy: data.endIndex),
                  data.index(end, offsetBy: 2, limitedBy: data.endIndex) != nil else {
                throw ClashVergeError.invalidResponse
            }
            decoded.append(data[start..<end])
            cursor = data.index(end, offsetBy: 2)
        }
        return decoded
    }

    private static func parseTCPController(_ value: String) -> (host: String, port: Int)? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let separator = trimmed.lastIndex(of: ":"),
              let port = Int(trimmed[trimmed.index(after: separator)...]),
              (1...65535).contains(port) else { return nil }
        return (String(trimmed[..<separator]), port)
    }
}
