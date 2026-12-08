import Foundation

// 文件管理的思路：
//   每篇论文一个文件夹（PDF、分析、笔记、问答、全文文字）。设置了云存储时，整个资料库自动同步到云端（见 CloudSync.swift），
//   本地只是缓存：超过上限时把最久没打开的论文整篇从本地移除，打开时再从云端取回。
//   没有设置云存储时，只管理 PDF，它有三种状态：
//     local     在本地
//     archived  已移到归档位置（iCloud 云盘或任意同步盘里的文件夹、移动硬盘、NAS，或 WebDAV 网盘）
//     released  本地已删除，需要时按原始链接重新下载
//   PDF 不在本地时，阅读对话、引文核验照常可用；打开原文或框选图表时自动取回。

// MARK: - 归档位置

public protocol ArchiveBackend: Sendable {
    var summary: String { get }
    func put(_ file: URL, name: String) async throws
    func get(_ name: String, to dest: URL) async throws
    func delete(_ name: String) async throws
    func exists(_ name: String) async -> Bool
    func list(_ prefix: String) async throws -> [String]
}

private func copyReplacing(_ source: URL, to destination: URL) throws {
    guard source.standardizedFileURL.resolvingSymlinksInPath().path != destination.standardizedFileURL.resolvingSymlinksInPath().path else {
        throw FetchError.failed("归档目录与资料库重合，请另选存储位置")
    }
    let fm = FileManager.default
    let parent = destination.deletingLastPathComponent()
    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
    let temp = parent.appendingPathComponent(".copy-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: temp) }
    try fm.copyItem(at: source, to: temp)
    let length = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize
    guard let length, try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize == length else {
        throw FetchError.failed("归档文件大小不一致，原副本已保留")
    }
    if rename(temp.path, destination.path) != 0 {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

/// 归档到一个文件夹。放在 iCloud 云盘里时，上传完成后会让系统把本地副本清掉，只留云端。
public struct FolderArchive: ArchiveBackend {
    public let dir: URL
    public init(dir: URL) { self.dir = dir }
    public var summary: String { dir.path }

    func url(_ name: String) -> URL { dir.appendingPathComponent(name) }

    /// 列出某个目录下的文件和子目录（目录名以 / 结尾）
    public func list(_ prefix: String) async throws -> [String] {
        let d = prefix.isEmpty ? dir : dir.appendingPathComponent(prefix)
        let items = (try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return items.filter { !$0.lastPathComponent.hasPrefix(".") }.map { u in
            ((try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true) ? u.lastPathComponent + "/" : u.lastPathComponent
        }
    }
    /// iCloud 把没下载到本地的文件显示成 ".文件名.icloud" 占位文件
    func placeholder(_ name: String) -> URL { dir.appendingPathComponent(".\(name).icloud") }

    public func put(_ file: URL, name: String) async throws {
        let dst = url(name)
        try copyReplacing(file, to: dst)
    }

    public func get(_ name: String, to dest: URL) async throws {
        let fm = FileManager.default
        let src = url(name)
        if !fm.fileExists(atPath: src.path), fm.fileExists(atPath: placeholder(name).path) {
            try fm.startDownloadingUbiquitousItem(at: src)
            for _ in 0..<240 where !fm.fileExists(atPath: src.path) {
                try await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        guard fm.fileExists(atPath: src.path) else { throw FetchError.failed("归档位置里找不到这个文件：\(src.path)") }
        try copyReplacing(src, to: dest)
    }

    public func delete(_ name: String) async throws {
        try? FileManager.default.removeItem(at: url(name))
        try? FileManager.default.removeItem(at: placeholder(name))
    }

    public func exists(_ name: String) async -> Bool {
        FileManager.default.fileExists(atPath: url(name).path) || FileManager.default.fileExists(atPath: placeholder(name).path)
    }

    /// 文件在 iCloud 里并且已经上传完成时，清掉本地副本。返回是否清掉了。
    @discardableResult
    public func evictIfUploaded(_ name: String) -> Bool {
        let u = url(name)
        guard let v = try? u.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey]),
              v.isUbiquitousItem == true, v.ubiquitousItemIsUploaded == true else { return false }
        return (try? FileManager.default.evictUbiquitousItem(at: u)) != nil
    }
}

/// 归档到 WebDAV 网盘（坚果云、Nextcloud、群晖等都支持）
public struct WebDAVArchive: ArchiveBackend {
    public let base: String
    public let user: String
    public let password: String
    public let session: URLSession

    public init(base: String, user: String, password: String, session: URLSession? = nil) {
        var b = base.trimmingCharacters(in: .whitespaces)
        while b.hasSuffix("/") { b.removeLast() }
        self.base = b
        self.user = user
        self.password = password
        if let session { self.session = session } else {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 120
            c.timeoutIntervalForResource = 3600
            self.session = URLSession(configuration: c)
        }
    }

    public var summary: String { base }

    static let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#[];%"))

    func request(_ method: String, _ name: String?) throws -> URLRequest {
        var s = base
        // 路径里每一段单独编码，保留中间的 /
        if let name, !name.isEmpty { s += "/" + name.split(separator: "/", omittingEmptySubsequences: false).map { String($0).addingPercentEncoding(withAllowedCharacters: Self.allowed) ?? String($0) }.joined(separator: "/") }
        guard let u = URL(string: s) else { throw FetchError.failed("WebDAV 地址无效") }
        var r = URLRequest(url: u)
        r.httpMethod = method
        if !user.isEmpty { r.setValue("Basic " + Data("\(user):\(password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization") }
        return r
    }

    func ok(_ resp: URLResponse, _ extra: [Int] = []) throws {
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(code) || extra.contains(code) else {
            throw FetchError.failed(code == 401 ? "WebDAV 账号或密码不对" : "WebDAV 返回 HTTP \(code)")
        }
    }

    /// 逐级建好上级目录（已经建过的记在 madeDirs 里，不重复请求；已存在会返回 405，忽略）
    func ensureDirs(_ name: String) async {
        var parts = name.split(separator: "/").map(String.init)
        parts.removeLast()
        var path = ""
        for p in [""] + parts {
            path = path.isEmpty ? p : path + "/" + p
            let key = base + "/" + path
            if DirCache.shared.contains(key) { continue }
            if let (_, r) = try? await session.data(for: request("MKCOL", path.isEmpty ? nil : path + "/")), (try? ok(r, [405, 301, 302])) != nil { DirCache.shared.insert(key) }
        }
    }

    public func put(_ file: URL, name: String) async throws {
        await ensureDirs(name)
        var req = try request("PUT", name)
        req.setValue(name.hasSuffix(".pdf") ? "application/pdf" : "application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (_, resp) = try await session.upload(for: req, fromFile: file)
        try ok(resp)
    }

    public func get(_ name: String, to dest: URL) async throws {
        let (tmp, resp) = try await session.download(for: request("GET", name))
        defer { try? FileManager.default.removeItem(at: tmp) }
        try ok(resp)
        try copyReplacing(tmp, to: dest)
    }

    /// 列出某个目录下的文件和子目录（目录名以 / 结尾），用 PROPFIND Depth: 1
    public func list(_ prefix: String) async throws -> [String] {
        var req = try request("PROPFIND", prefix.isEmpty ? nil : (prefix.hasSuffix("/") ? prefix : prefix + "/"))
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(#"<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>"#.utf8)
        let (data, resp) = try await session.data(for: req)
        try ok(resp, [207])
        let xml = String(decoding: data, as: UTF8.self)
        let me = (req.url?.path ?? "").removingPercentEncoding ?? ""
        return Rx(#"<[a-zA-Z]*:?href>([^<]+)</[a-zA-Z]*:?href>"#).all(xml).compactMap { m -> String? in
            guard let r = Range(m.range(at: 1), in: xml) else { return nil }
            let href = String(xml[r]).removingPercentEncoding ?? String(xml[r])
            let path = URL(string: href)?.path ?? href
            guard path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) != me.trimmingCharacters(in: CharacterSet(charactersIn: "/")) else { return nil }
            let leaf = path.split(separator: "/").last.map(String.init) ?? ""
            return leaf.isEmpty ? nil : leaf + (href.hasSuffix("/") ? "/" : "")
        }
    }

    public func delete(_ name: String) async throws {
        let (_, resp) = try await session.data(for: request("DELETE", name))
        try ok(resp, [404])
    }

    public func exists(_ name: String) async -> Bool {
        guard let req = try? request("HEAD", name), let (_, resp) = try? await session.data(for: req) else { return false }
        return (200..<300).contains((resp as? HTTPURLResponse)?.statusCode ?? -1)
    }
}

/// 已经建过的 WebDAV 目录
final class DirCache: @unchecked Sendable {
    static let shared = DirCache()
    private let lock = NSLock()
    private var set = Set<String>()
    func contains(_ k: String) -> Bool { lock.lock(); defer { lock.unlock() }; return set.contains(k) }
    func insert(_ k: String) { lock.lock(); set.insert(k); lock.unlock() }
}

// MARK: - 空间统计

public struct StorageReport: Sendable {
    public struct Item: Identifiable, Sendable, Hashable {
        public var id: String
        public var title: String
        /// local / archived / released / none
        public var state: String
        public var pdfBytes: Int
        public var otherBytes: Int
        public var lastOpened: Double
        public var redownloadable: Bool
    }

    public var items: [Item] = []
    public init() {}
    public var localPDF: Int { items.filter { $0.state == "local" }.reduce(0) { $0 + $1.pdfBytes } }
    public var archivedPDF: Int { items.filter { $0.state == "archived" }.reduce(0) { $0 + $1.pdfBytes } }
    public var other: Int { items.reduce(0) { $0 + $1.otherBytes } }
    public func count(_ state: String) -> Int { items.filter { $0.state == state }.count }

    public static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

// MARK: - PDF 的归档、释放和取回

extension Engine {
    public static let webdavSecret = "webdav-password"

    public func archiveBackend() -> ArchiveBackend? {
        let a = config.archive
        switch a.kind {
        case "folder" where !a.path.isEmpty:
            let dir = URL(fileURLWithPath: a.path).standardizedFileURL.resolvingSymlinksInPath()
            let local = store.root.standardizedFileURL.resolvingSymlinksInPath()
            let papers = store.papersDir.standardizedFileURL.resolvingSymlinksInPath().path
            guard dir.path != local.path, dir.path != papers, !dir.path.hasPrefix(papers + "/") else { return nil }
            return FolderArchive(dir: dir)
        case "webdav" where !a.url.isEmpty: return WebDAVArchive(base: a.url, user: a.user, password: secrets.key(for: Engine.webdavSecret), session: archiveSession)
        default: return nil
        }
    }

    /// 原始链接是 http 地址并且没有在 PDF 上做过标注时，可以靠重新下载恢复
    public nonisolated static func redownloadable(_ m: PaperMeta) -> Bool {
        (m.pdfSource ?? "").hasPrefix("http") && m.pdfEdited != true
    }

    public func pdfState(_ pid: String) -> String {
        if store.hasPDF(pid) { return "local" }
        return store.meta(pid)?.pdfState.flatMap { $0 == "local" ? nil : $0 } ?? "none"
    }

    /// 把 PDF 移到归档位置，本地只留分析和文字
    public func archivePDF(_ pid: String) async throws {
        guard let backend = archiveBackend() else { throw FetchError.failed("还没有设置归档位置（设置 → 存储）") }
        guard store.hasPDF(pid), let m = store.meta(pid) else { throw FetchError.failed("本地没有这篇论文的 PDF") }
        let name = m.archiveName ?? "\(m.folder ?? pid).pdf"
        let target = syncTarget
        try await backend.put(store.pdfURL(pid), name: name)
        guard await backend.exists(name) else { throw FetchError.failed("归档没有成功，已保留本地副本") }
        try requireSyncTarget(target)
        try FileManager.default.removeItem(at: store.pdfURL(pid))
        store.updateMeta(pid) { $0.pdfState = "archived"; $0.archiveName = name; $0.archiveTarget = target }
        (backend as? FolderArchive)?.evictIfUploaded(name)
        onPaperChanged?(pid)
    }

    /// 删除本地 PDF，需要时再按原始链接下载。force = false 时只允许释放能重新下载的。
    public func releasePDF(_ pid: String, force: Bool = false) throws {
        guard store.hasPDF(pid), let m = store.meta(pid) else { return }
        guard force || Engine.redownloadable(m) else {
            throw FetchError.failed("这个 PDF 是唯一的副本（手动导入或做过标注），不能直接释放，请改用归档")
        }
        try FileManager.default.removeItem(at: store.pdfURL(pid))
        store.updateMeta(pid) { $0.pdfState = Engine.redownloadable(m) ? "released" : "none" }
        onPaperChanged?(pid)
    }

    /// 确保 PDF 在本地：从归档位置取回，或按原始链接重新下载
    public func ensurePDF(_ pid: String, log: @MainActor (String) -> Void = { _ in }) async throws {
        if store.hasPDF(pid) { return }
        guard let m = store.meta(pid) else { throw FetchError.failed("论文不存在") }
        let dest = store.pdfURL(pid)
        try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        var errors: [String] = []
        if m.pdfState == "archived", let name = m.archiveName {
            if let target = m.archiveTarget, target != syncTarget {
                errors.append("PDF 仍在原云存储，请切回原位置")
            } else if let backend = archiveBackend() {
                log("从归档位置取回 PDF…")
                do {
                    try await backend.get(name, to: dest)
                    store.updateMeta(pid) { $0.pdfState = "local" }
                    onPaperChanged?(pid)
                    return
                } catch { errors.append(error.localizedDescription) }
            } else { errors.append("归档位置没有设置或已被修改") }
        }
        if let src = m.pdfSource, src.hasPrefix("http") {
            log("重新下载 PDF…")
            do {
                var data: Data
                if let forum = CSVImport.openReviewID(src), let fetch = openReviewFetch {
                    guard let pdf = try await fetch(forum, true, { _ in }).pdf else { throw FetchError.failed("OpenReview 没有返回 PDF") }
                    data = pdf
                } else { data = try await fetcher.downloadPDF(src) }
                if let want = m.pdfBytes, want != data.count {
                    // 来源的文件变了（例如 arXiv 出了新版本）：重新解析，保证文字、页码和 PDF 一致
                    log("重新下载到的 PDF 和原来的不一样，按新文件重新解析")
                    try await ingest(pid, data: data, source: src)
                } else {
                    try data.write(to: dest, options: .atomic)
                    store.updateMeta(pid) { $0.pdfState = "local" }
                    onPaperChanged?(pid)
                }
                return
            } catch { errors.append(error.localizedDescription) }
        }
        throw FetchError.failed(errors.isEmpty ? "这篇论文没有可取回的 PDF，请重新导入" : "取回 PDF 失败：" + errors.joined(separator: "；"))
    }

    @discardableResult
    public func restorePDF(_ pid: String) -> LiveRun {
        start(kind: "restore", pid: pid, title: "取回 PDF", key: "\(pid):pdf") { [unowned self] run in
            try await self.ensurePDF(pid) { [weak run] s in run?.addLog(s) }
        }
    }

    /// 记录最近打开时间（空间不够时先处理最久没打开的）
    public func touch(_ pid: String) {
        let now = Date().timeIntervalSince1970
        guard let m = store.meta(pid), now - (m.lastOpened ?? 0) > 600 else { return }
        store.updateMeta(pid) { $0.lastOpened = now }
    }

    /// 本地 PDF 超过上限时，从最久没打开的开始处理：有归档位置就归档；没有的话只释放来自 arXiv 的（链接稳定，随时能重新下载）。
    /// 手动导入的、做过标注的、来自其他网站的 PDF 不会被自动删除。
    @discardableResult
    public func enforceCap(keep: Set<String> = []) async -> (archived: Int, released: Int, stuck: Int) {
        let cap = config.pdfCapMB * 1_048_576
        guard cap > 0 else { return (0, 0, 0) }
        let lib = store.library()
        var local = lib.order.compactMap { lib.papers[$0] }.filter { store.hasPDF($0.id) }
        var total = local.reduce(0) { $0 + ($1.pdfBytes ?? 0) }
        guard total > cap else { return (0, 0, 0) }
        local.sort { ($0.lastOpened ?? $0.added) < ($1.lastOpened ?? $1.added) }
        let backend = archiveBackend()
        var archived = 0, released = 0, stuck = 0
        for m in local where total > cap {
            if keep.contains(m.id) || isBusy(m.id) { continue }
            if backend != nil {
                if (try? await archivePDF(m.id)) != nil { archived += 1; total -= m.pdfBytes ?? 0 } else { stuck += 1 }
            } else if Engine.redownloadable(m), (m.pdfSource ?? "").contains("arxiv.org") {
                if (try? releasePDF(m.id)) != nil { released += 1; total -= m.pdfBytes ?? 0 }
            } else { stuck += 1 }
        }
        return (archived, released, stuck)
    }

    /// 各篇论文占用的空间。会遍历文件夹，放到后台线程执行。
    public func storageReport() async -> StorageReport {
        let lib = store.library()
        let store = self.store
        return await Task.detached(priority: .utility) { Engine.scanStorage(lib, store) }.value
    }

    nonisolated static func scanStorage(_ lib: Library, _ store: Store) -> StorageReport {
        let fm = FileManager.default
        var rep = StorageReport()
        for pid in lib.order {
            guard let m = lib.papers[pid] else { continue }
            var other = 0, pdf = 0
            if let en = fm.enumerator(at: store.paperDir(pid), includingPropertiesForKeys: [.fileSizeKey]) {
                while let f = en.nextObject() as? URL {
                    let n = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    if f.lastPathComponent == "paper.pdf" { pdf = n } else { other += n }
                }
            }
            let state = pdf > 0 ? "local" : (m.pdfState.flatMap { $0 == "local" ? nil : $0 } ?? "none")
            rep.items.append(.init(id: pid, title: m.title, state: state, pdfBytes: pdf > 0 ? pdf : (m.pdfBytes ?? 0), otherBytes: other,
                                   lastOpened: m.lastOpened ?? m.added, redownloadable: Engine.redownloadable(m)))
        }
        return rep
    }

    /// 把整个资料库复制到新位置（目标必须是空文件夹或不存在）。切换由调用方完成。
    public nonisolated static func copyLibrary(from: URL, to: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: to.path) {
            let items = (try? fm.contentsOfDirectory(atPath: to.path))?.filter { !$0.hasPrefix(".") } ?? []
            guard items.isEmpty else { throw FetchError.failed("目标文件夹不是空的，请选一个空文件夹") }
            try fm.removeItem(at: to)
        }
        try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: from, to: to)
    }
}
