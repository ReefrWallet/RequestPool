import RequestPool

/// What the simulation needs from a scheduler, so today's pacing can run the same workload.
package protocol SimulatedScheduler {
    mutating func drop(_ id: Int, at time: Duration)
    mutating func enqueue(_ request: ScheduledRequest, at time: Duration) -> Int?
    mutating func finish(_ id: Int, _ outcome: AttemptOutcome, at time: Duration)
    mutating func nextAdmissions(at time: Duration) -> [SchedulerCore.Admission]
    func nextWake() -> Duration?
}

extension SchedulerCore: SimulatedScheduler {
    package mutating func drop(_ id: Int, at time: Duration) {
        cancel(id, at: time)
    }

    package mutating func enqueue(_ request: ScheduledRequest, at time: Duration) -> Int? {
        try? enqueue(request, at: time, notBefore: .zero, waitLimit: nil).get()
    }

    package mutating func nextAdmissions(at time: Duration) -> [Admission] {
        advance(to: time).admitted
    }
}
