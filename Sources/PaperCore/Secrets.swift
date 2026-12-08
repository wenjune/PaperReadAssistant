import Foundation
import Security

/// API Key 的存放处。App 里用系统钥匙串；自测时用内存实现，避免碰真实钥匙串。
public protocol SecretStore: AnyObject {
    func key(for providerID: String) -> String
    func setKey(_ key: String, for providerID: String)
    func hasKey(for providerID: String) -> Bool
}

public final class MemorySecrets: SecretStore {
    private var keys: [String: String]
    public init(_ keys: [String: String] = [:]) { self.keys = keys }
    public func key(for id: String) -> String { keys[id] ?? "" }
    public func setKey(_ key: String, for id: String) { keys[id] = key.isEmpty ? nil : key }
    public func hasKey(for id: String) -> Bool { !(keys[id] ?? "").isEmpty }
}

/// 所有服务商的 Key 存在钥匙串的同一个条目里（JSON 字典）。
/// 这样 App 重新构建后系统只需要你确认一次访问，而不是每个 Key 确认一次。
/// 读取是懒加载的：只有真正要调用模型或打开设置时才访问钥匙串。
public final class KeychainSecrets: SecretStore {
    let service: String
    let account = "api-keys"
    private var cache: [String: String]?
    private let lock = NSLock()

    public init(service: String = "com.wenjune.paperreader") { self.service = service }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    private func load() -> [String: String] {
        if let cache { return cache }
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        var dict: [String: String] = [:]
        if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
           let obj = try? JSONDecoder().decode([String: String].self, from: d) { dict = obj }
        cache = dict
        return dict
    }

    private func save(_ dict: [String: String]) {
        cache = dict
        guard let data = try? JSONEncoder().encode(dict) else { return }
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query
            q[kSecValueData as String] = data
            q[kSecAttrLabel as String] = "论文带读助手 API Keys"
            SecItemAdd(q as CFDictionary, nil)
        }
    }

    public func key(for id: String) -> String {
        lock.lock(); defer { lock.unlock() }
        return load()[id] ?? ""
    }

    public func setKey(_ key: String, for id: String) {
        lock.lock(); defer { lock.unlock() }
        var d = load()
        d[id] = key.isEmpty ? nil : key
        save(d)
    }

    public func hasKey(for id: String) -> Bool { !key(for: id).isEmpty }

    /// 读出全部 Key（搬到配置文件时用）
    public func all() -> [String: String] {
        lock.lock(); defer { lock.unlock() }
        return load()
    }

}

/// 把 API Key 存在本机的配置文件里（~/Library/Application Support/com.wenjune.paperreader/secrets.json，只有当前用户可读写）。
/// 和钥匙串相比，更新 App 后不用再确认访问权限；这个文件不在资料库里，不会被同步到云端。
/// 第一次使用时，如果钥匙串里有以前存的 Key，读出来搬到文件里（只会问一次权限），之后不再访问钥匙串。
public final class FileSecrets: SecretStore {
    public let url: URL
    private var cache: [String: String]?
    private let lock = NSLock()

    public static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("com.wenjune.paperreader/secrets.json")
    }

    public init(url: URL = FileSecrets.defaultURL, migrateFromKeychain: Bool = true) {
        self.url = url
        self.allowKeychain = migrateFromKeychain
        if migrateFromKeychain, !FileManager.default.fileExists(atPath: url.path) {
            let old = KeychainSecrets()
            let keys = old.all()
            if !keys.isEmpty { save(keys) }
        }
    }

    private func load() -> [String: String] {
        if let cache { return cache }
        let d = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        cache = d
        return d
    }

    private func save(_ dict: [String: String]) {
        cache = dict
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let data = try? JSONEncoder().encode(dict) else { return }
        try? data.write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private var triedKeychain = false
    private let allowKeychain: Bool

    public func key(for id: String) -> String {
        lock.lock(); defer { lock.unlock() }
        if let k = load()[id], !k.isEmpty { return k }
        // 文件里没有：可能是第一次搬迁时钥匙串没给权限。每次启动最多再去钥匙串找一次，找到的补进文件
        if allowKeychain, !triedKeychain {
            triedKeychain = true
            let old = KeychainSecrets().all()
            var d = load()
            var changed = false
            for (k, v) in old where (d[k] ?? "").isEmpty && !v.isEmpty { d[k] = v; changed = true }
            if changed { save(d) }
            return d[id] ?? ""
        }
        return ""
    }

    public func setKey(_ key: String, for id: String) {
        lock.lock(); defer { lock.unlock() }
        var d = load()
        d[id] = key.isEmpty ? nil : key
        save(d)
    }

    public func hasKey(for id: String) -> Bool { !key(for: id).isEmpty }
}
