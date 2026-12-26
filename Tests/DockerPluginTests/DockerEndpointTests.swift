import CryptoKit
import Foundation
import Testing
@testable import DockerPlugin

/// A class so that `deinit` removes the temporary home after each test.
final class DockerEndpointTests {
    private let home = FileManager.default.temporaryDirectory.appending(path: "dp-\(UUID().uuidString)")
    private let defaultSocket = DockerEndpoint.unixSocket(path: "/var/run/docker.sock")

    deinit {
        try? FileManager.default.removeItem(at: home)
    }

    @Test
    func noEnvironmentAndNoConfigUsesDefaultSocket() {
        #expect(resolve() == defaultSocket)
    }

    @Test
    func dockerHostWinsOverCurrentContext() throws {
        try writeConfig(currentContext: "orbstack")
        try writeContext("orbstack", host: "unix:///orbstack.sock")

        #expect(resolve(["DOCKER_HOST": "unix:///x.sock"]) == .unixSocket(path: "/x.sock"))
    }

    @Test(arguments: ["tcp://127.0.0.1:2375", "ssh://user@host", "npipe:////./pipe/docker_engine", "unix://"])
    func otherHostsAreLeftToTheCommandLine(host: String) {
        #expect(resolve(["DOCKER_HOST": host]) == .commandLine)
    }

    @Test
    func currentContextUsesItsHost() throws {
        try writeConfig(currentContext: "orbstack")
        try writeContext("orbstack", host: "unix:///orbstack.sock")

        #expect(resolve() == .unixSocket(path: "/orbstack.sock"))
    }

    @Test
    func dockerContextWinsOverCurrentContext() throws {
        try writeConfig(currentContext: "orbstack")
        try writeContext("orbstack", host: "unix:///orbstack.sock")
        try writeContext("colima", host: "unix:///colima.sock")

        #expect(resolve(["DOCKER_CONTEXT": "colima"]) == .unixSocket(path: "/colima.sock"))
    }

    @Test
    func emptyVariablesAreIgnored() throws {
        try writeConfig(currentContext: "orbstack")
        try writeContext("orbstack", host: "unix:///orbstack.sock")

        let environment = ["DOCKER_HOST": "", "DOCKER_CONTEXT": "", "DOCKER_CONFIG": ""]

        #expect(resolve(environment) == .unixSocket(path: "/orbstack.sock"))
    }

    @Test(arguments: ["default", ""])
    func defaultContextUsesDefaultSocket(context: String) throws {
        try writeConfig(currentContext: context)

        #expect(resolve() == defaultSocket)
    }

    @Test
    func contextWithEmptyHostUsesDefaultSocket() throws {
        try writeConfig(currentContext: "empty")
        try writeContext("empty", host: "")

        #expect(resolve() == defaultSocket)
    }

    @Test
    func brokenConfigUsesDefaultSocket() throws {
        try write("{", to: ".docker/config.json")

        #expect(resolve() == defaultSocket)
    }

    @Test
    func missingContextMetadataIsLeftToTheCommandLine() throws {
        try writeConfig(currentContext: "gone")

        #expect(resolve() == .commandLine)
    }

    @Test
    func brokenContextMetadataIsLeftToTheCommandLine() throws {
        try writeConfig(currentContext: "broken")
        try write("{", to: ".docker/contexts/meta/\(digest("broken"))/meta.json")

        #expect(resolve() == .commandLine)
    }

    @Test
    func dockerConfigMovesTheConfigDirectory() throws {
        try writeConfig(currentContext: "orbstack", directory: "elsewhere")
        try writeContext("orbstack", host: "unix:///elsewhere.sock", directory: "elsewhere")

        let environment = ["DOCKER_CONFIG": home.appending(path: "elsewhere").path]

        #expect(resolve(environment) == .unixSocket(path: "/elsewhere.sock"))
    }

    @Test
    func rewritingTheConfigChangesTheNextResult() throws {
        try writeContext("orbstack", host: "unix:///orbstack.sock")
        try writeContext("colima", host: "unix:///colima.sock")

        try writeConfig(currentContext: "orbstack")
        #expect(resolve() == .unixSocket(path: "/orbstack.sock"))

        try writeConfig(currentContext: "colima")
        #expect(resolve() == .unixSocket(path: "/colima.sock"))
    }

    private func resolve(_ environment: [String: String] = [:]) -> DockerEndpoint {
        DockerEndpoint.resolve(environment: environment, homeDirectory: home.path)
    }

    private func writeConfig(currentContext: String, directory: String = ".docker") throws {
        try write(#"{"auths":{},"currentContext":"\#(currentContext)"}"#, to: "\(directory)/config.json")
    }

    private func writeContext(_ name: String, host: String, directory: String = ".docker") throws {
        try write(
            #"{"Name":"\#(name)","Metadata":{},"Endpoints":{"docker":{"Host":"\#(host)","SkipTLSVerify":false}}}"#,
            to: "\(directory)/contexts/meta/\(digest(name))/meta.json"
        )
    }

    private func digest(_ name: String) -> String {
        SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func write(_ text: String, to path: String) throws {
        let url = home.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
}
