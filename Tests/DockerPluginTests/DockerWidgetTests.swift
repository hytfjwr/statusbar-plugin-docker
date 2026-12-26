import Observation
import Testing
@testable import DockerPlugin

@MainActor
struct DockerWidgetTests {
    private let web = DockerService.Container(name: "web", state: "running", composeProject: "app")
    private let webStopped = DockerService.Container(name: "web", state: "exited", composeProject: "app")

    @Test
    func sameListDoesNotNotifyObservers() {
        let widget = DockerWidget()
        widget.apply([web])

        let notified = notifies(widget) { widget.apply([web]) }

        #expect(!notified)
        #expect(widget.containers == [web])
    }

    @Test
    func changedStateNotifiesObservers() {
        let widget = DockerWidget()
        widget.apply([web])

        let notified = notifies(widget) { widget.apply([webStopped]) }

        #expect(notified)
        #expect(widget.containers == [webStopped])
    }

    @Test
    func removedContainerNotifiesObservers() {
        let widget = DockerWidget()
        widget.apply([web])

        let notified = notifies(widget) { widget.apply([]) }

        #expect(notified)
        #expect(widget.containers.isEmpty)
    }

    private func notifies(_ widget: DockerWidget, _ change: () -> Void) -> Bool {
        final class Flag: @unchecked Sendable { var raised = false }
        let flag = Flag()
        withObservationTracking { _ = widget.containers } onChange: { flag.raised = true }
        change()
        return flag.raised
    }
}
