/// Who is served first. ``critical`` precedes everything; the rest share by weight.
public struct Priority: Hashable, Sendable {
    /// Served before all weighted work. Meant for signing preparation and submission only.
    public static let critical = Priority(name: "critical", weight: nil)

    /// Used when the caller sets none. Weighs 16.
    public static let standard = Priority(name: "standard", weight: 16)

    /// Identifies the priority in logs and reports.
    public let name: String
    /// Relative share of a rate scope's cost; `nil` for ``critical``.
    let weight: Double?

    /// A priority that shares each rate scope's cost with the others in proportion to `weight`.
    ///
    /// Priorities are equal only if both name and weight match.
    public static func weighted(_ name: String, _ weight: Double) -> Priority {
        precondition(weight.isFinite && weight > 0)
        return Priority(name: name, weight: weight)
    }

    private init(name: String, weight: Double?) {
        self.name = name
        self.weight = weight
    }

    package var isCritical: Bool {
        weight == nil
    }
}
