import CryptoKit
import Foundation

/// 云端同步：设置了云存储（WebDAV 或文件夹）时，资料库的内容都以云端为准，本地只是缓存。
///
/// 云端的目录结构和本地资料库一样：
///   papers/<论文文件夹>/…   每篇论文的 PDF、对话、笔记、批注、翻译、全文文字
///   library.json            论文列表
///   personal.json、usage.json  个性化设置和使用痕迹
///   prompts/                改过的阅读边界
///   .sync/manifest.json     每个文件上传时的大小和修改时间，换电脑时用它恢复
///   backups/library-日期.json  每天一份论文列表的快照
/// 本地只留：config.json（基础设置）、同步记录，以及最近用过的论文。
/// 本地超过上限时，从最久没打开的论文开始，把已经完整上传的整篇从本地移除（只留列表里显示用的概览和阅读进度），
/// 打开时再从云端取回；PDF 等到要看原文时才下载。
public struct SyncFile: Codable, Hashable, Sendable {
    public var size: Int
    public var mtime: Double
}

public struct SyncState: Codable, Sendable {
    struct Origin: Codable, Sendable {
        var target: String
        var files: [String: SyncFile]
    }

    /// 本机的上传回执只适用于这个存储位置。
    var target: String?
    var origins: [String: Origin]?

    /// 每篇论文已经上传的文件（键：论文 id → 相对路径），"_shared" 是资料库层面的文件
    public var files: [String: [String: SyncFile]] = [:]
    /// 只在云端、本地已经移除的论文
    public var cloud: Set<String> = []
    public var lastBackup = ""
    public var lastSync: Double = 0
    public init() {}
}

extension Engine {
    static let keepWhenEvicted: Set<String> = ["summary.txt", "progress.json"]
    static let sharedKey = "_shared"

    public var cloudEnabled: Bool { config.cloudSync && config.archive.kind != "none" && archiveBackend() != nil }

    var syncURL: URL { store.root.appendingPathComponent(".sync/state.json") }

    var syncTarget: String? { Self.archiveIdentifier(config.archive) }

