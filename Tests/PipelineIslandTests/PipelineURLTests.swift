import Foundation
import Testing
@testable import PipelineIsland

struct PipelineURLTests {
    @Test
    @MainActor
    func pipelinePathUsesBrowserHostWhenAPIHostDiffers() throws {
        let suiteName = "PipelineURLTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("https://gitlab-lan.casalicea.com", forKey: "gitlab.host")
        defaults.set("gitlab.casalicea.com", forKey: "gitlab.webHost")
        let preferences = Preferences(defaults: defaults)

        let pipeline = Pipeline(
            iid: "714",
            path: "/darklabs/homelab/-/pipelines/714",
            status: .success,
            projectPath: "darklabs/homelab"
        )

        let url = try #require(pipeline.webURL(host: preferences.webHost))
        #expect(url.absoluteString == "https://gitlab.casalicea.com/darklabs/homelab/-/pipelines/714")
    }
}
