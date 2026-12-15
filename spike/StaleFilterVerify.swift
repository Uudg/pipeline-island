import Foundation

guard let gitlab = LiveGitLab() else { exit(1) }

let query = """
query {
  projects(membership: true, first: 30, sort: "latest_activity_desc") {
    nodes {
      fullPath
      pipelines(first: 3) {
        nodes { iid status finishedAt duration user { username } }
      }
    }
  }
}
"""

guard let (code, data) = try? await gitlab.request(query), code == 200,
      let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let result = payload["data"] as? [String: Any],
      let projects = result["projects"] as? [String: Any],
      let nodes = projects["nodes"] as? [[String: Any]] else {
    print("query failed"); exit(1)
}

// The app's linger windows.
let finishedLinger: TimeInterval = 30
let failedLinger: TimeInterval = 600
let activeStates = ["CREATED", "PENDING", "RUNNING", "WAITING_FOR_RESOURCE", "PREPARING"]

let iso = ISO8601DateFormatter()
iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
let isoPlain = ISO8601DateFormatter()

@MainActor
func parse(_ s: String?) -> Date? {
    guard let s else { return nil }
    return iso.date(from: s) ?? isoPlain.date(from: s)
}

let now = Date()
var total = 0, shownOld = 0, shownNew = 0
var oldRows: [String] = [], newRows: [String] = []

for proj in nodes {
    let path = proj["fullPath"] as? String ?? "?"
    let pls = ((proj["pipelines"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []
    for p in pls {
        total += 1
        let status = p["status"] as? String ?? "?"
        let iid = p["iid"] as? String ?? "?"
        let isActive = activeStates.contains(status)
        let finished = parse(p["finishedAt"] as? String)
        let age = finished.map { now.timeIntervalSince($0) }

        // OLD behaviour: failures with no observed finish stayed FOREVER.
        let oldShown = isActive || status == "FAILED"
        // NEW behaviour: judged on real finishedAt.
        var newShown = isActive
        if !isActive, let age {
            newShown = status == "FAILED" ? age < failedLinger : age < finishedLinger
        }

        if oldShown {
            shownOld += 1
            let days = age.map { Int($0 / 86400) } ?? -1
            oldRows.append("  \(path) #\(iid) \(status) — finished \(days)d ago")
        }
        if newShown { shownNew += 1; newRows.append("  \(path) #\(iid) \(status)") }
    }
}

print("total pipelines fetched: \(total)\n")
print("OLD filter would show \(shownOld):")
oldRows.forEach { print($0) }
print("\nNEW filter shows \(shownNew):")
if newRows.isEmpty { print("  (none — nothing running, nothing recently finished)") }
newRows.forEach { print($0) }
print("\n=> removed \(shownOld - shownNew) stale row(s) from the island")
