/// One rate scope's token bucket and its recovery after throttling.
package struct RateBudget: Sendable {
    enum Tuning {
        static let defaultPause = Duration.seconds(1)
        static let evidenceShare = 0.9
        static let floorPause = Duration.seconds(30)
        static let initialQuiet = Duration.seconds(30)
        static let maxPause = Duration.seconds(600)
        static let maxQuiet = Duration.seconds(600)
        static let measureWindow = Duration.seconds(5)
        static let minimumStep = Duration.seconds(15)
        static let minimumSuccesses = 3
        static let slotLimitedSteps = 2
        static let stepFactor = 1.25
        /// Evidence spoiled by idle time is discarded after this long.
        static let window = Duration.seconds(60)
    }

    /// A trial of a higher rate. Covers only requests admitted since `start`.
    package struct Step: Equatable, Sendable {
        package fileprivate(set) var start: Time
        fileprivate var startTokens: Double
        fileprivate var successCost = 0.0
        fileprivate var successes = 0
        /// Budget lost at a full bucket while an eligible request had no slot.
        fileprivate var unusedForSlots = 0.0
        /// Budget lost at a full bucket for lack of demand.
        fileprivate var unusedIdle = 0.0
        /// Whether the rate, rather than a slot, ever held a request back.
        var wasRateHeld = false
    }

    package let policy: RatePolicy
    package private(set) var pausedUntil: Time = .zero
    /// Highest rate shown to work since the last cut.
    package private(set) var provenRate: Double
    /// `nil` while only slots limit the scope.
    package private(set) var rate: Double?
    package private(set) var step: Step?
    package private(set) var tokens: Double

    /// Cost of an eligible request that has no free slot, if any. Set by the scheduler after each pass.
    var slotBlockedCost: Double?

    private var admissions: [(time: Time, cost: Double)] = []
    /// The last cut or step. Replies to earlier requests are late.
    private var changedAt: Time = .zero
    private var floorStrikes = 0
    private var nextStepAt: Time = .zero
    private var quiet = Tuning.initialQuiet
    private var slotLimitedSteps = 0
    private var updatedAt: Time

    init(policy: RatePolicy, now: Time) {
        self.policy = policy
        provenRate = policy.limit?.perSecond ?? .infinity
        rate = policy.limit?.perSecond
        tokens = policy.limit?.burst ?? 0
        updatedAt = now
    }

    package var burst: Double {
        guard let rate else {
            return .infinity
        }

        guard let limit = policy.limit else {
            return max(policy.largestCost, rate)
        }

        return max(policy.largestCost, limit.burst * rate / limit.perSecond)
    }

    /// Whether the scope runs below its normal rate.
    package var isThrottled: Bool {
        rate != policy.limit?.perSecond || step != nil
    }

    /// When the next step up is due, unless one is running or the rate is already normal.
    var stepDue: Time? {
        isThrottled && step == nil ? max(nextStepAt, pausedUntil) : nil
    }

    func canAfford(_ cost: Double) -> Bool {
        rate == nil || tokens + 1e-9 >= cost
    }

    func isPaused(at now: Time) -> Bool {
        pausedUntil > now
    }

    /// Time until `cost` is affordable; `nil` if it already is.
    func wait(for cost: Double) -> Duration? {
        guard let rate, !canAfford(cost) else {
            return nil
        }

        return .roundedUp(seconds: (cost - tokens) / rate)
    }

    // MARK: - Events

    mutating func advance(to now: Time) {
        refill(to: now)

        guard let due = stepDue, now >= due else {
            return
        }

        startStep(at: now)
    }

    mutating func admit(cost: Double, at now: Time) {
        guard rate == nil else {
            tokens -= cost
            return
        }

        admissions.append((now, cost))
        admissions.removeAll { now - $0.time > Tuning.measureWindow }
    }

    /// Returns the cost of a request that was admitted but never sent.
    mutating func refund(_ cost: Double) {
        tokens = min(burst, tokens + cost)
    }

    mutating func recordQuotaError(retryAfter: Duration?, admittedAt: Time, now: Time) {
        refill(to: now)

        guard admittedAt >= changedAt else {
            pause(until: now + (retryAfter ?? Tuning.defaultPause))
            return
        }

        var pause = Tuning.defaultPause

        if provenRate <= policy.floor || rate.map({ $0 <= policy.floor }) == true {
            pause = min(Tuning.floorPause * (1 << min(floorStrikes, 10)), Tuning.maxPause)
            floorStrikes += 1
        }

        if step == nil {
            rate = reducedRate(at: now)
            provenRate = rate ?? provenRate
        } else {
            rate = provenRate
            quiet = min(quiet * 2, Tuning.maxQuiet)
            step = nil
        }

        admissions = []
        changedAt = now
        slotLimitedSteps = 0
        tokens = 0
        self.pause(until: now + (retryAfter ?? pause))
    }

    mutating func recordSuccess(cost: Double, admittedAt: Time, now: Time) {
        refill(to: now)

        guard admittedAt >= changedAt else {
            return
        }

        floorStrikes = 0

        guard let step, admittedAt >= step.start else {
            return
        }

        self.step?.successCost += cost
        self.step?.successes += 1
        evaluateStep(at: now)
    }

    mutating func noteRateHeld() {
        step?.wasRateHeld = true
    }

    mutating func restorePause(until time: Time, now: Time) {
        pause(until: time)
        updatedAt = max(updatedAt, now)
    }

    // MARK: - Private

    /// Half the current rate, or half the measured one if none was set. Never above what just failed.
    private func reducedRate(at now: Time) -> Double {
        if let rate {
            return min(rate, max(policy.floor, rate / 2))
        }

        let recent = admissions.filter { now - $0.time <= Tuning.measureWindow }.reduce(0) { $0 + $1.cost }
        let measured = recent / Tuning.measureWindow.inSeconds

        guard measured > 0 else {
            return policy.floor
        }

        return min(measured, max(policy.floor, measured / 2))
    }

    private mutating func pause(until time: Time) {
        pausedUntil = max(pausedUntil, time)
        updatedAt = max(updatedAt, pausedUntil)
        nextStepAt = max(nextStepAt, pausedUntil + quiet)

        // A step doesn't run through a pause.
        if let step, step.start < pausedUntil {
            restartWindow(at: pausedUntil)
        }
    }

    private mutating func refill(to now: Time) {
        guard now > updatedAt else {
            return
        }

        let elapsed = now - updatedAt
        updatedAt = now

        guard let rate else {
            return
        }

        let filled = tokens + rate * elapsed.inSeconds
        let lost = max(0, filled - burst)
        tokens = min(burst, filled)

        if slotBlockedCost == nil {
            step?.unusedIdle += lost
        } else {
            step?.unusedForSlots += lost
        }
    }

    private mutating func startStep(at now: Time) {
        guard let current = rate else {
            return
        }

        rate = min(policy.limit?.perSecond ?? .infinity, current * Tuning.stepFactor)
        changedAt = now
        step = Step(start: now, startTokens: tokens)
    }

    private mutating func restartWindow(at time: Time) {
        step = Step(start: time, startTokens: tokens)
    }

    private mutating func evaluateStep(at now: Time) {
        guard let step, let rate else {
            return
        }

        let elapsed = now - step.start

        guard elapsed >= Tuning.minimumStep, step.successes >= Tuning.minimumSuccesses else {
            return
        }

        let needed = Tuning.evidenceShare * (step.startTokens + rate * elapsed.inSeconds)
        let waitingForSlot = slotBlockedCost.map { tokens + 1e-9 >= $0 } == true ? tokens : 0

        if step.successCost >= needed {
            provenRate = rate
            slotLimitedSteps = 0
        } else if step.successCost + step.unusedForSlots + waitingForSlot >= needed {
            provenRate = max(provenRate, min(rate, step.successCost / elapsed.inSeconds))
            slotLimitedSteps = step.wasRateHeld ? 0 : slotLimitedSteps + 1
        } else {
            if elapsed >= Tuning.window, step.unusedIdle + step.startTokens > (1 - Tuning.evidenceShare) * needed {
                restartWindow(at: now)
            }

            return
        }

        quiet = Tuning.initialQuiet
        finishStep(at: now)
    }

    private mutating func finishStep(at now: Time) {
        step = nil

        if let limit = policy.limit {
            guard let rate, rate < limit.perSecond else {
                provenRate = limit.perSecond
                return
            }
        } else if slotLimitedSteps >= Tuning.slotLimitedSteps {
            provenRate = .infinity
            rate = nil
            slotLimitedSteps = 0
            tokens = 0
            return
        }

        startStep(at: now)
    }
}
