import Foundation

/// 多台设备共用同一个云存储地址：像登录了同一个账号，论文、分析、笔记、批注、问答在各台设备之间自动同步。
///
/// 云端除了各篇论文的文件，还有三份记录：
///   library.json          论文列表（每篇论文带 updated 时间，合并时新的为准）
///   .sync/index.json      每个文件最新上传的版本（大小和修改时间），各台设备上传时合并进去
///   .sync/deleted.json    删除记录：一台设备删掉的论文，其他设备同步时也删掉
/// 同一个文件两边都改过时，修改时间新的为准，另一份放到本地的 .conflicts 文件夹里，不会丢。
extension Engine {
    static let deviceFields: Set<String> = ["pdfState", "archiveName", "lastOpened", "localFile", "pdfEdited"]

    func remoteJSON<T: Decodable>(_ backend: ArchiveBackend, _ name: String, _ type: T.Type) async -> T? {
        let tmp = store.root.appendingPathComponent(".sync/dl-\(UUID().uuidString)")
        defer { try? store.fm.removeItem(at: tmp) }
        guard (try? await backend.get(name, to: tmp)) != nil else { return nil }
        return store.readJSON(T.self, from: tmp)
    }

    func putJSON<T: Encodable>(_ backend: ArchiveBackend, _ value: T, _ name: String) async throws {
        let tmp = store.root.appendingPathComponent(".sync/up-\(UUID().uuidString)")
        defer { try? store.fm.removeItem(at: tmp) }
        store.writeJSON(value, to: tmp)
        try await backend.put(tmp, name: name)
    }

