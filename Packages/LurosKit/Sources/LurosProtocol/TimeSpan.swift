/// A span of time that compiles on iOS 15.
///
/// `Duration` and `Task.sleep(for:)` need iOS 16, so keep the
/// seconds-based call sites and store only the nanoseconds
/// `Task.sleep(nanoseconds:)` actually consumes.
public struct TimeSpan: Sendable, Equatable, CustomStringConvertible {
    public let nanoseconds: UInt64

    private init(nanoseconds: UInt64) {
        self.nanoseconds = nanoseconds
    }

    public static let zero = TimeSpan(nanoseconds: 0)

    public var description: String {
        "\(Double(nanoseconds) / 1_000_000_000) seconds"
    }

    public static func seconds(_ value: Double) -> TimeSpan {
        TimeSpan(nanoseconds: UInt64(max(0, value) * 1_000_000_000))
    }

    public static func milliseconds(_ value: Double) -> TimeSpan {
        TimeSpan(nanoseconds: UInt64(max(0, value) * 1_000_000))
    }

    public static func microseconds(_ value: Double) -> TimeSpan {
        TimeSpan(nanoseconds: UInt64(max(0, value) * 1_000))
    }

    public static func nanoseconds(_ value: UInt64) -> TimeSpan {
        TimeSpan(nanoseconds: value)
    }
}
