import Foundation
import RequestPool
import RequestPoolSimulation

/// Results of several seeds: the worst waits and shortfalls, and the mean of everything else.
struct Row {
    let label: String
    let reports: [Report]
    let workload: Workload
    /// Index of the source whose waits count as submissions; all critical requests if `nil`.
    let submissions: Int?
    var lostCredit = 0.0

    var columns: [String] {
        let limit = workload.policy.limit?.perSecond ?? 1
        let waits = reports.compactMap { report in
            submissions.map { report.sourceWaits[$0] } ?? report.waits["critical"]
        }

        return [
            label,
            seconds(waits.map(\.p95).max()),
            seconds(waits.map(\.max).max()),
            seconds(reports.compactMap { $0.waits["balances"]?.p95 }.max()),
            percent(reports.map(\.weightedShare)),
            percent(reports.map { $0.share("backfill") }),
            percent(reports.map { $0.rateUse(perSecond: limit) }),
            percent(reports.map { $0.slotUse(count: 6, isExtra: false) }),
            percent(reports.map { $0.slotUse(count: 2, isExtra: true) }),
            number(reports.map { $0.largestShortfall(target: 0.2) { !$0.isCritical } }.max()),
            number(reports.map { $0.largestShortfall(target: 1 / 270) { $0 == .backfill } }.max()),
            number(reports.map(\.largestWeightedCostAhead).max()),
            number(lostCredit)
        ]
    }

    private func number(_ value: Double?) -> String {
        value.map { String(format: "%.1f", $0) } ?? "–"
    }

    private func percent(_ values: [Double]) -> String {
        String(format: "%.1f%%", values.reduce(0, +) / Double(values.count) * 100)
    }

    private func seconds(_ value: Double?) -> String {
        value.map { String(format: "%.2f s", $0) } ?? "–"
    }
}

let header = [
    "Rule", "Submission p95", "Submission max", "Balance p95", "Weighted share", "Backfill share", "Rate used",
    "Ordinary slots used", "Extra slots used", "Weighted shortfall", "Backfill shortfall",
    "Weighted cost ahead of a submission", "Credit lost"
]
let seeds: [UInt64] = [1, 2, 3]
let workloads: [(make: (UInt64) -> Workload, submissions: Int?)] = [
    ({ .fiveAccounts(mixedCosts: false, seed: $0) }, nil),
    ({ .fiveAccounts(mixedCosts: true, seed: $0) }, nil),
    ({ _ in .saturated(mixedCosts: false) }, nil),
    ({ _ in .saturated(mixedCosts: true) }, nil),
    ({ .slowOrdinarySlots(seed: $0) }, 2),
    ({ .allSlotsBusy(seed: $0) }, 2)
]

func line(_ columns: [String]) -> String {
    "| " + columns.joined(separator: " | ") + " |"
}

for (make, submissions) in workloads {
    let variants = seeds.map(make)
    let start = Duration.seconds(60)
    print("\n### \(variants[0].name)\n")
    print(line(header))
    print(line(header.map { _ in "---" }))

    for rule in [CreditCapRule.qualifyShare, .limitCritical] {
        let runs = zip(variants, seeds).map { $0.run(rule, seed: $1) }
        let row = Row(
            label: rule.rawValue,
            reports: zip(runs, variants).map { Report($0, from: start, to: $1.duration) },
            workload: variants[0],
            submissions: submissions,
            lostCredit: runs.reduce(0) { $0 + $1.scheduler.lostCredit.values.reduce(0, +) } / Double(seeds.count)
        )

        print(line(row.columns))
    }

    let gates = zip(variants, seeds).compactMap { $0.runRateGate(seed: $1) }
    let today = Row(
        label: "today's RateGate",
        reports: zip(gates, variants).map { Report($0, from: start, to: $1.duration) },
        workload: variants[0],
        submissions: submissions
    )

    print(line(today.columns))
}
