import Foundation
import WebKit
import UIKit

// MARK: - 漫画蜂源（maofly.com）
//
// 2026-12-06 实况取证结论（tools/probe_maofly_*.py）：
// - 全站 HTML 页均被 ParkLogic 广告墙包裹：GET 任何页面返回 5.6KB 的
//   "Redirecting..." 门页，其 JS 把指纹 POST 到 router.parklogic.com，
//   响应为广告跳转 URL（点击链尽头是 pushub/tiktok/backtorr 等广告域）。
// - 纯 HTTP 模拟（requests/指纹变体/地区变体）15/15 全部回广告 URL；
//   桌面 Chromium 真实过门同样被广告劫持，且门页 history 已被 replace。
// - 判断依据：路由决策疑似按 IP 段配置，手机蜂窝网络与宽带可能不同。
//   因此本源采用【WebView 真实过门】：让广告链在 WKWebView 里自然跑完，
//   轮询页面归属，落到广告域就把目标 URL 拉回来（模拟用户"回头"），
//   一旦路由放行真内容（响应直接回 HTML）立即抓取 outerHTML。
// - PC 宽带 IP 实测从未放行，所以本源 boot 可能以"广告墙拦截"告终，
//   UI 会如实展示状态；若手机网络下放行，解析器按通用模板正则取数。

// MARK: - 过门 WebView 引擎（漫画蜂专用，页面级抓取）

final class GateWebView: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let shared = GateWebView()

    private var wv: WKWebView?
    private weak var keeperWindow: UIWindow?   // 挂到窗口上保证 JS 定时器不被节流

    @MainActor
    private func ensureWebView() -> WKWebView {
        if let w = wv { return w }
        let cfg = WKWebViewConfiguration()
        let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 60), configuration: cfg)
        w.customUserAgent = AppUA
        w.navigationDelegate = self
        w.uiDelegate = self
        w.isHidden = true
        // 挂到 key window（alpha≈0）以保证离屏 JS 正常执行
        if let win = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first {
            w.alpha = 0.01
            win.addSubview(w)
            keeperWindow = win
        }
        wv = w
        return w
    }

    // MARK: 页面抓取（过门 + 广告链处理 + 内容判定）

    /// 抓取 maofly 页面 HTML。
    /// 策略：加载目标 → 每 2s 检查 location.href →
    ///   · 落到广告域：先等 1 轮（部分链会自动回跳），随后 location.replace 拉回目标
    ///   · 停在门页：等待 JS 完成；每 4 轮强制 reload 重跑一次
    ///   · 真内容（无门标记且体量足够）：同步 cookie → 返回 outerHTML
    @MainActor
    func fetch(_ url: String, maxRounds: Int = 20) async throws -> String {
        let w = ensureWebView()
        guard let u = URL(string: url) else { throw SourceErr.invalidData }
        let targetHost = u.host ?? ""

        w.load(URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData))

        var lastAdHost = ""
        for round in 0..<maxRounds {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let href = await eval("location.href") as String
            if href.isEmpty { continue }

            if !href.contains("maofly.com") {
                // 广告域：给链路一轮自动回跳的机会，之后拉回目标页
                let adHost = URL(string: href)?.host ?? href
                if adHost == lastAdHost || round >= 2 {
                    _ = await eval("location.replace('\(url)')")
                    lastAdHost = ""
                } else {
                    lastAdHost = adHost
                }
                continue
            }

            let html = await eval("document.documentElement.outerHTML") as String
            if html.contains("parklogic") || html.contains(">Redirecting...<") {
                // 门页仍在跑：偶尔 reload 重跑挑战
                if round % 4 == 3 { w.reload() }
                continue
            }
            if html.count > 8000 {
                await syncCookies()
                return html
            }
        }
        throw SourceErr.unavailable
    }

    @MainActor
    private func eval(_ js: String) async -> String {
        await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
            wv?.evaluateJavaScript(js) { result, _ in
                cont.resume(returning: result as? String ?? "")
            }
        }
    }

    private func syncCookies() async {
        let cs = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        for c in cs { HTTPCookieStorage.shared.setCookie(c) }
    }

    // MARK: 导航策略：拦掉非 http(s)（App Store / scheme 唤起）

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let u = navigationAction.request.url, u.scheme != nil,
           u.scheme != "https" && u.scheme != "http" && u.scheme != "about" {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(.allow)
    }

    // MARK: 广告弹窗（target=_blank）一律取消

    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        nil
    }
}

// MARK: - 漫画蜂源实现

final class MaoflySource: ComicSource {
    let id = "maofly"
    let displayName = "漫画蜂"
    var onState: ((Bool, String) -> Void)?

