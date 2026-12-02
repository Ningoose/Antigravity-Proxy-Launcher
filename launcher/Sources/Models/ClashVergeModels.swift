import Foundation

struct ClashVergeProfile: Identifiable, Hashable {
    let uid: String
    let type: String
    let name: String
    let file: String?
    let url: String?
    let updateInterval: Int?
    let userAgent: String?

    var id: String { uid }
}

struct ClashSubscription: Codable, Hashable, Identifiable {
    let profileUID: String
    let name: String
    let type: String
    let providerName: String
    let groupName: String

    var id: String { groupName }
}

struct ClashVergeManifest: Codable {
    static let currentVersion = 1

    var version: Int
    var profileUID: String
    var fileName: String
    var masterGroupName: String
    var fallbackGroupName: String
    var subscriptions: [ClashSubscription]
}

struct MihomoProxyHistory: Decodable, Hashable {
    let time: String
    let delay: Int
}

struct MihomoProxy: Decodable, Hashable {
    let name: String?
    let type: String
    let now: String?
    let all: [String]?
    let history: [MihomoProxyHistory]?
    let hidden: Bool?

    var latestDelay: Int? {
        guard let delay = history?.last?.delay, delay > 0 else { return nil }
        return delay
    }
}

struct MihomoNode: Identifiable, Hashable {
    let name: String
    let delay: Int?

    var id: String { name }
}

struct MihomoProxyGroup: Identifiable, Hashable {
    let name: String
    let now: String
    let nodes: [MihomoNode]

    var id: String { name }
}

struct ClashVergeRuntimeSnapshot {
    let masterGroupName: String
    let subscriptions: [ClashSubscription]
    let groups: [String: MihomoProxyGroup]
    let mixedPort: Int?
    let socksPort: Int?
    let httpPort: Int?

    var selectedSubscription: ClashSubscription? {
        guard let selectedGroup = groups[masterGroupName]?.now else { return nil }
        return subscriptions.first { $0.groupName == selectedGroup }
    }

    var selectedNodeName: String? {
        guard let subscription = selectedSubscription else { return nil }
        return groups[subscription.groupName]?.now
    }
}

struct ClashVergeMigrationPreview {
    let profiles: [ClashVergeProfile]
    let mainGroupNames: [String]
    let suggestedMainGroupName: String?
}

enum ClashVergeError: LocalizedError {
    case notInstalled
    case invalidConfiguration(String)
    case profileNotFound(String)
    case controllerUnavailable
    case requestFailed(String)
    case invalidResponse
    case timeout

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            return "未找到 Clash Verge Rev 配置，请先安装并导入订阅"
        case .invalidConfiguration(let message):
            return message
        case .profileNotFound(let name):
            return "找不到订阅：\(name)"
        case .controllerUnavailable:
            return "无法连接 Mihomo 控制器，请确认 Clash Verge 正在运行"
        case .requestFailed(let message):
            return message
        case .invalidResponse:
            return "Mihomo 返回了无法识别的响应"
        case .timeout:
            return "连接 Mihomo 控制器超时"
        }
    }
}
