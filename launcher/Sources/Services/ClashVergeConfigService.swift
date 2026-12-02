import AppKit
import Foundation
import Yams

struct ClashVergeMigrationResult {
    let manifest: ClashVergeManifest
    let backupDirectory: URL
}

struct ClashVergeConfigService {
    static let bundleIdentifier = "io.github.clash-verge-rev.clash-verge-rev"
    static let masterProfileUID = "AntigravityMaster"

    private let fileManager = FileManager.default

    var configurationDirectory: URL {
        fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/io.github.clash-verge-rev.clash-verge-rev", isDirectory: true)
    }

    var profilesFile: URL { configurationDirectory.appendingPathComponent("profiles.yaml") }
    var profilesDirectory: URL { configurationDirectory.appendingPathComponent("profiles", isDirectory: true) }
    var manifestFile: URL {
        fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/antigravity/clash_verge_master.json")
    }

    var isInstalled: Bool {
        fileManager.fileExists(atPath: profilesFile.path)
    }

    func loadManifest() -> ClashVergeManifest? {
        guard let data = try? Data(contentsOf: manifestFile) else { return nil }
        return try? JSONDecoder().decode(ClashVergeManifest.self, from: data)
    }

    func loadMigrationPreview() throws -> ClashVergeMigrationPreview {
        guard isInstalled else { throw ClashVergeError.notInstalled }
        let profiles = try loadProfiles()
        guard let currentUID = profiles.root["current"] as? String,
              let current = profiles.items.first(where: { $0.uid == currentUID }) else {
            throw ClashVergeError.invalidConfiguration("Clash Verge 尚未启用订阅")
        }
        let base = try loadProfileConfiguration(current)
        let groups = base["proxy-groups"] as? [[String: Any]] ?? []
        let selectableGroups = groups.filter {
            ($0["type"] as? String)?.lowercased() == "select"
        }.compactMap { $0["name"] as? String }
        let matchTarget = (base["rules"] as? [String])?.last(where: {
            $0.uppercased().hasPrefix("MATCH,")
        }).flatMap(ruleTarget)
        let suggested = matchTarget.flatMap { target in
            selectableGroups.contains(target) ? target : nil
        } ?? (selectableGroups.count == 1 ? selectableGroups[0] : nil)
        return ClashVergeMigrationPreview(
            profiles: profiles.items.filter { $0.type == "remote" || $0.type == "local" },
            mainGroupNames: selectableGroups,
            suggestedMainGroupName: suggested
        )
    }

    func validateMigration(selectedProfileUIDs: Set<String>, mainGroupName: String) throws -> ClashVergeManifest {
        let profiles = try loadProfiles()
        guard let currentUID = profiles.root["current"] as? String,
              let current = profiles.items.first(where: { $0.uid == currentUID }) else {
            throw ClashVergeError.invalidConfiguration("Clash Verge 尚未启用订阅")
        }
        let selected = profiles.items.filter { selectedProfileUIDs.contains($0.uid) }
        guard selected.count == selectedProfileUIDs.count, !selected.isEmpty else {
            throw ClashVergeError.invalidConfiguration("部分订阅不存在，请刷新后重试")
        }
        let base = try loadProfileConfiguration(current)
        let generated = try generateConfiguration(
            base: base,
            profiles: selected,
            mainGroupName: mainGroupName,
            existingManifest: nil
        )
        _ = try Yams.dump(object: generated.configuration, width: -1, sortKeys: false)
        return generated.manifest
    }

    func migrate(selectedProfileUIDs: Set<String>, mainGroupName: String) throws -> ClashVergeMigrationResult {
        let profiles = try loadProfiles()
        guard let currentUID = profiles.root["current"] as? String,
              let current = profiles.items.first(where: { $0.uid == currentUID }),
              current.uid != Self.masterProfileUID else {
            throw ClashVergeError.invalidConfiguration("总控配置已经启用，请使用“重新同步”")
        }
        guard let mainGroup = mainGroupName.nilIfEmpty else {
            throw ClashVergeError.invalidConfiguration("请选择总控使用的主策略组")
        }
        let selected = profiles.items.filter { selectedProfileUIDs.contains($0.uid) }
        guard !selected.isEmpty else {
            throw ClashVergeError.invalidConfiguration("请至少选择一个订阅")
        }
        let base = try loadProfileConfiguration(current)
        let generated = try generateConfiguration(
            base: base,
            profiles: selected,
            mainGroupName: mainGroup,
            existingManifest: nil
        )
        return try apply(
            generated.configuration,
            manifest: generated.manifest,
            currentProfile: current
        )
    }

