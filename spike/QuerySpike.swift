import Foundation

guard let gitlab = LiveGitLab() else { exit(1) }

let Q = """
query {
  projects(membership: true, first: 30, sort: "latest_activity_desc") {
    nodes {
      fullPath
      pipelines(first: 3) {
        nodes {
          iid status ref source duration startedAt finishedAt
          detailedStatus { text }
          stages { nodes { name status } }
          user { username }
        }
      }
    }
  }
}
"""

print("=== project-centric pipeline query ===")
let t0 = Date()
guard let (code, payload) = try? await gitlab.request(Q) else {
    print("GitLab request failed.")
    exit(1)
}
print("HTTP \(code) in \(Int(Date().timeIntervalSince(t0) * 1000))ms")
guard code == 200, let r = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
      r["errors"] == nil else {
    print("GitLab query failed.")
    exit(1)
}
let data = r["data"] as? [String: Any]
let projects = ((data?["projects"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []
print("projects returned: \(projects.count)\n")

var totalPipelines = 0, active = 0
for p in projects {
    let path = p["fullPath"] as? String ?? "?"
    let pls = ((p["pipelines"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []
    if pls.isEmpty { continue }
    print("\(path)")
    for pl in pls {
        totalPipelines += 1
        let st = pl["status"] as? String ?? "?"
        if st == "RUNNING" || st == "PENDING" || st == "CREATED" { active += 1 }
        let iid = pl["iid"] as? String ?? "?"
        let ref = pl["ref"] as? String ?? "?"
        let dur = pl["duration"] as? Int
        let stages = ((pl["stages"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []
        let stageStr = stages.map { "\($0["name"] as? String ?? "?"):\(($0["status"] as? String ?? "?").lowercased())" }
                             .joined(separator: " ")
        print("   #\(iid) [\(st)] \(ref) \(dur.map { "\($0)s" } ?? "-")")
        if !stageStr.isEmpty { print("        \(stageStr)") }
    }
}
print("\n=== totals: \(totalPipelines) pipelines, \(active) active ===")
print(totalPipelines > 0
    ? "=> CORRECT QUERY CONFIRMED — this is what the island polls."
    : "=> still empty; query needs another pass.")
