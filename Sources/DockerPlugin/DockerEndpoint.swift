import CryptoKit
import Foundation

/// Where the `docker` CLI would connect, resolved by the CLI's own rules.
enum DockerEndpoint: Equatable, Sendable {
    case unixSocket(path: String)
    /// An endpoint that can't be read directly (tcp://, ssh://, npipe, ...), left to the `docker` CLI.
    case commandLine

    private static let defaultHost = "unix:///var/run/docker.sock"

    private struct Config: Decodable {
        let currentContext: String?
    }

    private struct ContextMetadata: Decodable {
        struct Endpoints: Decodable {
            let docker: Endpoint?
        }

        struct Endpoint: Decodable {
            let host: String?

            enum CodingKeys: String, CodingKey {
                case host = "Host"
            }
        }

        let endpoints: Endpoints?

        enum CodingKeys: String, CodingKey {
            case endpoints = "Endpoints"
        }
    }

    static func resolve(environment: [String: String], homeDirectory: String) -> DockerEndpoint {
        func variable(_ name: String) -> String? {
            environment[name].flatMap { $0.isEmpty ? nil : $0 }
        }

        if let host = variable("DOCKER_HOST") {
            return endpoint(forHost: host)
        }

        let configDirectory = URL(fileURLWithPath: variable("DOCKER_CONFIG") ?? "\(homeDirectory)/.docker")
        let context = variable("DOCKER_CONTEXT")
            ?? decode(Config.self, at: configDirectory.appending(path: "config.json"))?.currentContext
        guard let context, !context.isEmpty, context != "default" else {
            return endpoint(forHost: defaultHost)
        }

        // The CLI names each context's directory after the SHA-256 of the context name.
        let digest = SHA256.hash(data: Data(context.utf8)).map { String(format: "%02x", $0) }.joined()
        let metadataURL = configDirectory.appending(path: "contexts/meta/\(digest)/meta.json")
        guard let metadata = decode(ContextMetadata.self, at: metadataURL) else {
            return .commandLine
        }
        let host = metadata.endpoints?.docker?.host ?? ""
        return endpoint(forHost: host.isEmpty ? defaultHost : host)
    }

    private static func endpoint(forHost host: String) -> DockerEndpoint {
        let scheme = "unix://"
        guard host.hasPrefix(scheme), host.count > scheme.count else {
            return .commandLine
        }
        return .unixSocket(path: String(host.dropFirst(scheme.count)))
    }

    private static func decode<T: Decodable>(_ type: T.Type, at url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: data)
    }
}
