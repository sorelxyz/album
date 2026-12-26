import Foundation

/// Back-off between upload attempts: `min(5 s × 2^attempt, 3600 s) × (1 + jitter)`, jitter in ±20 %.
public enum RetryPolicy {
    public static let baseDelay: TimeInterval = 5
    public static let maxDelay: TimeInterval = 3600

    public static func delay(attempt: Int, jitter: Double = .random(in: -0.2...0.2)) -> TimeInterval {
        let attempt = max(0, attempt)
        // 5 × 2^10 > 3600, so larger exponents only risk overflow.
        let raw = attempt >= 10 ? maxDelay : baseDelay * Double(1 << attempt)
        return min(raw, maxDelay) * (1 + jitter)
    }
}
