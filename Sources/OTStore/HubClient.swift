// SPDX-License-Identifier: Apache-2.0
import AsyncHTTPClient
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

struct HubFile: Decodable, Sendable {
    struct LFS: Decodable, Sendable {
        let oid: String
        let size: Int64
    }

    let path: String
    let oid: String
    let size: Int64
    let lfs: LFS?

    var contentSize: Int64 { lfs?.size ?? size }

    func validate() throws {
        guard isHexDigest(oid, length: 40), contentSize >= 0 else {
            throw StoreError("Invalid Hub file metadata for '\(path)'.")
        }
        if let lfs, !isHexDigest(lfs.oid, length: 64) {
            throw StoreError("Invalid Hub LFS digest for '\(path)'.")
        }
    }
}

struct HubClient {
    private struct Revision: Decodable {
        let sha: String
    }

    private struct TreeEntry: Decodable {
        private enum CodingKeys: String, CodingKey { case type }
        let file: HubFile?

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            file = try fields.decode(String.self, forKey: .type) == "file" ? HubFile(from: decoder) : nil
        }
    }

    private let endpoint: URL
    private let token: String?
    private let http: HTTPClient

    init() throws {
        let environment = ProcessInfo.processInfo.environment
        let address = environment["HF_ENDPOINT"] ?? "https://huggingface.co"
        guard let endpoint = URL(string: address), Self.isHTTPURL(endpoint),
              endpoint.query == nil, endpoint.fragment == nil else {
            throw StoreError("Invalid HF_ENDPOINT. Expected an HTTP or HTTPS URL.")
        }
        let token = environment["HF_TOKEN"].flatMap { $0.isEmpty ? nil : $0 }
        if token != nil, endpoint.scheme?.lowercased() == "http", !Self.isLoopback(endpoint) {
            throw StoreError("Refusing to send HF_TOKEN over HTTP to HF_ENDPOINT '\(address)'.")
        }
        self.token = token
        self.endpoint = endpoint
        http = HTTPClient(configuration: .init(
            redirectConfiguration: .disallow,
            timeout: .init(connect: .seconds(30), read: .seconds(90))
        ))
    }

    func shutdown() async throws {
        try await http.shutdown()
    }

    func commit(for repo: String) async throws -> String {
        let label = "resolve \(repo)"
        let response = try await get(url("/api/models/\(repo)"), label: label)
        let errorCode = response.headers.first(name: "X-Error-Code")
        let errorMessage = response.headers.first(name: "X-Error-Message")
        // Model lookup can return 401 for a missing or private repository.
        let unavailable = response.status.code == 401 && errorCode != "GatedRepo"
            && errorMessage != "Invalid credentials in Authorization header"
        if response.status.code == 404 || errorCode == "RepoNotFound" || unavailable {
            throw ModelLookupError.notFound("Hub repository '\(repo)' was not found.")
        }
        let revision = try await decode(Revision.self, from: response, label: label)
        guard isHexDigest(revision.sha, length: 40) else {
            throw StoreError("The Hub returned an invalid commit for \(repo).")
        }
        return revision.sha
    }

    func tree(repo: String, commit: String) async throws -> [HubFile] {
        let label = "list the Hub tree for \(repo)"
        var next: URL? = try url("/api/models/\(repo)/tree/\(commit)", query: [URLQueryItem(name: "recursive", value: "true")])
        var visited: Set<URL> = []
        var files: [HubFile] = []
        while let page = next {
            guard visited.insert(page).inserted else {
                throw StoreError("Pagination loop while trying to \(label).")
            }
            let response = try await get(page, label: label)
            let entries = try await decode([TreeEntry].self, from: response, label: label)
            files.append(contentsOf: entries.compactMap(\.file))
            next = try nextPage(in: response, relativeTo: response.url ?? page)
        }
        return files
    }

    func download(repo: String, commit: String, path: String, offset: Int64) async throws -> HTTPClientResponse {
        try await get(url("/\(repo)/resolve/\(commit)/\(path)"), label: "download \(path)", offset: offset)
    }

    private func get(_ url: URL, label: String, offset: Int64 = 0) async throws -> HTTPClientResponse {
        var current = url
        for _ in 0...10 {
            var request = HTTPClientRequest(url: current.absoluteString)
            request.headers.add(name: "Accept-Encoding", value: "identity")
            // Rebuild every request so a CDN redirect cannot inherit the Hub's credentials.
            if let token, isHubOrigin(current) {
                request.headers.add(name: "Authorization", value: "Bearer \(token)")
            }
            if offset > 0 {
                request.headers.add(name: "Range", value: "bytes=\(offset)-")
            }
            let response: HTTPClientResponse
            do {
                response = try await http.execute(request, timeout: .seconds(21_600))
            } catch let error as HTTPClientError {
                throw StoreError("Could not \(label): \(error.shortDescription).")
            }
            switch response.status.code {
            case 301, 302, 303, 307, 308:
                guard let location = response.headers.first(name: "Location"),
                      let target = URL(string: location, relativeTo: current)?.absoluteURL,
                      Self.isHTTPURL(target) else {
                    throw StoreError("Invalid redirect while trying to \(label).")
                }
                current = target
            default:
                return response
            }
        }
        throw StoreError("Too many redirects while trying to \(label).")
    }

    private func decode<T: Decodable>(_ type: T.Type, from response: HTTPClientResponse, label: String) async throws -> T {
        guard response.status.code == 200 else {
            throw StoreError("Could not \(label): HTTP \(response.status.code).")
        }
        let body = try await response.body.collect(upTo: 32 * 1024 * 1024)
        do {
            return try JSONDecoder().decode(type, from: Data(body.readableBytesView))
        } catch {
            throw StoreError("Invalid Hub response while trying to \(label): \(error.localizedDescription)")
        }
    }

    private func nextPage(in response: HTTPClientResponse, relativeTo base: URL) throws -> URL? {
        for header in response.headers["Link"] {
            for link in header.matches(of: /<([^>]+)>([^<]*)/) {
                guard let relation = link.2.firstMatch(of: /;\s*rel\s*=\s*(?:"([^"]*)"|([^\s,;]+))/),
                      let values = relation.1 ?? relation.2,
                      values.split(whereSeparator: \.isWhitespace).contains("next") else { continue }
                guard let next = URL(string: String(link.1), relativeTo: base)?.absoluteURL,
                      Self.isHTTPURL(next) else {
                    throw StoreError("Invalid next page in the Hub's Link header.")
                }
                return next
            }
        }
        return nil
    }

    private func url(_ path: String, query: [URLQueryItem]? = nil) throws -> URL {
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: true) else {
            throw StoreError("Invalid HF_ENDPOINT. Expected an HTTP or HTTPS URL.")
        }
        let base = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = base + path
        components.queryItems = query
        guard let url = components.url else {
            throw StoreError("Could not build a Hub URL for '\(path)'.")
        }
        return url
    }

    private static func isHTTPURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return (scheme == "https" || scheme == "http") && url.host?.isEmpty == false
            && url.user == nil && url.password == nil
    }

    private static func isLoopback(_ url: URL) -> Bool {
        guard var host = url.host?.lowercased() else { return false }
        if host == "localhost" || host == "localhost." { return true }
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        var ipv4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            return withUnsafeBytes(of: &ipv4) { $0.first == 127 }
        }
        var ipv6 = in6_addr()
        if host.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 {
            return withUnsafeBytes(of: &ipv6) { bytes in
                (bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1)
                    || (bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 255
                        && bytes[11] == 255 && bytes[12] == 127)
            }
        }
        return false
    }

    private func isHubOrigin(_ url: URL) -> Bool {
        let scheme = endpoint.scheme?.lowercased()
        let defaultPort = scheme == "https" ? 443 : 80
        return url.host?.lowercased() == endpoint.host?.lowercased()
            && url.scheme?.lowercased() == scheme
            && (url.port ?? defaultPort) == (endpoint.port ?? defaultPort)
    }
}