    func resynchronize() throws -> ClashVergeMigrationResult {
        guard let manifest = loadManifest() else {
            throw ClashVergeError.invalidConfiguration("尚未创建总控配置")
        }
        let profiles = try loadProfiles()
        guard let currentUID = profiles.root["current"] as? String,
              currentUID == manifest.profileUID,
              let current = profiles.items.first(where: { $0.uid == manifest.profileUID }) else {
            throw ClashVergeError.invalidConfiguration("总控配置当前未启用")
        }
        let selected = try manifest.subscriptions.map { subscription in
            guard let profile = profiles.items.first(where: { $0.uid == subscription.profileUID }) else {
                throw ClashVergeError.profileNotFound(subscription.name)
            }
            return profile
        }
        let base = try loadProfileConfiguration(current)
        let generated = try generateConfiguration(
            base: base,
            profiles: selected,
            mainGroupName: manifest.masterGroupName,
            existingManifest: manifest
        )
        return try apply(
            generated.configuration,
            manifest: generated.manifest,
            currentProfile: current
        )
    }

    func rollback(backupDirectory: URL) throws {
        let backupProfiles = backupDirectory.appendingPathComponent("profiles.yaml")
        guard fileManager.fileExists(atPath: backupProfiles.path) else { return }
        try quitVerge()
        try atomicCopy(backupProfiles, to: profilesFile)
        let backupMaster = backupDirectory.appendingPathComponent("AntigravityMaster.yaml")
        let master = profilesDirectory.appendingPathComponent("AntigravityMaster.yaml")
        if fileManager.fileExists(atPath: backupMaster.path) {
            try atomicCopy(backupMaster, to: master)
        } else if fileManager.fileExists(atPath: master.path) {
            try fileManager.removeItem(at: master)
        }
        let backupManifest = backupDirectory.appendingPathComponent("clash_verge_master.json")
        if fileManager.fileExists(atPath: backupManifest.path) {
            try atomicCopy(backupManifest, to: manifestFile)
        } else if fileManager.fileExists(atPath: manifestFile.path) {
            try fileManager.removeItem(at: manifestFile)
        }
        try openVerge()
    }

