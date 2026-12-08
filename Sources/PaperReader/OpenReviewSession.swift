import AppKit
import PaperCore
import WebKit

/// 通过内置浏览器访问 OpenReview。OpenReview 有 Cloudflare 人机验证，普通网络请求会被拦；
/// 在真正的浏览器环境里过一次验证后，就能直接调它的接口拿论文信息、评分和 PDF。
/// 浏览器只在需要时创建，空闲一分钟后销毁，平时不占内存。验证状态保存在系统的网站数据里，下次不用重新验证。
@MainActor
final class OpenReviewSession: NSObject {
    static let shared = OpenReviewSession()
    private var web: WKWebView?
    private var window: NSWindow?
    private var idle: Timer?
    private var busy = false

    private func webView() -> WKWebView {
        idle?.invalidate()
        if let web { return web }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"
        let w = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 640), configuration: cfg)
        web = w
        return w
    }

    private func showWindow() {
        guard let web else { return }
        if window == nil {
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 640), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            win.title = "OpenReview 人机验证：完成后会自动继续"
            win.isReleasedWhenClosed = false
            win.contentView = web
            win.center()
            window = win
        }
        window?.makeKeyAndOrderFront(nil)
    }

    private func release() {
        idle?.invalidate()
        idle = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.busy else { return }
                self.window?.close()
                self.window = nil
                self.web = nil
            }
        }
    }

    private func js(_ body: String, _ args: [String: Any] = [:]) async -> [String: Any] {
        guard let web else { return [:] }
        return ((try? await web.callAsyncJavaScript(body, arguments: args, in: nil, contentWorld: .page)) as? [String: Any]) ?? [:]
    }

    /// interactive = false 时只在后台尝试，不弹窗口（自测用）
    func fetch(forumID: String, wantPDF: Bool, interactive: Bool = true, log: @escaping @MainActor (String) -> Void) async throws -> OpenReviewPayload {
        while busy { try await Task.sleep(nanoseconds: 400_000_000) }
        busy = true
        defer { busy = false; release() }
        let web = webView()
        let forum = "https://openreview.net/forum?id=\(forumID)"
        if web.url?.host != "openreview.net" || web.url?.path.hasPrefix("/challenge") == true {
            log("打开 OpenReview…")
            web.load(URLRequest(url: URL(string: forum)!))
        }
        let api = "https://api2.openreview.net/notes?forum=\(forumID)&limit=1000"
        let probe = """
        try {
          const r = await fetch(url, {credentials: 'include'});
          const t = await r.text();
          return {status: r.status, body: r.ok ? t : t.slice(0, 300)};
        } catch (e) { return {status: -1, body: String(e)}; }
        """
        var notes: Data?
        var shown = false
        for attempt in 0..<150 {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: attempt == 0 ? 1_500_000_000 : 1_200_000_000)
            if web.isLoading, attempt < 6 { continue }
            let r = await js(probe, ["url": api])
            let status = r["status"] as? Int ?? -1
            if status == 200, let body = r["body"] as? String { notes = Data(body.utf8); break }
            if status == 429 { log("OpenReview 限流，稍等…"); try await Task.sleep(nanoseconds: 8_000_000_000); continue }
            if status == 403 || status == -1 {
                // 需要验证：跳到验证页，它通过后会回到论文页面
                if attempt == 3 || (attempt > 3 && attempt % 25 == 0), web.url?.path.hasPrefix("/challenge") != true {
                    web.load(URLRequest(url: URL(string: "https://openreview.net/challenge?redirect=" + forum.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)!))
                }
                if attempt >= 8, !shown {
                    guard interactive else { throw FetchError.failed("需要人机验证（后台模式下不弹出窗口）") }
                    shown = true
                    log("需要完成一次 OpenReview 人机验证，请在弹出的窗口里操作")
                    showWindow()
                }
            } else if status >= 400 {
                throw FetchError.failed("OpenReview 返回 HTTP \(status)：\(r["body"] as? String ?? "")")
            }
        }
        window?.orderOut(nil)
        guard let notes else { throw FetchError.failed("等待人机验证超时") }
        log("已取得审稿数据")

        var pdf: Data?
        if wantPDF {
            log("下载 PDF…")
            if web.url?.host != "openreview.net" || web.url?.path.hasPrefix("/challenge") == true {
                web.load(URLRequest(url: URL(string: forum)!))
                try await Task.sleep(nanoseconds: 2_500_000_000)
            }
            let grab = """
            try {
              const r = await fetch('/pdf?id=' + id, {credentials: 'include'});
              if (!r.ok) return {status: r.status};
              const blob = await r.blob();
              const data = await new Promise((ok, bad) => { const f = new FileReader(); f.onload = () => ok(f.result); f.onerror = bad; f.readAsDataURL(blob); });
              return {status: 200, data: data.slice(data.indexOf(',') + 1)};
            } catch (e) { return {status: -1, err: String(e)}; }
            """
            for _ in 0..<3 {
                let r = await js(grab, ["id": forumID])
                if let s = r["data"] as? String, let d = Data(base64Encoded: s), d.prefix(4) == Data("%PDF".utf8) { pdf = d; break }
                try await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        return OpenReviewPayload(notesJSON: notes, pdf: pdf)
    }
}