    /// 从云端拉取其他设备的改动：新论文、改过的论文信息和文件、删除记录。返回（新增、更新文件、删除）的数量
    @discardableResult
    public func pullFromCloud() async -> (added: Int, updated: Int, deleted: Int) {
        guard cloudEnabled, let backend = archiveBackend() else { return (0, 0, 0) }
        let target = syncTarget
        var added = 0, updated = 0, deleted = 0
        // 1. 删除记录
        let tomb = await remoteJSON(backend, ".sync/deleted.json", [String: Double].self) ?? [:]
        guard target == syncTarget else { return (0, 0, 0) }
        // 只删删除之前就有的；删除之后又重新导入的同一篇不受影响
        for (pid, t) in tomb where (store.meta(pid)?.added ?? .infinity) < t && !isBusy(pid) && isFromCurrentCloud(pid, state: syncState()) {
            store.deletePaper(pid); forgetSync(pid); deleted += 1
            onPaperChanged?(pid)
        }
        // 2. 论文列表：别的设备新加的论文加进来（先标成在云端，打开时取回），两边都有的按 updated 新的为准
        if let remote = await remoteJSON(backend, "library.json", Library.self), target == syncTarget {
            var lib = store.library()
            var changed = false
            for pid in remote.order {
                guard var r = remote.papers[pid], r.added >= (tomb[pid] ?? 0) else { continue }
                if var l = lib.papers[pid] {
                    guard (r.updated ?? 0) > (l.updated ?? 0) else { continue }
                    // 设备自己的状态（PDF 在不在本地、最近打开）保留本机的
                    r.pdfState = l.pdfState; r.archiveName = l.archiveName; r.archiveTarget = l.archiveTarget; r.lastOpened = l.lastOpened; r.localFile = l.localFile; r.pdfEdited = l.pdfEdited
                    // 本机已有的资料仍以它保存时的目录为准。
                    if store.fm.fileExists(atPath: store.paperDir(pid).path) { r.folder = l.folder }
                    l = r
                    lib.papers[pid] = l
                } else {
                    r.lastOpened = nil; r.localFile = nil
                    r.pdfState = "archived"
                    r.archiveName = "papers/" + (r.folder ?? pid) + "/paper.pdf"
                    r.archiveTarget = target
                    lib.papers[pid] = r
                    lib.order.append(pid)
                    var st = syncState(); st.cloud.insert(pid); saveSync(st)
                    added += 1
                }
                changed = true
            }
            let removed = (lib.deletedCollections ?? [:]).merging(remote.deletedCollections ?? [:], uniquingKeysWith: max)
            var collections = lib.collections ?? []
            for collection in remote.collections ?? [] {
                if let index = collections.firstIndex(where: { $0.id == collection.id }) {
                    if (collection.updated ?? 0) > (collections[index].updated ?? 0) { collections[index] = collection }
                } else { collections.append(collection) }
            }
            collections.removeAll { removed[$0.id] != nil }
            if collections != (lib.collections ?? []) || removed != (lib.deletedCollections ?? [:]) {
                lib.collections = collections
                lib.deletedCollections = removed
                for id in lib.order {
                    lib.papers[id]?.collections?.removeAll { removed[$0] != nil }
                }
                changed = true
            }
            if changed { store.saveLibrary(lib) }
        }
        // 个性化设置：新的为准；使用痕迹：两边合并
        if let rp = await remoteJSON(backend, "personal.json", PersonalSettings.self), target == syncTarget { adoptPersonal(rp) }
        if let ru = await remoteJSON(backend, "usage.json", [UsageEvent].self), target == syncTarget { _ = store.mergeUsage(ru) }
        // 提示词定制：新的为准
        if let rc = await remoteJSON(backend, "prompts/custom.json", PromptCustom.self), target == syncTarget, rc.updated > prompts.custom().updated {
            store.writeJSON(rc, to: prompts.customURL)
        }
        // 3. 文件：别的设备改过、本机没动过的，下载新版本
        if let index = await remoteJSON(backend, ".sync/index.json", [String: [String: SyncFile]].self), target == syncTarget {
            var st = syncState()
            for (pid, files) in index where store.meta(pid) != nil {
                if st.cloud.contains(pid) {
                    guard isFromCurrentCloud(pid, state: st) else { continue }
                    var rec = st.files[pid] ?? [:]
                    for (rel, f) in files where (rec[rel]?.mtime ?? 0) < f.mtime { rec[rel] = f }
                    st.files[pid] = rec
                    if let target { st.origins?[pid] = SyncState.Origin(target: target, files: rec) }
                    continue
                }
                guard !isBusy(pid) else { continue }
                let dir = store.paperDir(pid)
                let local = Engine.scan(dir)
                var rec = st.files[pid] ?? [:]
                var got = false
                for (rel, f) in files where rec[rel] != f && f.mtime > (rec[rel]?.mtime ?? 0) && local[rel] != f {
                    if rel == "paper.pdf", local[rel] == nil { rec[rel] = f; continue }   // PDF 等要看原文时再下载
                    let dest = dir.appendingPathComponent(rel)
                    if let l = local[rel], l != rec[rel] {
                        // 两边都改过：新的为准，另一份留在 .conflicts
                        if l.mtime >= f.mtime { continue }
                        let keep = store.root.appendingPathComponent(".conflicts/\(dir.lastPathComponent)/\(Int(l.mtime))-\(rel.replacingOccurrences(of: "/", with: "_"))")
                        try? store.fm.createDirectory(at: keep.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? store.fm.copyItem(at: dest, to: keep)
                    }
                    guard (try? await backend.get(remoteDir(pid) + "/" + rel, to: dest)) != nil else { continue }
                    guard target == syncTarget else { return (added, updated, deleted) }
                    // 修改时间设成和云端一致，避免下载下来又被当成本机的改动传回去
                    try? store.fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: f.mtime)], ofItemAtPath: dest.path)
                    if let now = Engine.scan(dir)[rel] { rec[rel] = now }
                    got = true
                }
                st.files[pid] = rec
                if got { updated += 1; dropCaches(keep: nil); onPaperChanged?(pid) }
            }
            if target == syncTarget { saveSync(st) }
        }
        if added + updated + deleted > 0 { syncStatus = "已从云端同步：新增 \(added) 篇、更新 \(updated) 篇" + (deleted > 0 ? "、删除 \(deleted) 篇" : "") }
        return (added, updated, deleted)
    }

    /// 把本机上传过的文件合并进云端的总记录
    func pushIndex(_ backend: ArchiveBackend) async throws {
        var index = await remoteJSON(backend, ".sync/index.json", [String: [String: SyncFile]].self) ?? [:]
        let st = syncState()
        let lib = store.library()
        for pid in lib.order {
            var e = index[pid] ?? [:]
            for (rel, f) in st.files[pid] ?? [:] where (e[rel]?.mtime ?? 0) <= f.mtime { e[rel] = f }
            index[pid] = e
        }
        for pid in index.keys where lib.papers[pid] == nil { index[pid] = nil }
        try await putJSON(backend, index, ".sync/index.json")
    }

    /// 记下删除，其他设备同步时也删掉
    func pushTombstones(_ backend: ArchiveBackend, _ ids: [String]) async {
        var tomb = await remoteJSON(backend, ".sync/deleted.json", [String: Double].self) ?? [:]
        for id in ids { tomb[id] = Date().timeIntervalSince1970 }
        try? await putJSON(backend, tomb, ".sync/deleted.json")
    }
}
