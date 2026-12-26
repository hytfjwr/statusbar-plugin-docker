import Foundation
import OSLog
import StatusBarKit
import SwiftUI

private let logger = Logger(subsystem: "com.statusbar", category: "DockerService")

final class DockerService: @unchecked Sendable {
    struct Container: Equatable {
        let name: String
        let state: String
        let composeProject: String?

        @MainActor var stateColor: Color {
            switch state {
            case "running": Theme.green
            case "paused": Theme.yellow
            case "dead",
                "exited": Theme.red
            default: Color.white.opacity(0.5)
            }
        }
    }

    struct ContainerGroup {
        let project: String
        let containers: [Container]

        var runningCount: Int {
            containers.count(where: { $0.state == "running" })
        }

        var allRunning: Bool {
            containers.allSatisfy { $0.state == "running" }
        }

        var allStopped: Bool {
            containers.allSatisfy { $0.state != "running" }
        }
    }

    struct Result {
        let available: Bool
        let containers: [Container]

        /// Containers grouped by compose project. Standalone containers are excluded.
        var groups: [ContainerGroup] {
            let grouped = Dictionary(grouping: containers.filter { $0.composeProject != nil }) {
                $0.composeProject!
            }
            return grouped.map { ContainerGroup(project: $0.key, containers: $0.value) }
                .sorted { $0.project < $1.project }
        }

        /// Containers not part of any compose project.
        var standaloneContainers: [Container] {
            containers.filter { $0.composeProject == nil }
        }
    }

    /// Reading the endpoint files and the socket blocks, so it stays off the main and cooperative threads.
    private let socketQueue = DispatchQueue(label: "com.statusbar.docker.socket", qos: .utility)

    func fetchContainers() async -> Result {
        do {
            if let containers = try await listContainersOverSocket() {
                return Result(available: true, containers: containers)
            }
            return try await Result(available: true, containers: listContainersWithCommandLine())
        } catch {
            logger.debug("fetchContainers failed: \(error.localizedDescription)")
            return Result(available: false, containers: [])
        }
    }

    /// Returns nil when only the `docker` CLI can reach the endpoint.
    private func listContainersOverSocket() async throws -> [Container]? {
        try await withCheckedThrowingContinuation { continuation in
            socketQueue.async {
                continuation.resume(with: Swift.Result<[Container]?, any Error> {
                    // Resolved on every call, to follow `docker context use`.
                    let endpoint = DockerEndpoint.resolve(
                        environment: ProcessInfo.processInfo.environment,
                        homeDirectory: NSHomeDirectory()
                    )
                    guard case let .unixSocket(path) = endpoint else {
                        return nil
                    }
                    let json = try UnixSocketHTTP.get("/containers/json?all=1", socketPath: path, timeout: 5)
                    return try Self.parseContainers(json)
                })
            }
        }
    }

    private struct APIContainer: Decodable {
        let names: [String]?
        let state: String?
        let labels: [String: String]?

        enum CodingKeys: String, CodingKey {
            case names = "Names"
            case state = "State"
            case labels = "Labels"
        }
    }

    /// Parses the response of `GET /containers/json`, keeping its order.
    static func parseContainers(_ json: Data) throws -> [Container] {
        try JSONDecoder().decode([APIContainer].self, from: json).map { container in
            // The same name as `docker ps` shows: link aliases look like `other/alias`.
            let names = (container.names ?? []).map { $0.hasPrefix("/") ? String($0.dropFirst()) : $0 }
            let project = container.labels?["com.docker.compose.project"]
            return Container(
                name: names.first { !$0.contains("/") } ?? names.joined(separator: ","),
                state: container.state ?? "",
                composeProject: project?.isEmpty == false ? project : nil
            )
        }
    }

    private func listContainersWithCommandLine() async throws -> [Container] {
        let output = try await ShellCommand.run(
            "docker",
            arguments: [
                "ps", "-a", "--format",
                "{{.Names}}\t{{.State}}\t{{.Label \"com.docker.compose.project\"}}",
            ]
        )
        guard !output.isEmpty else {
            return []
        }

        return output.split(separator: "\n").compactMap { line -> Container? in
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count >= 2 else {
                return nil
            }
            let project = parts.count >= 3 && !parts[2].isEmpty ? String(parts[2]) : nil
            return Container(name: String(parts[0]), state: String(parts[1]), composeProject: project)
        }
    }

    /// The project comes from a container label, which any `docker run --label` can set. The
    /// `=` form keeps a name starting with `-` a value; `-p NAME` parses it as options.
    private func composeArguments(_ project: String, _ command: String) -> [String] {
        ["compose", "--project-name=\(project)", command]
    }

    func startProject(_ project: String) async {
        do {
            _ = try await ShellCommand.run(
                "docker", arguments: composeArguments(project, "start"),
                timeout: 30
            )
        } catch {
            logger.debug("startProject \(project) failed: \(error.localizedDescription)")
        }
    }

    func stopProject(_ project: String) async {
        do {
            _ = try await ShellCommand.run(
                "docker", arguments: composeArguments(project, "stop"),
                timeout: 30
            )
        } catch {
            logger.debug("stopProject \(project) failed: \(error.localizedDescription)")
        }
    }
}
