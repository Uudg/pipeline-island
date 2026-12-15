import Foundation

guard let gitlab = LiveGitLab() else { exit(1) }

// MARK: - Model

struct GQLResponse: Decodable {
    struct Wrap: Decodable { let currentUser: User? }
    struct User: Decodable {
        let username: String
        let authoredMergeRequests: MRConn?
    }
    struct MRConn: Decodable { let nodes: [MR] }
    struct MR: Decodable {
        let title: String
        let webUrl: String
        let project: Project
        let headPipeline: Pipeline?
    }
    struct Project: Decodable { let fullPath: String }
    struct Pipeline: Decodable {
        let status: String
        let startedAt: String?
        let duration: Int?
        let stages: StageConn?
    }
    struct StageConn: Decodable { let nodes: [Stage] }
    struct Stage: Decodable { let name: String; let status: String }
    let data: Wrap?
}

let QUERY = """
query {
  currentUser {
    username
    authoredMergeRequests(state: opened, first: 20) {
      nodes {
        title webUrl
        project { fullPath }
        headPipeline {
          status startedAt duration
          stages { nodes { name status } }
        }
      }
    }
  }
}
"""

// MARK: - Network

func check() async {
    let t0 = Date()
    do {
        let (code, data) = try await gitlab.request(QUERY)
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        print("HTTP \(code) in \(ms)ms")
        guard code == 200 else {
            print("GitLab returned HTTP \(code).")
            return
        }
        let r = try JSONDecoder().decode(GQLResponse.self, from: data)
        guard let u = r.data?.currentUser else {
            print("GitLab did not return a signed-in user.")
            return
        }
        print("user: \(u.username)")
        let mrs = u.authoredMergeRequests?.nodes ?? []
        print("open MRs: \(mrs.count)")
        for mr in mrs {
            let p = mr.headPipeline
            let st = p?.status ?? "—"
            let dur = p.flatMap { $0.duration.map { "\($0)s" } } ?? "-"
            print("  [\(st.padded(9))] \(mr.project.fullPath)  \(mr.title.prefix(40))  \(dur)")
            for s in p?.stages?.nodes ?? [] {
                print("        · \(s.name.padded(14)) \(s.status)")
            }
        }
    } catch {
        print("GitLab request or response decoding failed.")
    }
}

extension String {
    func padded(_ n: Int) -> String {
        count >= n ? self : self + String(repeating: " ", count: n - count)
    }
}

await check()
