import Foundation

enum WorkoutDurationFormatting {
    static func clock(_ seconds: TimeInterval) -> String {
        let safeSeconds = seconds.isFinite ? min(max(0, seconds), Double(Int.max / 2)) : 0
        let wholeSeconds = Int(safeSeconds)
        let hours = wholeSeconds / 3600
        let minutes = (wholeSeconds % 3600) / 60
        let remainder = wholeSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainder)
        }
        return String(format: "%d:%02d", minutes, remainder)
    }

    static func summary(_ seconds: TimeInterval) -> String {
        let safeSeconds = seconds.isFinite ? min(max(0, seconds), Double(Int.max / 2)) : 0
        let wholeSeconds = Int(safeSeconds)
        let hours = wholeSeconds / 3600
        let minutes = (wholeSeconds % 3600) / 60
        if hours > 0 {
            return "\(hours) h \(minutes) min"
        }
        return "\(minutes) min"
    }
}
