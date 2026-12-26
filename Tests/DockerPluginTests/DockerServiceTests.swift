import Foundation
import Testing
@testable import DockerPlugin

struct DockerServiceTests {
    @Test
    func readsNameStateAndComposeProjectInResponseOrder() throws {
        let containers = try parse("""
        [
            {
                "Id": "1", "Names": ["/app-web-1"], "State": "running",
                "Labels": {"com.docker.compose.project": "app", "other": "x"}
            },
            {"Id": "2", "Names": ["/solo"], "State": "exited", "Labels": {}},
            {"Id": "3", "Names": ["/blank"], "State": "exited", "Labels": {"com.docker.compose.project": ""}}
        ]
        """)

        #expect(containers == [
            .init(name: "app-web-1", state: "running", composeProject: "app"),
            .init(name: "solo", state: "exited", composeProject: nil),
            .init(name: "blank", state: "exited", composeProject: nil),
        ])
    }

    @Test
    func linkAliasesAreSkipped() throws {
        let containers = try parse(#"[{"Names": ["/web/db", "/db"], "State": "running"}]"#)

        #expect(containers.map(\.name) == ["db"])
    }

    @Test
    func onlyAliasesAreJoined() throws {
        let containers = try parse(#"[{"Names": ["/web/db", "/api/db"], "State": "running"}]"#)

        #expect(containers.map(\.name) == ["web/db,api/db"])
    }

    @Test(arguments: [#"[{"Names": null, "State": null, "Labels": null}]"#, "[{}]"])
    func missingFieldsAreAllowed(json: String) throws {
        #expect(try parse(json) == [.init(name: "", state: "", composeProject: nil)])
    }

    @Test
    func emptyListHasNoContainers() throws {
        #expect(try parse("[]").isEmpty)
    }

    @Test(arguments: ["", "[{", #"{"message": "error"}"#])
    func brokenJSONThrows(json: String) {
        #expect(throws: DecodingError.self) {
            try parse(json)
        }
    }

    private func parse(_ json: String) throws -> [DockerService.Container] {
        try DockerService.parseContainers(Data(json.utf8))
    }
}
