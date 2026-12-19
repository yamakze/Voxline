import Foundation
import Synchronization

/// Shared HTTP backoff calculation; each operation owns retry eligibility and its attempt limit.
enum HTTPRetryDelay {
    static let transientStatuses: Set<Int> = [408, 429, 500, 502, 503, 504]
    private static let httpDateFormatter = Mutex<DateFormatter>({
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        return formatter
    }())

    static func seconds(retryAfter: String?, attempt: Int, now: Date = .now, jitter: Double = 0) -> TimeInterval {
        if let value = retryAfter?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if !value.isEmpty, value.allSatisfy({ $0.isASCII && $0.isNumber }),
               let seconds = Double(value), seconds.isFinite { return seconds }
            if let date = httpDateFormatter.withLock({ $0.date(from: value) }) {
                return max(0, date.timeIntervalSince(now))
            }
        }
        return [5.0, 15.0, 45.0][min(max(attempt - 1, 0), 2)] * (1 + jitter * 0.2)
    }
}
