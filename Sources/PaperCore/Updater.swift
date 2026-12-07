import Foundation
import Security

/// 检查 GitHub 上有没有新版本，并在用户同意后下载、替换、重启。
///
/// 发布约定（见 release.sh）：
/// - 标签是 v<版本号>，例如 v0.1.0；版本号和 App 的 CFBundleShortVersionString 一致
/// - 附件里有一个 PaperReader-<版本号>-arm64.zip，里面是 论文带读助手.app
/// - 测试版勾选 GitHub 的 prerelease；设置里可以选择是否接收测试版
public enum Updater {
    public static let repo = "wenjune/PaperReadAssistant"
    public static var releasesPage: URL { URL(string: "https://github.com/\(repo)/releases")! }
    nonisolated(unsafe) public static var apiBase = "https://api.github.com"

    public struct Release: Sendable, Equatable {
        public var version: String
        public var tag: String
        public var name: String
        public var notes: String
        public var prerelease: Bool
        public var page: URL
        public var asset: URL?
        public var assetSize: Int
    }

    /// 当前 App 的版本号
    public static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// 比较版本号：1.2.10 > 1.2.9；带后缀的测试版（0.2.0-beta.1）比同号的正式版小
    public static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ v: String) -> ([Int], String) {
            let s = v.hasPrefix("v") ? String(v.dropFirst()) : v
            let main = s.split(separator: "-", maxSplits: 1)
            let nums = (main.first ?? "").split(separator: ".").map { Int($0) ?? 0 }
            return (nums, main.count > 1 ? String(main[1]) : "")
        }
        let (x, xs) = parts(a), (y, ys) = parts(b)
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        if xs.isEmpty != ys.isEmpty { return xs.isEmpty }
        return xs.compare(ys, options: .numeric) == .orderedDescending
    }

    /// 解析 GitHub releases 接口的返回，挑出比当前版本新的最新一版
    public static func pick(_ data: Data, current: String, includePrerelease: Bool) -> Release? {
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        var best: Release?
        for r in arr {
            guard r["draft"] as? Bool != true, let tag = r["tag_name"] as? String else { continue }
            let pre = r["prerelease"] as? Bool ?? false
            if pre, !includePrerelease { continue }
            let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            guard isNewer(version, than: current) else { continue }
            if let b = best, !isNewer(version, than: b.version) { continue }
            let assets = r["assets"] as? [[String: Any]] ?? []
            let zip = assets.first { ($0["name"] as? String) == "PaperReader-\(version)-arm64.zip" }
            best = Release(version: version, tag: tag, name: r["name"] as? String ?? tag, notes: r["body"] as? String ?? "", prerelease: pre,
                           page: URL(string: r["html_url"] as? String ?? "") ?? releasesPage,
                           asset: (zip?["browser_download_url"] as? String).flatMap(URL.init(string:)), assetSize: zip?["size"] as? Int ?? 0)
        }
        return best
    }

    /// 解析发布页的 Atom 订阅（https://github.com/<仓库>/releases.atom）。它不走 GitHub 的接口，没有每小时 60 次的查询限制。
    /// 测试版的标题带"测试版"；安装包地址按发布约定拼出来
    public static func pickAtom(_ data: Data, current: String, includePrerelease: Bool) -> Release? {
        guard let xml = String(data: data, encoding: .utf8) else { return nil }
        func unescape(_ t: String) -> String {
            t.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&amp;", with: "&")
        }
        /// 发布说明：HTML 转成纯文本，列表项前面加"- "
        func plain(_ html: String) -> String {
            var t = unescape(html)
            t = t.replacingOccurrences(of: "<li>", with: "- ").replacingOccurrences(of: "</p>", with: "\n").replacingOccurrences(of: "<br>", with: "\n")
            t = Rx(#"<[^>]+>"#).replace(t, "")
            return unescape(t).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var best: Release?
        for entry in xml.components(separatedBy: "<entry>").dropFirst() {
            guard let tag = Rx(#"/releases/tag/([^"]+)""#).groups(entry)?[1] else { continue }
            let title = Rx(#"<title>([^<]*)</title>"#).groups(entry)?[1].map(unescape) ?? tag
            let pre = title.contains("测试版") || title.lowercased().contains("beta")
            if pre, !includePrerelease { continue }
            let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            guard isNewer(version, than: current) else { continue }
            if let b = best, !isNewer(version, than: b.version) { continue }
            let notes = entry.range(of: "<content type=\"html\">").flatMap { r in entry[r.upperBound...].range(of: "</content>").map { plain(String(entry[r.upperBound..<$0.lowerBound])) } } ?? ""
            best = Release(version: version, tag: tag, name: title, notes: notes, prerelease: pre,
                           page: URL(string: "https://github.com/\(repo)/releases/tag/\(tag)") ?? releasesPage,
                           asset: URL(string: "https://github.com/\(repo)/releases/download/\(tag)/PaperReader-\(version)-arm64.zip"), assetSize: 0)
        }
        return best
    }

    /// 先查发布页的 Atom 订阅（没有查询次数限制），拿不到再用 GitHub 接口
    public static func check(includePrerelease: Bool, session: URLSession = .shared) async throws -> Release? {
        var feed = URLRequest(url: URL(string: "https://github.com/\(repo)/releases.atom")!)
        feed.timeoutInterval = 20
        feed.cachePolicy = .reloadIgnoringLocalCacheData
        if let (data, resp) = try? await session.data(for: feed), (resp as? HTTPURLResponse)?.statusCode == 200, String(data: data, encoding: .utf8)?.contains("<feed") == true {
            return pickAtom(data, current: currentVersion, includePrerelease: includePrerelease)
        }
        var req = URLRequest(url: URL(string: "\(apiBase)/repos/\(repo)/releases?per_page=20")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 20
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard code == 200 else { throw FetchError.failed(code == 403 ? "GitHub 暂时限制了查询次数，稍后再试" : "检查更新失败（HTTP \(code)）") }
        return pick(data, current: currentVersion, includePrerelease: includePrerelease)
    }

    /// 下载并解压新版本，核对是同一个 App、版本号对得上。返回解压出来的 .app 路径
    public static func download(_ r: Release, session: URLSession = .shared, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        guard let asset = r.asset else { throw FetchError.failed("这个版本没有可下载的安装包，请到发布页手动下载") }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("paperreader-update-\(r.version)")
        try? FileManager.default.removeItem(at: work)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        progress(0.05)
        let (tmp, resp) = try await session.download(from: asset)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw FetchError.failed("下载失败（HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)）") }
        let zip = work.appendingPathComponent("update.zip")
        try FileManager.default.moveItem(at: tmp, to: zip)
        progress(0.8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-x", "-k", zip.path, work.path]
        try p.run()
        p.waitUntilExit()
        try? FileManager.default.removeItem(at: zip)
        guard p.terminationStatus == 0 else { throw FetchError.failed("安装包解压失败") }
        let apps = (try? FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil))?.filter { $0.pathExtension == "app" } ?? []
        guard let app = apps.first, let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) else { throw FetchError.failed("安装包里没有找到 App") }
        guard info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier ?? "com.wenjune.paperreader" else { throw FetchError.failed("安装包不是这个 App，已停止更新") }
        guard info["CFBundleShortVersionString"] as? String == r.version else { throw FetchError.failed("安装包的版本号和发布说明对不上，已停止更新") }
        try validateSigningIdentity(current: Bundle.main.bundleURL, update: app)
        progress(1)
        return app
    }

    /// 核实待安装内容，并比较已安装 App 与更新包的签名证书。
    static func validateSigningIdentity(current: URL, update: URL) throws {
        func certificate(_ url: URL, verify: Bool) -> Data? {
            var code: SecStaticCode?
            guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &code) == errSecSuccess, let code else { return nil }
            if verify {
                let flags = SecCSFlags(rawValue: UInt32(kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode))
                guard SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess else { return nil }
            }
            var info: CFDictionary?
            let flags = SecCSFlags(rawValue: UInt32(kSecCSSigningInformation))
            guard SecCodeCopySigningInformation(code, flags, &info) == errSecSuccess,
                  let values = info as? [String: Any],
                  let chain = values[kSecCodeInfoCertificates as String] as? [SecCertificate],
                  let leaf = chain.first else { return nil }
            return SecCertificateCopyData(leaf) as Data
        }
        guard let trusted = certificate(current, verify: true) else {
            throw FetchError.failed("当前 App 没有可固定的签名证书，请到发布页手动更新")
        }
        guard certificate(update, verify: true) == trusted else {
            throw FetchError.failed("安装包的签名无法验证或与当前 App 的证书不一致")
        }
    }

    /// 生成替换脚本：等当前 App 退出后，用新版本替换原位置的 App 并重新打开。
    /// 原来的 App 先移到临时目录，替换失败时放回去。
    public static func installScript(newApp: URL, target: URL, pid: Int32) -> String {
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let backup = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).old")
        return """
        #!/bin/bash
        for i in $(seq 1 60); do kill -0 \(pid) 2>/dev/null || break; sleep 0.5; done
        rm -rf \(q(backup.path))
        mv \(q(target.path)) \(q(backup.path)) || exit 1
        if ditto \(q(newApp.path)) \(q(target.path)); then
            xattr -dr com.apple.quarantine \(q(target.path)) 2>/dev/null
            rm -rf \(q(backup.path))
        else
            rm -rf \(q(target.path)); mv \(q(backup.path)) \(q(target.path))
        fi
        open \(q(target.path))
        rm -rf \(q(newApp.deletingLastPathComponent().path))
        rm -f "$0"
        """
    }
}
