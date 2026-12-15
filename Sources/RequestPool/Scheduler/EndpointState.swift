/// Slots and streams of one endpoint.
struct EndpointState {
    enum Slot: Sendable {
        case extra
        case opening
        case openStream
        case ordinary
    }

    /// Ordinary slots critical work takes before one goes to weighted work of another scope.
    static let slotsPerTurn = 4

    let policy: EndpointPolicy
    private(set) var extraInUse = 0
    private(set) var openStreams = 0
    private(set) var openingStreams = 0
    private(set) var ordinaryInUse = 0

    /// Ordinary slots taken by critical work while weighted work of other scopes waited.
    var slotCredit = 0
    /// When `slotCredit` became a full turn.
    var turnSince: Time?
    /// Scope whose critical work earned the slot credit last.
    var turnEarner: ScopeId?

    init(policy: EndpointPolicy) {
        self.policy = policy
    }

    var freeExtra: Int {
        policy.criticalSlots - extraInUse
    }

    var freeOpening: Int {
        policy.openingStreams - openingStreams
    }

    var freeOrdinary: Int {
        policy.slots - ordinaryInUse
    }

    mutating func clearTurn() {
        slotCredit = 0
        turnEarner = nil
        turnSince = nil
    }

    mutating func release(_ slot: Slot) {
        change(slot, by: -1)
    }

    mutating func take(_ slot: Slot) {
        change(slot, by: 1)
    }

    private mutating func change(_ slot: Slot, by delta: Int) {
        switch slot {
        case .extra: extraInUse += delta
        case .opening: openingStreams += delta
        case .openStream: openStreams += delta
        case .ordinary: ordinaryInUse += delta
        }
    }
}
