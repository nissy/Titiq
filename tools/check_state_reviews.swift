// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// What the state lint asks to review, and the review records (#363). Each
// finding the base does not have needs a record: the State-Review trailers of the newest commit since
// the base that has any, one "<id> keep: <reason>" per finding, or "none"
// alone when there is nothing to review. The id covers the rule, where the
// finding is and the syntax it rests on, so a record for one finding cannot
// pass another and a changed finding needs a new record.
import CryptoKit
import Foundation

struct ReviewLedger {
    private var seen: [String: Int] = [:]

    // One id per finding: the same finding twice gets two.
    mutating func id(_ rule: String, _ subject: String, _ basis: String) -> String {
        let key = [rule, subject, basis].joined(separator: "\n")
        seen[key, default: 0] += 1
        let digest = SHA256.hash(data: Data((key + "\n\(seen[key]!)").utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(12))
    }
}

extension Inventory {
    // The findings the base does not have, with their review ids. A finding
    // matches one at the base with the same rule, subject and syntax, so the
    // order of lines and moving them do not matter, and a changed or added
    // line is a finding of its own.
    func pending(against base: Inventory) -> [(id: String, text: String)] {
        var found = [(id: String, text: String)]()
        var ledger = ReviewLedger()
        func warn(_ site: Site, _ rule: String, _ subject: String, _ text: String) {
            let id = ledger.id(rule, subject, site.basis)
            found.append((id, "\(site.location): warning: \(text) [review \(id)]"))
        }
        for (key, sites) in findings.sorted(by: { ($0.key.rule, $0.key.subject) < ($1.key.rule, $1.key.subject) }) {
            var prior = base.findings[key]?.map(\.basis) ?? []
            for site in sites {
                if let index = prior.firstIndex(of: site.basis) {
                    prior.remove(at: index)
                } else {
                    warn(site, key.rule, key.subject, "\(key.rule) \(key.subject)")
                }
            }
        }
        for (tokens, sites) in copies where sites.count > 1 {
            let prior = base.copies[tokens] ?? []
            var known = prior.map { $0.file + ":" + $0.scope }
            let added = sites.filter { site in
                guard let index = known.firstIndex(of: site.file + ":" + site.scope) else { return true }
                known.remove(at: index)
                return false
            }
            // A rename alone does not increase the number of copies.
            guard sites.count > prior.count, let first = sites.first else { continue }
            for site in added.suffix(sites.count - max(1, prior.count)) {
                let other = sites.first { $0.location != site.location } ?? first
                warn(site, "duplicate-body", "\(site.file) \(site.scope)",
                     "duplicate-body \(site.scope) also at \(other.location)")
            }
        }
        return found
    }

    // Records are read from commits, so a finding must be committed too:
    // each one here must also be found at HEAD.
    func compare(with base: Inventory, head: Inventory, reviews: [String]) {
        let found = pending(against: base)
        var committed = head.pending(against: base).map(\.id)
        var uncommitted = [String]()
        for (id, _) in found {
            if let index = committed.firstIndex(of: id) {
                committed.remove(at: index)
            } else {
                uncommitted.append("error: finding \(id) is not committed; commit it, then record it")
            }
        }
        let (problems, reviewed) = check(reviews, against: found.map(\.id))
        unreviewed = uncommitted + problems
        for message in found.map(\.text).sorted() + unreviewed + errors.sorted() { print(message) }
        print("State lint: \(errors.count) error(s), \(found.count) item(s) to review, \(reviewed) reviewed")
    }

    // Matches the records with the findings: each finding has one, each
    // record names one. Returns the problems and how many were reviewed.
    func check(_ reviews: [String], against ids: [String]) -> ([String], Int) {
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
