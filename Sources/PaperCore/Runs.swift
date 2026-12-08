import Combine
import Foundation

/// 限制同时进行的模型调用数
public actor Limiter {
    private var limit: Int
    private var used = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(_ limit: Int) { self.limit = max(1, limit) }

    public func set(_ n: Int) {
        limit = max(1, n)
        while used < limit, !waiters.isEmpty { used += 1; waiters.removeFirst().resume() }
    }

    public func acquire() async {
        if used < limit { used += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    public func release() {
        if used <= limit, !waiters.isEmpty { waiters.removeFirst().resume() } else { used = max(0, used - 1) }
    }
}

/// 流式输出的缓冲。模型的回调在后台线程上，先攒在这里，再按固定节奏刷新到界面，避免每个字都触发一次重绘。
final class RunBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var text = "", think = ""
    private var replace: String?
    private var notes: [String] = []
    private var scheduled = false

    /// 返回 true 表示需要安排一次刷新
    func add(text t: String = "", think k: String = "", note: String? = nil, replace r: String? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let r { replace = r; text = "" } else { text += t }
        think += k
        if let note { notes.append(note) }
        if scheduled { return false }
        scheduled = true
        return true
    }

    func take() -> (text: String, think: String, replace: String?, notes: [String]) {
        lock.lock(); defer { lock.unlock() }
        let out = (text, think, replace, notes)
        text = ""; think = ""; replace = nil; notes = []; scheduled = false
        return out
    }
}

/// 一次正在进行（或刚结束）的任务：回答、批量获取全文、翻译、检索、分类等
@MainActor
public final class LiveRun: ObservableObject, Identifiable {
    public enum Status: String { case queued, running, done, error, cancelled }

    public nonisolated let id = UUID()
    public let kind: String
    public let paperID: String?
    public let moduleID: String?
    public let title: String
    public let created = Date()
    public internal(set) var finished: Date?

    @Published public internal(set) var status: Status = .queued
    @Published public internal(set) var error = ""
    @Published public internal(set) var text = ""
    @Published public internal(set) var think = ""
    @Published public internal(set) var log: [String] = []
    @Published public internal(set) var model = ""
    @Published public internal(set) var done = 0
    @Published public internal(set) var total = 0
    /// 订阅额度用尽、正在等待重置时的恢复时间
    @Published public internal(set) var waitingUntil: Date?

    var task: Task<Void, Never>?
    var children: [LiveRun] = []
    private nonisolated let buffer = RunBuffer()

    init(kind: String, paperID: String?, moduleID: String?, title: String) {
        self.kind = kind
        self.paperID = paperID
        self.moduleID = moduleID
        self.title = title
    }

    public var isActive: Bool { status == .queued || status == .running }

    public func cancel() {
        task?.cancel()
        children.forEach { $0.cancel() }
        // 立刻标成已停止：界面马上有反应，同一类任务也可以马上重新开始，不用等正在进行的网络请求返回
        if isActive { finish(.cancelled) }
    }

    /// 等任务结束
    public func wait() async { await task?.value }

    func addLog(_ s: String) { log.append(s) }

    /// 可以在任意线程调用
    nonisolated func feed(_ ev: LLMEvent) {
        let need: Bool
        switch ev {
        case let .text(t): need = buffer.add(text: t)
        case let .thinking(t): need = buffer.add(think: t)
        case let .note(n): need = buffer.add(note: n)
        }
        if need { schedule() }
    }

    private nonisolated func schedule() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [weak self] in
            MainActor.assumeIsolated { self?.flush() }
        }
    }

    func flush() {
        let p = buffer.take()
        if let r = p.replace { text = r + p.text } else if !p.text.isEmpty { text += p.text }
        if !p.think.isEmpty { think += p.think }
        if !p.notes.isEmpty { log += p.notes }
    }

    func resetLive() {
        _ = buffer.take()
        text = ""
        think = ""
    }

    func finish(_ s: Status, _ err: String = "") {
        flush()
        status = s
        error = err
        finished = Date()
        waitingUntil = nil
    }

    /// 结束后不再需要流式内容（结果已经写到磁盘），释放掉省内存
    func releaseBuffers() {
        text = ""
        think = ""
    }
}
