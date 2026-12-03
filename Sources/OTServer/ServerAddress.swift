// SPDX-License-Identifier: Apache-2.0
import Foundation

public struct ServerAddress: Sendable {
    public let host: String
    public let port: Int
    public let clientURL: URL

    public init(_ override: String? = nil) throws {
        let value = override ?? ProcessInfo.processInfo.environment["OTENSIX_HOST"] ?? ""
        let address = value.isEmpty ? "127.0.0.1" : value
        let ipv6 = !address.hasPrefix("[") && address.filter { $0 == ":" }.count > 1
        let authority = ipv6 ? "[\(address)]" : address
        guard let parts = URLComponents(string: "http://\(authority)"),
              let host = parts.host, !host.isEmpty, parts.path.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              !authority.hasSuffix(":") else {
            throw APIError.badRequest("Invalid host '\(address)'. Use host or host:port.")
        }
        let port = parts.port ?? 11435
        guard (1...65535).contains(port) else {
            throw APIError.badRequest("Invalid port in '\(address)'.")
        }
        let bindHost = host.hasPrefix("[") ? String(host.dropFirst().dropLast()) : host
        let clientHost = switch bindHost {
        case "0.0.0.0": "127.0.0.1"
        case "::": "[::1]"
        default: parts.percentEncodedHost ?? host
        }
        guard let url = URL(string: "http://\(clientHost):\(port)") else {
            throw APIError.badRequest("Invalid host '\(address)'. Use host or host:port.")
        }
        self.host = bindHost
        self.port = port
        self.clientURL = url
    }
}