    private(set) var isBooted = false
    private var base = "https://www.maofly.com"

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpCookieStorage = HTTPCookieStorage.shared
        cfg.httpAdditionalHeaders = ["User-Agent": AppUA]
        cfg.timeoutIntervalForRequest = 20
        return URLSession(configuration: cfg)
    }()

    private var cache: [String: (Date, String)] = [:]
    private let cacheQueue = DispatchQueue(label: "mf.cache")

    // MARK: 启动：首页试抓即过门验证

    @MainActor
    func boot() async {
        report(false, "连接 www.maofly.com（过广告墙）…")
        do {
            let html = try await GateWebView.shared.fetch(base + "/", maxRounds: 20)
            guard html.contains("/comic/") else { throw SourceErr.invalidData }
            isBooted = true
            report(true, "已连接")
        } catch {
            report(false, "过门失败：广告墙持续拦截\n（漫画蜂上游按 IP 放行，可换网络重试或切换其他源）")
        }
    }

    @MainActor
    func rechallenge() async {
        isBooted = false
        await boot()
    }

    // MARK: HTTP：URLSession 直连优先（门页即回退 WebView 抓取）

    private func getPage(_ url: String, ttl: TimeInterval) async throws -> String {
        let now = Date()
        let hit = cacheQueue.sync { () -> String? in
            if let (t, v) = cache[url], now.timeIntervalSince(t) < ttl { return v }
            return nil
        }
        if let v = hit { return v }

        let text: String
        do {
            // 直连：若命中门页（parklogic 标记）则走 WebView 过门
            var req = URLRequest(url: URL(string: url)!)
            req.setValue(base + "/", forHTTPHeaderField: "Referer")
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let t = String(data: data, encoding: .utf8) ?? ""
            guard code == 200 else { throw SourceErr.badResponse(code) }
            if t.contains("parklogic") || t.contains(">Redirecting...<") {
                throw SourceErr.challenge
            }
            text = t
        } catch SourceErr.challenge {
            text = try await GateWebView.shared.fetch(url)
        }
        cacheQueue.sync { cache[url] = (now, text) }
        return text
    }

    // MARK: 解析（通用模板正则；首次真机过门后用黄金样张复核）

    private func parseCards(_ html: String) -> [Card] {
        var cards: [Card] = []
        var seen = Set<String>()
        // 抓所有指向 /comic/<数字id> 的锚块（含内部 img/title）
        let re = try! NSRegularExpression(pattern:
            #"<a[^>]+href="(?:https?://[^"]*maofly\.com)?(/comic/(\d+)[^"]*)"[^>]*>([\s\S]{0,600}?)</a>"#)
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let rPath = Range(m.range(at: 1), in: html),
                  let rSlug = Range(m.range(at: 2), in: html),
                  let rBody = Range(m.range(at: 3), in: html) else { continue }
            let slug = String(html[rSlug])
            guard !seen.contains(slug) else { continue }
            let body = String(html[rBody])
            // 封面：锚内第一张图（含懒加载属性）
            let cover = BZParse.firstGroup(#"(?:data-(?:src|original|lazy-src)|src)="(https?://[^"\s]+\.(?:webp|jpg|jpeg|png)[^"\s]*)""#, in: body) ?? ""
            guard !cover.isEmpty else { continue }
            // 标题：title 属性 > alt 属性 > 锚内首个 h3/h4/p 文本 > slug
            let title = BZParse.firstGroup(#"title="([^"]{1,60})""#, in: body)
                ?? BZParse.firstGroup(#"alt="([^"]{1,60})""#, in: body)
                ?? BZParse.firstGroup(#"<h[34][^>]*>([\s\S]{1,60}?)</h[34]>"#, in: body).map { BZParse.stripTags($0) }
                ?? BZParse.firstGroup(#"<p[^>]*>([\s\S]{1,60}?)</p>"#, in: body).map { BZParse.stripTags($0) }
                ?? slug
            let upd = BZParse.firstGroup(#"(?:更新至|更新时间[：:]?)\s*([^<"]{1,40})"#, in: body).map { BZParse.stripTags($0) } ?? ""
            seen.insert(slug)
            cards.append(Card(slug: slug, title: title, cover: cover, update: upd, source: id))
        }
        return cards
    }

    func home() async throws -> [Card] {
        let html = try await getPage(base + "/", ttl: 600)
        return parseCards(html)
    }

    func search(_ kw: String) async throws -> [Card] {
        let q = kw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? kw
        let html = try await getPage(base + "/search.html?keyword=\(q)", ttl: 300)
        return parseCards(html)
    }

    func detail(slug: String) async throws -> Detail {
        let html = try await getPage(base + "/comic/\(slug)/", ttl: 600)
        let title = BZParse.firstGroup(#"<h1[^>]*>([^<]{1,60})</h1>"#, in: html).map { BZParse.stripTags($0) }
            ?? BZParse.firstGroup(#"<title>([^<]{1,60})</title>"#, in: html).map { BZParse.stripTags($0) }
            ?? slug
        let author = BZParse.firstGroup(#"作者[：:]\s*</?[^>]*>?\s*([^<，。\s]{1,30})"#, in: html).map { BZParse.stripTags($0) } ?? ""
        let cover = BZParse.firstGroup(#"(?:data-(?:src|original)|src)="(https?://[^"\s]+(?:cover|comic)[^"\s]*?\.(?:webp|jpg|jpeg|png)[^"\s]*)""#, in: html)
            ?? BZParse.firstGroup(#"(?:data-(?:src|original)|src)="(https?://[^"\s]+\.(?:webp|jpg|jpeg|png)[^"\s]*)""#, in: html)
            ?? ""
        // 章节目录：/comic/<id>/chapter/<x>
        let re = try! NSRegularExpression(pattern:
            #"href="((?:https?://[^"]*maofly\.com)?/comic/\d+/chapter/[^"]+)"[^>]*>([\s\S]{0,120}?)</a>"#)
        var chapters: [Chapter] = []
        var seenPath = Set<String>()
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let rPath = Range(m.range(at: 1), in: html),
                  let rTxt = Range(m.range(at: 2), in: html) else { continue }
            var path = String(html[rPath])
            if path.hasPrefix("http") {
                guard path.contains("maofly.com") else { continue }
                path = String(path.dropFirst("https://www.maofly.com".count))
            }
            guard !seenPath.contains(path) else { continue }
            seenPath.insert(path)
            let t = BZParse.stripTags(String(html[rTxt]))
            guard !t.isEmpty else { continue }
            let slot = chapters.count
            chapters.append(Chapter(section: 0, slot: slot, title: t, cid: path))
        }
        guard !chapters.isEmpty else { throw SourceErr.invalidData }
        return Detail(slug: slug, title: title, author: author, cover: cover, chapters: chapters, source: id)
    }

    func chapter(slug: String, cid: String, section: Int, slot: Int) async throws -> ChapterContent {
        let path = cid.hasPrefix("/") ? cid : "/" + cid
        let html = try await getPage(base + path, ttl: 3600)
        let title = BZParse.firstGroup(#"<h1[^>]*>([^<]{1,80})</h1>"#, in: html).map { BZParse.stripTags($0) }
            ?? BZParse.firstGroup(#"<title>([^<]{1,80})</title>"#, in: html).map { BZParse.stripTags($0) }
            ?? ""

        // 图片来源优先级：JS 章节图数组 → 懒加载属性 → 普通 src
        var imgs: [String] = []
        if let arr = BZParse.firstGroup(#"(?:chapterImages|image_list|images)\s*[:=]\s*\[([\s\S]*?)\]"#, in: html) {
            let re = try! NSRegularExpression(pattern: #"https?://[^"'\\\s]+\.(?:webp|jpg|jpeg|png)"#)
            for m in re.matches(in: arr, range: NSRange(arr.startIndex..., in: arr)) {
                imgs.append(String(arr[Range(m.range, in: arr)!]))
            }
        }
        if imgs.count < 3 {
            let lazy = matchesAll(#"(?:data-(?:src|original|lazy-src))="(https?://[^"\s]+\.(?:webp|jpg|jpeg|png)[^"\s]*)""#, in: html)
            if lazy.count > imgs.count { imgs = lazy }
        }
        if imgs.count < 3 {
            let plain = matchesAll(#"src="(https?://[^"\s]+\.(?:webp|jpg|jpeg|png)[^"\s]*)""#, in: html)
            if plain.count > imgs.count { imgs = plain }
        }
        // 去掉图标/广告小图
        imgs = imgs.filter { u in
            !u.lowercased().contains("logo") && !u.lowercased().contains("icon")
                && !u.lowercased().contains("banner") && !u.lowercased().contains("/ads")
        }
        // 去重保序
        var seenU = Set<String>(); var uniq: [String] = []
        for u in imgs { if seenU.insert(u).inserted { uniq.append(u) } }
        guard !uniq.isEmpty else { throw SourceErr.invalidData }
        return ChapterContent(title: title, images: uniq, decoy: false)
    }

    private func matchesAll(_ pattern: String, in text: String) -> [String] {
        let re = try! NSRegularExpression(pattern: pattern)
        var out: [String] = []
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { continue }
            out.append(String(text[r]))
        }
        return out
    }
}