    static func archiveIdentifier(_ archive: ArchiveConfig) -> String? {
        let identifier: [String]
        switch archive.kind {
        case "folder" where !archive.path.isEmpty:
            identifier = ["folder", URL(fileURLWithPath: archive.path).standardizedFileURL.resolvingSymlinksInPath().path]
        case "webdav" where !archive.url.isEmpty:
            let normalized = archive.url.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
            identifier = ["webdav", normalized, archive.user]
        default:
            return nil
        }
        return SHA256.hash(data: Data(identifier.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func syncState() -> SyncState {
        var state = store.readJSON(SyncState.self, from: syncURL) ?? SyncState()
        let target = syncTarget
        guard state.target != target else { return state }
        var origins = state.origins ?? [:]
        if let previous = state.target {
            for id in state.cloud where origins[id] == nil { origins[id] = SyncState.Origin(target: previous, files: state.files[id] ?? [:]) }
        }
        if let target, state.target == nil, state.origins == nil {
            // 旧记录没有来源标识。保留仅云端条目的恢复索引，本地文件重新上传确认。
            for id in state.cloud { origins[id] = SyncState.Origin(target: target, files: state.files[id] ?? [:]) }
        }
        state.files = [:]
        state.lastBackup = ""
        state.lastSync = 0
        state.target = target
        state.origins = origins
        for (id, origin) in origins where origin.target == target { state.files[id] = origin.files }
        return state
    }

    func saveSync(_ state: SyncState) { store.writeJSON(state, to: syncURL) }

    func requireSyncTarget(_ target: String?) throws {
        guard target == syncTarget else { throw FetchError.failed("云存储位置已更改，请重新同步") }
    }

    func isFromCurrentCloud(_ id: String, state: SyncState) -> Bool {
        guard let origin = state.origins?[id] else { return true }
        return origin.target == state.target
    }

    public func isInCloud(_ pid: String) -> Bool { syncState().cloud.contains(pid) }

    /// 论文文件夹在云端的路径
    func remoteDir(_ pid: String) -> String { "papers/" + store.paperDir(pid).lastPathComponent }

    /// 一个目录里的所有文件（相对路径 → 大小和修改时间），跳过隐藏文件
    public nonisolated static func scan(_ dir: URL, descend: Bool = true) -> [String: SyncFile] {
        var out: [String: SyncFile] = [:]
        let base = dir.standardizedFileURL.path
        guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey], options: descend ? [.skipsHiddenFiles] : [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { return out }
        while let f = en.nextObject() as? URL {
            guard let v = try? f.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]), v.isRegularFile == true else { continue }
            let rel = String(f.standardizedFileURL.path.dropFirst(base.count + 1))
            out[rel] = SyncFile(size: v.fileSize ?? 0, mtime: v.contentModificationDate?.timeIntervalSince1970 ?? 0)
        }
        return out
    }

    /// 上传一篇论文里有变化的文件，返回上传了几个
    @discardableResult
    public func syncPaper(_ pid: String) async throws -> Int {
        guard cloudEnabled, let backend = archiveBackend(), store.meta(pid) != nil else { return 0 }
        var st = syncState()
        guard !st.cloud.contains(pid) else { return 0 }
        let target = syncTarget
        let dir = store.paperDir(pid)
        let remote = "papers/" + dir.lastPathComponent
        let local = Engine.scan(dir)
        var done = st.files[pid] ?? [:]
        var n = 0
        for (rel, f) in local.sorted(by: { $0.key < $1.key }) where done[rel] != f {
            try await backend.put(dir.appendingPathComponent(rel), name: remote + "/" + rel)
            try requireSyncTarget(target)
            guard store.meta(pid) != nil, store.paperDir(pid) == dir else { throw FetchError.failed("论文目录已更改，请重新同步") }
            done[rel] = f
            n += 1
        }
        // 本地已删除的文件（例如清空了问答）从记录里去掉；云端的旧文件保留，作为备份
        for rel in done.keys where local[rel] == nil { done[rel] = nil }
        st = syncState()
        st.files[pid] = done
        if !done.isEmpty, store.meta(pid)?.folderSyncLocked != true { store.updateMeta(pid) { $0.folderSyncLocked = true } }
        saveSync(st)
        return n
    }

    /// 上传资料库层面的文件：论文列表、个性化设置、使用痕迹、改过的阅读边界、同步记录，以及每天一份论文列表的快照
    func syncShared() async throws {
        guard cloudEnabled, let backend = archiveBackend() else { return }
        let target = syncTarget
        // 先合并别的设备的改动，再上传，免得覆盖掉别人新加的论文。
        await pullFromCloud()
        try requireSyncTarget(target)
        var st = syncState()
        var done = st.files[Engine.sharedKey] ?? [:]
        var local: [String: SyncFile] = [:]
        let rootFiles = Engine.scan(store.root, descend: false)
        // 论文列表，以及跟着研究者走的个性化设置和使用痕迹
        for name in ["library.json", "personal.json", "usage.json"] { if let f = rootFiles[name] { local[name] = f } }
        for (sub, dir) in [("prompts", store.userPromptsDir)] {
            for (rel, f) in Engine.scan(dir) { local[sub + "/" + rel] = f }
        }
        let foreign = st.cloud.filter { !isFromCurrentCloud($0, state: st) }
        for (rel, f) in local.sorted(by: { $0.key < $1.key }) where done[rel] != f {
            if rel == "library.json", !foreign.isEmpty {
                var library = store.library()
                library.order.removeAll { foreign.contains($0) }
                for id in foreign { library.papers[id] = nil }
                try await putJSON(backend, library, rel)
            } else {
                try await backend.put(store.root.appendingPathComponent(rel), name: rel)
            }
            try requireSyncTarget(target)
            done[rel] = f
        }
        st.files[Engine.sharedKey] = done
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd"
        let today = f.string(from: Date())
        if st.lastBackup != today, store.fm.fileExists(atPath: store.root.appendingPathComponent("library.json").path) {
            try await backend.put(store.root.appendingPathComponent("library.json"), name: "backups/library-\(today).json")
            try requireSyncTarget(target)
            st.lastBackup = today
        }
        let current = syncState()
        st.cloud = current.cloud
        st.origins = current.origins
        st.files = current.files
        st.files[Engine.sharedKey] = done
        st.lastSync = Date().timeIntervalSince1970
        saveSync(st)
        // 同步记录本身也传上去，换电脑时据此恢复；再把上传过的文件合并进各设备共用的总记录
        var manifest = st
        manifest.target = nil
        manifest.origins = nil
        manifest.cloud.subtract(foreign)
        try await putJSON(backend, manifest, ".sync/manifest.json")
        try requireSyncTarget(target)
        try await pushIndex(backend)
    }

    /// 同步整个资料库。返回上传的文件数和出错的论文数
    @discardableResult
    public func syncAll() async -> (uploaded: Int, failed: Int) {
        guard cloudEnabled, !syncing else { return (0, 0) }
        syncing = true
        defer { syncing = false }
        var up = 0, failed = 0, lastErr = ""
        // 先拉取别的设备的改动（两边都改过时新的为准），再上传本机的改动
        await pullFromCloud()
        for pid in store.library().order where !isBusy(pid) {
            do { up += try await syncPaper(pid) } catch { failed += 1; lastErr = error.localizedDescription }
        }
        do { try await syncShared() } catch { failed += 1; lastErr = error.localizedDescription }
        let t = DateFormatter()
        t.dateFormat = "HH:mm"
        syncStatus = failed == 0 ? "已同步到云端（\(t.string(from: Date()))）" : "同步出错：\(lastErr)"
        return (up, failed)
    }

    /// 论文有变化后几秒再同步，避免连续修改时反复上传
    public func scheduleSync(_ pid: String) {
        guard cloudEnabled else { return }
        pendingSync.insert(pid)
        syncTimer?.cancel()
        syncTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(8e9 * (self?.recoveryScale ?? 1)))
            guard let self, !Task.isCancelled else { return }
            let ids = self.pendingSync
            self.pendingSync = []
            await self.pullFromCloud()
            var failed = false
            for id in ids where !self.isBusy(id) {
                do { try await self.syncPaper(id) } catch { failed = true; self.syncStatus = "同步出错：\(error.localizedDescription)" }
            }
            do { try await self.syncShared() } catch {
                failed = true
                self.syncStatus = "同步出错：\(error.localizedDescription)"
            }
            if !failed {
                self.syncStatus = "已同步到云端（\(Engine.hm(Date())))"
                await self.enforceLocalCap(keep: [])
            }
        }
    }

    /// 这篇论文本地的文件是否都已经上传
    public func isFullySynced(_ pid: String) -> Bool {
        let st = syncState()
        guard cloudEnabled, isFromCurrentCloud(pid, state: st) else { return false }
        return st.cloud.contains(pid) || Engine.scan(store.paperDir(pid)) == (st.files[pid] ?? [:])
    }

    /// 把一篇已经完整上传的论文从本地移除（列表里显示用的总结和阅读进度留着）
    public func evictPaper(_ pid: String) async throws {
        guard cloudEnabled else { throw FetchError.failed("还没有设置云存储") }
        guard !isInCloud(pid) else { return }
        let target = syncTarget
        try await syncPaper(pid)
        try requireSyncTarget(target)
        guard isFullySynced(pid) else { throw FetchError.failed("还有文件没上传完，先保留在本地") }
        let st0 = syncState()
        let files = st0.files[pid] ?? [:]
        guard !files.isEmpty else { return }
        let dir = store.paperDir(pid)
        var st = syncState()
        if let target {
            var origins = st.origins ?? [:]
            origins[pid] = SyncState.Origin(target: target, files: files)
            st.origins = origins
        }
        st.cloud.insert(pid)
        // 先落盘取回的路径，再移除已确认上传的本地副本。
        try store.fm.createDirectory(at: syncURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(st).write(to: syncURL, options: .atomic)
        for rel in files.keys where !Engine.keepWhenEvicted.contains(rel) {
            try? store.fm.removeItem(at: dir.appendingPathComponent(rel))
        }
        if files["paper.pdf"] != nil {
            store.updateMeta(pid) { $0.pdfState = "archived"; $0.archiveName = self.remoteDir(pid) + "/paper.pdf"; $0.archiveTarget = target }
        }
        dropCaches(keep: nil)
        onPaperChanged?(pid)
    }

    /// 在云端的论文取回本地（PDF 除外，要看原文时再下载）
    public func ensureLocal(_ pid: String, _ run: LiveRun? = nil) async throws {
        let state = syncState()
        guard state.cloud.contains(pid) else { return }
        guard isFromCurrentCloud(pid, state: state) else {
            throw FetchError.failed("这篇论文还在原云存储。请切回原位置并取回后，再同步到新的位置")
        }
        if let t = localTasks[pid] { try await t.value; return }
        let t = Task { @MainActor [unowned self] in
            guard let backend = self.archiveBackend() else { throw FetchError.failed("这篇论文在云端，但云存储没有设置或已被修改（设置 → 存储）") }
            run?.addLog("从云端取回这篇论文…")
            let target = self.syncTarget
            let files = self.syncState().files[pid] ?? [:]
            let dir = self.store.paperDir(pid)
            for rel in files.keys where rel != "paper.pdf" && !self.store.fm.fileExists(atPath: dir.appendingPathComponent(rel).path) {
                try await backend.get(self.remoteDir(pid) + "/" + rel, to: dir.appendingPathComponent(rel))
                try self.requireSyncTarget(target)
            }
            // 下载下来的文件修改时间变了，按现在的时间重新记一遍，避免被当成改动再传一次
            var st = self.syncState()
            let now = Engine.scan(dir)
            var rec = st.files[pid] ?? [:]
            for (rel, f) in now where rec[rel]?.size == f.size { rec[rel] = f }
            st.files[pid] = rec
            st.cloud.remove(pid)
            st.origins?[pid] = nil
            self.saveSync(st)
            self.onPaperChanged?(pid)
        }
        localTasks[pid] = t
        defer { localTasks[pid] = nil }
        try await t.value
    }

    /// 本地缓存的总大小（所有论文文件夹）
    public func localCacheBytes() -> Int {
        Engine.scan(store.papersDir).values.reduce(0) { $0 + $1.size }
    }

    /// 本地超过上限时，从最久没打开的论文开始，把已经完整上传的整篇移到云端
    @discardableResult
    public func enforceLocalCap(keep: Set<String>) async -> Int {
        let cap = config.pdfCapMB * 1_048_576
        guard cloudEnabled, cap > 0 else { return 0 }
        var total = localCacheBytes()
        guard total > cap else { return 0 }
        let lib = store.library()
        let st = syncState()
        let order = lib.order.compactMap { lib.papers[$0] }.filter { !st.cloud.contains($0.id) }.sorted { ($0.lastOpened ?? $0.added) < ($1.lastOpened ?? $1.added) }
        var n = 0
        for m in order where total > cap {
            if keep.contains(m.id) || isBusy(m.id) { continue }
            let size = Engine.scan(store.paperDir(m.id)).filter { !Engine.keepWhenEvicted.contains($0.key) }.values.reduce(0) { $0 + $1.size }
            if (try? await evictPaper(m.id)) != nil { n += 1; total -= size }
        }
        if n > 0 { syncStatus = "本地超过上限，已把 \(n) 篇最久没打开的论文移到云端" }
        return n
    }

    /// 换电脑或重装后，从云端恢复资料库：论文列表、提示词、多篇对比和同步记录。论文本身打开时再取回
    public func restoreFromCloud() async throws -> Int {
        guard let backend = archiveBackend() else { throw FetchError.failed("请先设置云存储") }
        guard store.library().order.isEmpty else { throw FetchError.failed("本地资料库不是空的。恢复只用于空资料库，以免覆盖本地内容") }
        let target = syncTarget
        let tmp = store.root.appendingPathComponent(".sync/remote-manifest.json")
        try await backend.get(".sync/manifest.json", to: tmp)
        guard var st = store.readJSON(SyncState.self, from: tmp) else { throw FetchError.failed("云端的同步记录读不出来") }
        try requireSyncTarget(target)
        st.target = target
        st.origins = nil
        try await backend.get("library.json", to: store.root.appendingPathComponent("library.json"))
        store.reloadLibrary()
        for rel in (st.files[Engine.sharedKey] ?? [:]).keys where rel != "library.json" {
            try? await backend.get(rel, to: store.root.appendingPathComponent(rel))
        }
        let lib = store.library()
        st.cloud = Set(lib.order)
        for pid in lib.order {
            let dir = store.paperDir(pid)
            for rel in Engine.keepWhenEvicted where st.files[pid]?[rel] != nil { try? await backend.get(remoteDir(pid) + "/" + rel, to: dir.appendingPathComponent(rel)) }
            if st.files[pid]?["paper.pdf"] != nil { store.updateMeta(pid) { $0.pdfState = "archived"; $0.archiveName = self.remoteDir(pid) + "/paper.pdf"; $0.archiveTarget = target } }
        }
        saveSync(st)
        try? store.fm.removeItem(at: tmp)
        // 换了电脑：研究方向、画像、阅读偏好跟着回来
        if let p = store.personal() { adoptPersonal(p, force: true) }
        return lib.order.count
    }

    /// 打开一篇只在云端的论文时取回本地
    @discardableResult
    public func fetchFromCloud(_ pid: String) -> LiveRun {
        start(kind: "local", pid: pid, title: "从云端取回", key: "\(pid):local") { [unowned self] run in
            try await self.ensureLocal(pid, run)
        }
    }

    /// 删除论文时一并删除云端的副本：整篇论文的文件夹，以及以前单独归档的 PDF。要在删除本地之前调用（需要论文的文件夹名）
    public func deleteRemote(_ ids: [String]) -> () async -> Void {
        guard let backend = archiveBackend() else { return {} }
        let targets = ids.flatMap { pid -> [String] in
            var t = [remoteDir(pid) + "/"]
            if let a = store.meta(pid)?.archiveName, !a.hasPrefix("papers/") { t.append(a) }
            return t
        }
        return { [weak self] in
            for t in targets { try? await backend.delete(t) }
            await self?.pushTombstones(backend, ids)
            // 论文列表也传一次，云端的列表和本地保持一致
            try? await self?.syncShared()
        }
    }

    /// 删除论文时去掉它的同步记录
    public func forgetSync(_ pid: String) {
        var st = syncState()
        st.files[pid] = nil
        st.cloud.remove(pid)
        st.origins?[pid] = nil
        saveSync(st)
    }
}
