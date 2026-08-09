import Foundation

struct UsageSnapshot: Equatable {
    let weekWindowLabel: String
    let weekWindowPercent: Int
    let weekWindowResetText: String
    let sourceLoggedAt: Date
    let updatedAt: Date

    var menuBarText: String {
        return "w\(weekWindowPercent)"
    }

    var weekWindowLine: String {
        "\(weekWindowLabel) \(weekWindowPercent)% · \(weekWindowResetText)"
    }
}
