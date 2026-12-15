import RequestPool

/// What the checkpoint compares.
package struct Report: Sendable {
    package struct Waits: Sendable {
        package let count: Int
        package let max: Double
        package let median: Double
        package let p95: Double

        init(_ waits: [Double]) {
            let sorted = waits.sorted()
            count = sorted.count
            max = sorted.last ?? 0
            median = Self.percentile(0.5, of: sorted)
            p95 = Self.percentile(0.95, of: sorted)
        }

        private static func percentile(_ share: Double, of sorted: [Double]) -> Double {
            guard !sorted.isEmpty else {
                return 0
            }

            return sorted[min(sorted.count - 1, Int((Double(sorted.count) * share).rounded(.up)) - 1)]
        }
    }

    /// Time a request held its slot, in seconds since the start of the report.
    private struct Run: Sendable {
        let end: Double
        let isExtra: Bool
        let start: Double
    }

    /// Admitted cost by priority name.
    package private(set) var cost: [String: Double] = [:]
    package let duration: Double
    /// Waits by index of the source in the workload.
    package private(set) var sourceWaits: [Int: Waits] = [:]
    package private(set) var waits: [String: Waits] = [:]
    private let admissions: [SchedulerCore.Admission]
    private let log: [RequestLog]
    private let runs: [Run]

    /// Covers admissions from `start` to `end`.
    package init<S>(_ simulation: Simulation<S>, from start: Duration = .zero, to end: Duration) {
        let log = simulation.log.filter { $0.admission.time >= start && $0.admission.time <= end }
        admissions = log.map(\.admission)
        self.log = log
        runs = simulation.log.map {
            Run(
                end: (min($0.finishedAt, end) - start) / .seconds(1),
                isExtra: $0.admission.isExtraSlot,
                start: Swift.max(0, ($0.admission.time - start) / .seconds(1))
            )
        }

        duration = (end - start) / .seconds(1)

        for (name, group) in Dictionary(grouping: admissions, by: \.request.priority.name) {
            cost[name] = group.reduce(0) { $0 + $1.cost }
            waits[name] = Waits(group.map { $0.wait / .seconds(1) })
        }

        for (index, group) in Dictionary(grouping: log, by: \.sourceIndex) {
            sourceWaits[index] = Waits(group.map { $0.admission.wait / .seconds(1) })
        }
    }

    package var totalCost: Double {
        cost.values.reduce(0, +)
    }

    package var weightedShare: Double {
        totalCost == 0 ? 0 : 1 - (cost[Priority.critical.name] ?? 0) / totalCost
    }

    package func share(_ name: String) -> Double {
        totalCost == 0 ? 0 : (cost[name] ?? 0) / totalCost
    }

    package func rateUse(perSecond: Double) -> Double {
        totalCost / (perSecond * duration)
    }

    package func slotUse(count: Int, isExtra: Bool) -> Double {
        runs
            .filter { $0.isExtra == isExtra && $0.end > $0.start }
            .reduce(0) { $0 + $1.end - $1.start } / (Double(count) * duration)
    }

    /// Waits of one source's requests that arrived while at least `count` others were running.
    package func waits(ofSource index: Int, whenBusy count: Int) -> Waits {
        let arrivals = log.filter { $0.sourceIndex == index }.filter { completion in
            let time = completion.admission.queuedAt
            return log.count { $0.admission.time < time && $0.finishedAt > time } >= count
        }

        return Waits(arrivals.map { $0.admission.wait / .seconds(1) })
    }

    /// The most weighted cost admitted while a critical request waited.
    package var largestWeightedCostAhead: Double {
        var largest = 0.0

        for (index, admission) in admissions.enumerated() where admission.request.priority.isCritical {
            let ahead = admissions[..<index].reversed().prefix { $0.time > admission.queuedAt }
            largest = max(largest, ahead.reduce(0) { $0 + ($1.request.priority.isCritical ? 0 : $1.cost) })
        }

        return largest
    }

    /// The most that requests matching `isCounted` ever fell behind `target` of admitted cost, over any interval.
    package func largestShortfall(target: Double, where isCounted: (Priority) -> Bool) -> Double {
        var balance = 0.0
        var peak = 0.0
        var shortfall = 0.0

        for admission in admissions {
            balance += (isCounted(admission.request.priority) ? admission.cost : 0) - target * admission.cost
            peak = max(peak, balance)
            shortfall = max(shortfall, peak - balance)
        }

        return shortfall
    }
}
