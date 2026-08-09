import Foundation

enum UsageProviderError: LocalizedError, Equatable {
    case dataSourceUnavailable
    case notLoggedIn
    case unreadableUsage
    case appServerUnavailable
    case appServerTimeout
    case appServerRequestFailed(String)

    var errorDescription: String? {
        switch self {
        case .dataSourceUnavailable:
            return "当前没有可用的官方 Usage 数据源。"
        case .notLoggedIn:
            return "未检测到 Codex 登录状态。请先登录 Codex 后重试。"
        case .unreadableUsage:
            return "无法自动读取官方 Usage。请打开官方 Usage 页面查看。"
        case .appServerUnavailable:
            return "官方 Usage 服务暂时不可用。"
        case .appServerTimeout:
            return "官方 Usage 服务响应超时。"
        case let .appServerRequestFailed(message):
            return message.isEmpty ? "官方 Usage 服务返回错误。" : "官方 Usage 服务返回错误：\(message)"
        }
    }
}

protocol UsageProvider {
    func fetchUsage() async throws -> UsageSnapshot
}

protocol UsageUpdateSource {
    var updates: AsyncStream<UsageSnapshot> { get }
}

protocol UsageLifecycleProvider {
    func shutdown()
}
