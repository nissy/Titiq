// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// Review records for state lint findings (#363). Each finding the base does
// not have needs one: the State-Review trailers of the newest commit since
// the base that has any, one "<id> keep: <reason>" per finding, or "none"
// alone when there is nothing to review. The id covers the rule, where the
// finding is and the syntax it rests on, so a record for one finding cannot
// pass another and a changed finding needs a new record.
import CryptoKit
import Foundation

struct ReviewLedger {
    private(set) var ids: [String] = []
    private var seen: [String: Int] = [:]

    // One id per finding: the same finding twice gets two.
    mutating func id(_ rule: String, _ subject: String, _ basis: String) -> String {
        let key = [rule, subject, basis].joined(separator: "\n")
        seen[key, default: 0] += 1
        let digest = SHA256.hash(data: Data((key + "\n\(seen[key]!)").utf8))
        let id = String(digest.map { String(format: "%02x", $0) }.joined().prefix(12))
        ids.append(id)
        return id
    }

    // Matches the records with the findings: each finding has one, each
    // record names one. Returns the problems and how many were reviewed.
    func check(_ reviews: [String]) -> ([String], Int) {
        var problems = [String]()
        var open = Set(ids)
        for record in reviews == ["none"] ? [] : reviews {
            let id = String(record.prefix(12))
            let reason = record.dropFirst(12)
            guard id.count == 12, id.allSatisfy({ "0123456789abcdef".contains($0) }),
                  reason.hasPrefix(" keep: "),
                  !reason.dropFirst(7).trimmingCharacters(in: .whitespaces).isEmpty else {
                problems.append("error: a State-Review record not as <id> keep: <reason>, or none alone: \(record)")
                continue
            }
            if open.remove(id) == nil {
                problems.append("error: a State-Review record for no finding to review: \(id)")
            }
        }
        for id in open.sorted() {
            problems.append("error: finding \(id) has no State-Review record in the newest commit with any")
        }
        return (problems, ids.count - open.count)
    }
}
