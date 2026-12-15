import Foundation
import Testing
@testable import PipelineIsland

private func run(_ iid: Int, _ status: PipelineStatus, age: Double = 0) -> Pipeline {
    Pipeline(iid: String(iid), status: status,
             finishedAt: status.isTerminal ? Date().addingTimeInterval(-age) : nil,
             projectPath: "team/project")
}

@Test func hapticsStartWithSilentBaselineAndPrioritizeFailure() {
    var events = PipelineTransitions()
    #expect(events.consume([run(1, .running)]) == nil)
    #expect(events.consume([run(1, .running), run(2, .pending)]) == .start)
    #expect(events.consume([run(1, .running), run(2, .running)]) == nil)
    #expect(events.consume([run(1, .success), run(2, .failed)]) == .failure)
    #expect(events.consume([run(1, .success), run(2, .running)]) == .start)
    #expect(events.consume([run(1, .success), run(2, .success)]) == .success)
    #expect(events.consume([run(1, .success), run(2, .success)]) == nil)
}

@Test @MainActor func expandedIslandIncludesEveryVisibleRun() {
    let model = IslandModel()
    let runs = (1...9).map { run($0, .running) } + [
        run(10, .success, age: 31), run(11, .failed, age: 601), run(12, .failed, age: 60)
    ]
    model.apply(MonitorState(projects: [
        Project(fullPath: "team/project", pipelines: Connection(nodes: runs))
    ]))
    #expect(model.collapsedPipelines.count == 4)
    #expect(model.hiddenPipelineCount == 6)
    #expect(model.expandedDetail.count == 10)
    #expect(model.headline?.iid == "12")
    #expect(model.mood == .failed)
    model.isExpanded = true
    model.apply(MonitorState())
    #expect(model.isVisible)
    model.isExpanded = false
    #expect(!model.isVisible)
}

@Test @MainActor func releaseComparisonRequiresNewerNumericVersion() {
    #expect(UpdateCheck.isNewer("1.10.1", than: "1.9.9"))
    #expect(!UpdateCheck.isNewer("1.0.0", than: "1.0.0"))
    #expect(!UpdateCheck.isNewer("1.9.9", than: "1.10.1"))
    #expect(!UpdateCheck.isNewer("2.0.0-beta", than: "1.0.0"))
}