    func quitVerge() throws {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleIdentifier)
        guard !running.isEmpty else { return }
        _ = try CommandRunner.run(
            "/usr/bin/osascript",
            ["-e", "tell application id \"\(Self.bundleIdentifier)\" to quit"]
        )
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleIdentifier).isEmpty {
                return
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw ClashVergeError.requestFailed("Clash Verge 未能在 20 秒内正常退出，迁移已取消")
    }

    func openVerge() throws {
        _ = try CommandRunner.run("/usr/bin/open", ["-a", "Clash Verge"])
    }

    private func loadProfiles() throws -> (root: [String: Any], items: [ClashVergeProfile]) {
        let root = try loadYAML(profilesFile)
        let rawItems = root["items"] as? [[String: Any]] ?? []
        let items = rawItems.compactMap { item -> ClashVergeProfile? in
            guard let uid = item["uid"] as? String,
                  let type = item["type"] as? String else { return nil }
            let option = item["option"] as? [String: Any]
            return ClashVergeProfile(
                uid: uid,
                type: type,
                name: item["name"] as? String ?? uid,
                file: item["file"] as? String,
                url: item["url"] as? String,
                updateInterval: option?["update_interval"] as? Int,
                userAgent: option?["user_agent"] as? String
            )
        }
        return (root, items)
    }

    private func loadProfileConfiguration(_ profile: ClashVergeProfile) throws -> [String: Any] {
        guard let file = profile.file else {
            throw ClashVergeError.invalidConfiguration("订阅“\(profile.name)”没有本地配置文件")
        }
        let url = profilesDirectory.appendingPathComponent(file)
        guard fileManager.fileExists(atPath: url.path) else {
            throw ClashVergeError.invalidConfiguration("订阅“\(profile.name)”的配置文件不存在")
        }
        return try loadYAML(url)
    }

    private func loadYAML(_ url: URL) throws -> [String: Any] {
        let text = try String(contentsOf: url, encoding: .utf8)
        guard let root = try Yams.load(yaml: text) as? [String: Any] else {
            throw ClashVergeError.invalidConfiguration("无法解析 YAML：\(url.lastPathComponent)")
        }
        return root
    }

    private func generateConfiguration(
        base: [String: Any],
        profiles: [ClashVergeProfile],
        mainGroupName: String,
        existingManifest: ClashVergeManifest?
    ) throws -> (configuration: [String: Any], manifest: ClashVergeManifest) {
        var configuration = base
        var groups = configuration["proxy-groups"] as? [[String: Any]] ?? []
        var providers = configuration["proxy-providers"] as? [String: Any] ?? [:]
        var rules = configuration["rules"] as? [String] ?? []
        let existingGroupNames = Set(groups.compactMap { $0["name"] as? String })
        let fallbackName: String

        if let manifest = existingManifest {
            fallbackName = manifest.fallbackGroupName
            let managedGroups = Set(manifest.subscriptions.map(\.groupName))
            groups.removeAll { managedGroups.contains($0["name"] as? String ?? "") }
            for subscription in manifest.subscriptions {
                providers.removeValue(forKey: subscription.providerName)
            }
        } else {
            guard groups.contains(where: {
                ($0["name"] as? String) == mainGroupName && ($0["type"] as? String)?.lowercased() == "select"
            }) else {
                throw ClashVergeError.invalidConfiguration("主策略组必须是现有配置中的 select 组")
            }
            fallbackName = uniqueName("AG · 原配置", among: existingGroupNames)
            for index in groups.indices {
                if groups[index]["name"] as? String == mainGroupName {
                    groups[index]["name"] = fallbackName
                }
                if var candidates = groups[index]["proxies"] as? [String] {
                    candidates = candidates.map { $0 == mainGroupName ? fallbackName : $0 }
                    groups[index]["proxies"] = candidates
                }
            }
            rules = rules.map { replacingRuleTarget(mainGroupName, with: fallbackName, in: $0) }
        }

        for index in groups.indices {
            groups[index]["hidden"] = true
        }

        var subscriptions: [ClashSubscription] = []
        var subscriptionGroupNames: [String] = []
        var reservedNames = Set(groups.compactMap { $0["name"] as? String })
        reservedNames.insert(mainGroupName)

        for profile in profiles {
            let providerName = existingManifest?.subscriptions.first(where: { $0.profileUID == profile.uid })?.providerName
                ?? uniqueProviderName(for: profile, among: providers.keys)
            let groupName = existingManifest?.subscriptions.first(where: { $0.profileUID == profile.uid })?.groupName
                ?? uniqueName("AG · \(profile.name)", among: reservedNames)
            reservedNames.insert(groupName)
            let provider = try makeProvider(for: profile)
            providers[providerName] = provider
            groups.append([
                "name": groupName,
                "type": "select",
                "use": [providerName],
                "proxies": ["DIRECT"]
            ])
            subscriptions.append(ClashSubscription(
                profileUID: profile.uid,
                name: profile.name,
                type: profile.type,
                providerName: providerName,
                groupName: groupName
            ))
            subscriptionGroupNames.append(groupName)
        }

        groups.removeAll { $0["name"] as? String == mainGroupName }
        groups.append([
            "name": mainGroupName,
            "type": "select",
            "hidden": true,
            "proxies": subscriptionGroupNames + [fallbackName]
        ])
        configuration["proxy-groups"] = groups
        configuration["proxy-providers"] = providers
        configuration["rules"] = rules

        let manifest = ClashVergeManifest(
            version: ClashVergeManifest.currentVersion,
            profileUID: Self.masterProfileUID,
            fileName: "AntigravityMaster.yaml",
            masterGroupName: mainGroupName,
            fallbackGroupName: fallbackName,
            subscriptions: subscriptions
        )
        return (configuration, manifest)
    }

    private func makeProvider(for profile: ClashVergeProfile) throws -> [String: Any] {
        let healthCheck: [String: Any] = [
            "enable": true,
            "url": "https://www.gstatic.com/generate_204",
            "interval": 300,
            "timeout": 5000,
            "lazy": true,
            "expected-status": 204
        ]
        if profile.type == "remote" {
            guard let url = profile.url, !url.isEmpty else {
                throw ClashVergeError.invalidConfiguration("远程订阅“\(profile.name)”缺少 URL")
            }
            var provider: [String: Any] = [
                "type": "http",
                "url": url,
                "interval": profile.updateInterval ?? 3600,
                "health-check": healthCheck,
                "override": ["additional-prefix": "[\(profile.name)] "]
            ]
            if let cached = try? loadProfileConfiguration(profile),
               let proxies = cached["proxies"] as? [[String: Any]], !proxies.isEmpty {
                provider["payload"] = proxies
            }
            if let userAgent = profile.userAgent, !userAgent.isEmpty {
                provider["header"] = ["User-Agent": [userAgent]]
            }
            return provider
        }
        let configuration = try loadProfileConfiguration(profile)
        guard let proxies = configuration["proxies"] as? [[String: Any]], !proxies.isEmpty else {
            throw ClashVergeError.invalidConfiguration("本地订阅“\(profile.name)”不包含节点")
        }
        return [
            "type": "inline",
            "payload": proxies,
            "health-check": healthCheck,
            "override": ["additional-prefix": "[\(profile.name)] "]
        ]
    }

    private func apply(
        _ configuration: [String: Any],
        manifest: ClashVergeManifest,
        currentProfile: ClashVergeProfile
    ) throws -> ClashVergeMigrationResult {
        try quitVerge()
        let backup: URL
        do {
            backup = try createBackup(currentProfile: currentProfile)
        } catch {
            try? openVerge()
            throw error
        }
        do {
            var root = try loadYAML(profilesFile)
            var items = root["items"] as? [[String: Any]] ?? []
            items.removeAll { $0["uid"] as? String == Self.masterProfileUID }
            items.append([
                "uid": Self.masterProfileUID,
                "type": "local",
                "name": "Antigravity 总控",
                "file": manifest.fileName
            ])
            root["items"] = items
            root["current"] = Self.masterProfileUID

            try atomicWriteYAML(configuration, to: profilesDirectory.appendingPathComponent(manifest.fileName))
            try atomicWriteYAML(root, to: profilesFile)
            let data = try JSONEncoder.withPrettyPrinting.encode(manifest)
            try atomicWrite(data, to: manifestFile)
            try openVerge()
            return ClashVergeMigrationResult(manifest: manifest, backupDirectory: backup)
        } catch {
            try? rollback(backupDirectory: backup)
            throw error
        }
    }

    private func createBackup(currentProfile: ClashVergeProfile) throws -> URL {
        let formatter = ISO8601DateFormatter()
        let name = "Antigravity-" + formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let directory = configurationDirectory.appendingPathComponent("backups/\(name)", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try fileManager.copyItem(at: profilesFile, to: directory.appendingPathComponent("profiles.yaml"))
        if let file = currentProfile.file {
            let source = profilesDirectory.appendingPathComponent(file)
            if fileManager.fileExists(atPath: source.path) {
                try fileManager.copyItem(at: source, to: directory.appendingPathComponent("original-profile.yaml"))
            }
        }
        let master = profilesDirectory.appendingPathComponent("AntigravityMaster.yaml")
        if fileManager.fileExists(atPath: master.path) {
            try fileManager.copyItem(at: master, to: directory.appendingPathComponent("AntigravityMaster.yaml"))
        }
        if fileManager.fileExists(atPath: manifestFile.path) {
            try fileManager.copyItem(at: manifestFile, to: directory.appendingPathComponent("clash_verge_master.json"))
        }
        return directory
    }

    private func atomicWriteYAML(_ root: [String: Any], to url: URL) throws {
        let text = try Yams.dump(object: root, width: -1, sortKeys: false)
        try atomicWrite(Data(text.utf8), to: url)
    }

    private func atomicCopy(_ source: URL, to destination: URL) throws {
        try atomicWrite(Data(contentsOf: source), to: destination)
    }

    private func atomicWrite(_ data: Data, to url: URL) throws {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func uniqueProviderName(for profile: ClashVergeProfile, among existing: Dictionary<String, Any>.Keys) -> String {
        let allowed = profile.uid.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(String(scalar)) : "_"
        }
        let base = "antigravity_" + String(allowed)
        if !existing.contains(base) { return base }
        return base + "_" + String(UUID().uuidString.prefix(8))
    }

    private func uniqueName(_ base: String, among names: Set<String>) -> String {
        if !names.contains(base) { return base }
        var index = 2
        while names.contains("\(base) \(index)") { index += 1 }
        return "\(base) \(index)"
    }

    private func ruleTarget(_ rule: String) -> String? {
        guard let comma = rule.lastIndex(of: ",") else { return nil }
        return String(rule[rule.index(after: comma)...]).trimmingCharacters(in: .whitespaces)
    }

    private func replacingRuleTarget(_ old: String, with new: String, in rule: String) -> String {
        guard ruleTarget(rule) == old, let comma = rule.lastIndex(of: ",") else { return rule }
        return String(rule[...comma]) + new
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

private extension JSONEncoder {
    static var withPrettyPrinting: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
