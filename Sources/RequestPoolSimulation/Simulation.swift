import RequestPool

/// A stream of similar requests.
package struct Source: Sendable {
    package enum Arrival: Sendable {
        /// Keeps this many requests waiting at all times.
        case backlog(Int)
        /// Runs of requests starting at the given times; each request waits for the previous reply.
        case chains(starts: [Duration], length: Int)
        case times([Duration])
    }

    package var arrival: Arrival
    package var costs: [Double]
    /// Seconds from admission to reply.
    package var latency: ClosedRange<Double>
    package var request: ScheduledRequest
    /// Share of waiting requests cancelled before admission, for randomized runs.
    package var cancelledShare: Double

    package init(
        _ request: ScheduledRequest,
        _ arrival: Arrival,
        costs: [Double] = [1],
        latency: ClosedRange<Double>,
        cancelledShare: Double = 0
    ) {
        self.arrival = arrival
        self.cancelledShare = cancelledShare
        self.costs = costs
        self.latency = latency
        self.request = request
    }
}

/// One admitted request.
package struct RequestLog: Sendable {
    package let admission: SchedulerCore.Admission
    package let finishedAt: Duration
    package let sourceIndex: Int
}

/// Runs a workload against a scheduler in virtual time.
///
/// Each source draws costs and latencies from its own generator, so its n-th request is the same whatever the
/// scheduler does with it.
package struct Simulation<Scheduler: SimulatedScheduler> {
    /// The server's answer to a request, decided when it is due.
    package typealias Reply = (SchedulerCore.Admission, Duration) -> AttemptOutcome

    private enum Event {
        case arrive(source: Int, remaining: Int)
        case cancel(Int)
        case finish(SchedulerCore.Admission)
    }

    private struct Entry {
        let event: Event
        let order: Int
        let time: Duration
    }

    private struct Job {
        let latency: Duration
        let remaining: Int
        let source: Int
    }

    package private(set) var log: [RequestLog] = []
    package private(set) var scheduler: Scheduler
    private var entries: [Entry] = []
    private var generators: [SeededGenerator]
    private var jobs: [Int: Job] = [:]
    private var order = 0
    private let reply: Reply
    private let sources: [Source]

    package init(
        scheduler: Scheduler,
        sources: [Source],
        seed: UInt64 = 1,
        reply: @escaping Reply = { _, _ in .success }
    ) {
        self.reply = reply
        self.scheduler = scheduler
        self.sources = sources
        generators = sources.indices.map { SeededGenerator(seed: seed &* 1000 &+ UInt64($0)) }
    }

    /// Starts the sources and runs until `end`.
    package mutating func run(from start: Duration = .zero, until end: Duration) {
        for (index, source) in sources.enumerated() {
            switch source.arrival {
            case let .backlog(depth):
                (0 ..< depth).forEach { _ in push(.arrive(source: index, remaining: 0), at: start) }
            case let .chains(starts, length):
                starts.forEach { push(.arrive(source: index, remaining: length - 1), at: $0) }
            case let .times(times):
                times.forEach { push(.arrive(source: index, remaining: 0), at: $0) }
            }
        }

        resume(until: end)
    }

    /// Continues after ``run(until:)``.
    package mutating func resume(until end: Duration) {
        while true {
            let next = entries.first?.time
            let wake = scheduler.nextWake()

            guard let now = [next, wake].compactMap({ $0 }).min(), now <= end else {
                return
            }

            while let entry = entries.first, entry.time == now {
                entries.removeFirst()
                handle(entry.event, at: now)
            }

            while true {
                let admissions = scheduler.nextAdmissions(at: now)

                guard !admissions.isEmpty else {
                    break
                }

                admissions.forEach { start($0, at: now) }
            }
        }
    }

    private mutating func handle(_ event: Event, at now: Duration) {
        switch event {
        case let .arrive(source, remaining):
            arrive(source: source, remaining: remaining, at: now)

        case let .cancel(id):
            // Admitted requests are already out of `jobs`.
            guard let job = jobs.removeValue(forKey: id) else {
                return
            }

            scheduler.drop(id, at: now)
            refill(job.source, at: now)

        case let .finish(admission):
            scheduler.finish(admission.id, reply(admission, now), at: now)
        }
    }

    private mutating func arrive(source index: Int, remaining: Int, at now: Duration) {
        let source = sources[index]
        var request = source.request
        request.cost = source.costs.randomElement(using: &generators[index]) ?? 1
        let latency = generators[index].seconds(source.latency)
        let cancelDraw = Double.random(in: 0 ..< 1, using: &generators[index])
        let cancelDelay = generators[index].seconds(0 ... 5)

        guard let id = scheduler.enqueue(request, at: now) else {
            return
        }

        jobs[id] = Job(latency: latency, remaining: remaining, source: index)

        if cancelDraw < source.cancelledShare {
            push(.cancel(id), at: now + cancelDelay)
        }
    }

    private mutating func refill(_ source: Int, at now: Duration) {
        if case .backlog = sources[source].arrival {
            arrive(source: source, remaining: 0, at: now)
        }
    }

    private mutating func start(_ admission: SchedulerCore.Admission, at now: Duration) {
        guard let job = jobs.removeValue(forKey: admission.id) else {
            return
        }

        let end = now + job.latency
        log.append(RequestLog(admission: admission, finishedAt: end, sourceIndex: job.source))
        push(.finish(admission), at: end)

        if job.remaining > 0 {
            push(.arrive(source: job.source, remaining: job.remaining - 1), at: end)
        }

        refill(job.source, at: now)
    }

    private mutating func push(_ event: Event, at time: Duration) {
        order += 1
        let entry = Entry(event: event, order: order, time: time)
        var low = 0
        var high = entries.count

        while low < high {
            let middle = (low + high) / 2

            if (entries[middle].time, entries[middle].order) < (time, order) {
                low = middle + 1
            } else {
                high = middle
            }
        }

        entries.insert(entry, at: low)
    }
}
