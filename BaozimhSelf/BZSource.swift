import Foundation
import WebKit

// MARK: - 源站会话：WKWebView 过 JS 挑战收 cookie → URLSession 解析

final class BZSource: ObservableObject {
    static let shared = BZSource()

    static let UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Mobile/15E148 Safari/604.1"

    /// 候选页站（域名漂移时按序探测）
    private var candidates = ["https://cn.bzmgcn.com", "https://cn.cnbzmg.com"]
    private(set) var base = "https://cn.bzmgcn.com"

    @Published var booted = false
    @Published var bootMsg = "正在连接漫画源…"

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpCookieStorage = HTTPCookieStorage.shared
        cfg.httpAdditionalHeaders = ["User-Agent": BZSource.UA]
        cfg.timeoutIntervalForRequest = 20
        return URLSession(configuration: cfg)
    }()

    private var cache: [String: (Date, String)] = [:]
    private let cacheQueue = DispatchQueue(label: "bz.cache")

    // MARK: 启动：过挑战

    /// 用内嵌 WebView 静默访问首页，让上游 JS 挑战在真实浏览器引擎里通过，
    /// 然后把 cookie 同步到 HTTPCookieStorage.shared 给 URLSession 用。
    @MainActor
    func boot() async {
        if booted { return }
        for host in candidates {
            bootMsg = "连接 \(host) …"
            if await tryBoot(host: host) {
                base = host
                await MainActor.run { self.booted = true; self.bootMsg = "已连接" }
                return
            }
        }
        await MainActor.run {
            self.bootMsg = "连接失败：所有线路均不可达（上游可能换域名了）"
        }
    }

    @MainActor
    private func tryBoot(host: String) async -> Bool {
        await withCheckedContinuation { cont in
            let cfg = WKWebViewConfiguration()
            let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: cfg)
            wv.customUserAgent = BZSource.UA
            BootKeeper.shared.hold(wv)

            var finished = false
            let done: (Bool) -> Void = { ok in
                guard !finished else { return }
                finished = true
                cont.resume(returning: ok)
            }

            // 20 秒兜底超时
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
                done(false)
            }

            wv.navigationDelegate = BootDelegate(onDone: { [weak wv] ok in
                guard let wv = wv else { done(false); return }
                // 页面加载完后再等 1.5s 让挑战 JS 写完 cookie；失败再等 3s 复验一次（挑战可能二次跳转）
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                        for c in cookies {
                            HTTPCookieStorage.shared.setCookie(c)
                        }
                        // 验证：带 cookie 请求首页，403/challenge 视为失败
                        Task {
                            var ok = false
                            for wait in [0.0, 3.0] {
                                if wait > 0 {
                                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                                    // 重试前再补一轮 cookie 同步
                                    let cs = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
                                    for c in cs { HTTPCookieStorage.shared.setCookie(c) }
                                }
                                do {
                                    let html = try await BZSource.shared.httpGet(host + "/", referer: nil)
                                    ok = !html.contains("__gatekeeper") && html.count > 5000
                                } catch {
                                    ok = false
                                }
                                if ok { break }
                            }
                            if ok { BZSource.shared.base = host }
                            done(ok)
                        }
                    }
                }
            })
            wv.load(URLRequest(url: URL(string: host + "/")!))
        }
    }

    // MARK: HTTP

    enum SourceErr: Error, Equatable {
        case challenge          // 403 / gatekeeper（cookie 失效）
        case badResponse(Int)
        case invalidData
    }

    func httpGet(_ url: String, referer: String?) async throws -> String {
        var req = URLRequest(url: URL(string: url)!)
        if let r = referer { req.setValue(r, forHTTPHeaderField: "Referer") }
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let text = String(data: data, encoding: .utf8) ?? ""
        if code == 403 || text.contains("__gatekeeper") { throw SourceErr.challenge }
        guard code == 200 else { throw SourceErr.badResponse(code) }
        return text
    }

    private func cachedGet(_ key: String, _ url: String, referer: String?, ttl: TimeInterval) async throws -> String {
        let now = Date()
        let hit = cacheQueue.sync { () -> String? in
            if let (t, v) = cache[key], now.timeIntervalSince(t) < ttl { return v }
            return nil
        }
        if let v = hit { return v }
        let text = try await httpGet(url, referer: referer)
        cacheQueue.sync { cache[key] = (now, text) }
        return text
    }

    func rechallenge() async {
        booted = false
        await boot()
    }

    // MARK: 解析

    private static func firstGroup(_ pattern: String, in text: String) -> String? {
        let re = try! NSRegularExpression(pattern: pattern)
        if let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) {
            return String(text[r])
        }
        return nil
    }

    private static func stripTags(_ s: String) -> String {
        let re = try! NSRegularExpression(pattern: "<[^>]+>")
        let plain = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
        return plain
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&")
    }

    // MARK: API

    func home() async throws -> [Card] {
        let html = try await cachedGet("home", base + "/", referer: nil, ttl: 600)
        return parseCards(html)
    }

    func search(_ kw: String) async throws -> [Card] {
        let q = kw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? kw
        let html = try await cachedGet("search:\(kw)", base + "/search?language=cn&types=all&q=\(q)", referer: base + "/", ttl: 300)
        return parseCards(html)
    }

    private func parseCards(_ html: String) -> [Card] {
        var cards: [Card] = []
        var seen = Set<String>()
        let blocks = html.components(separatedBy: "<div class=\"comics-card")
        for block in blocks.dropFirst() {
            guard let slugM = firstMatch(pattern: #"<a[^>]+href="/comic/([a-z0-9-]+)"[^>]*class="comics-card__poster"#, in: block),
                  let coverM = firstMatch(pattern: #"src="(https://[^"\s]+?cover[^"\s]*?\.jpg[^"\s]*)"#, in: block)
            else { continue }
            let slug = slugM
            guard !seen.contains(slug) else { continue }
            seen.insert(slug)
            let title = firstMatch(pattern: #"<h3[^>]*>([^<]{1,60})</h3>"#, in: block).map { Self.stripTags($0) } ?? slug
            let upd = firstMatch(pattern: #"更新至\s*([^<]{1,60})"#, in: block).map { Self.stripTags($0) } ?? ""
            cards.append(Card(slug: slug, title: title, cover: unescape(coverM), update: upd))
        }
        return cards
    }

    private func firstMatch(pattern: String, in text: String) -> String? {
        let re = try! NSRegularExpression(pattern: pattern)
        guard let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    func detail(slug: String) async throws -> Detail {
        let html = try await cachedGet("d:\(slug)", base + "/comic/\(slug)", referer: base + "/", ttl: 600)
        let title = Self.firstGroup(#"<title>([^<]+?)\s*[-—]\s*[^<]+</title>"#, in: html).map { Self.stripTags($0) } ?? slug
        let author = Self.firstGroup(#"作者[：:]\s*([^<\s]{1,30})"#, in: html).map { Self.stripTags($0) } ?? ""
        let cover = firstMatch(pattern: #"(https://[^"]*?/cover/"# + NSRegularExpression.escapedPattern(for: slug) + #"\.jpg[^"]*)"#, in: html)
                     ?? firstMatch(pattern: #"(https://[^"]+?cover[^"]*?\.jpg[^"]*)"#, in: html) ?? ""
        var chapters: [Chapter] = []
        var seen = Set<String>()
        let re = try! NSRegularExpression(pattern:
            #"<a[^>]+href="/user/page_direct\?comic_id="# + NSRegularExpression.escapedPattern(for: slug) +
            #"&(?:amp;)?section_slot=(\d+)&(?:amp;)?chapter_slot=(\d+)"[^>]*>([\s\S]{1,150}?)</a>"#)
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard m.numberOfRanges >= 4,
                  let rSec = Range(m.range(at: 1), in: html),
                  let rSlot = Range(m.range(at: 2), in: html),
                  let rTxt = Range(m.range(at: 3), in: html),
                  let sec = Int(html[rSec]), let slot = Int(html[rSlot]) else { continue }
            let key = "\(sec)-\(slot)"
            guard !seen.contains(key) else { continue }
            let t = Self.stripTags(String(html[rTxt]))
            guard !t.isEmpty else { continue }
            seen.insert(key)
            chapters.append(Chapter(section: sec, slot: slot, title: t))
        }
        chapters.sort { ($0.section, $0.slot) < ($1.section, $1.slot) }
        return Detail(slug: slug, title: title, author: author, cover: unescape(cover), chapters: chapters)
    }

    func chapter(slug: String, section: Int, slot: Int) async throws -> ChapterContent {
        let url = "\(base)/user/page_direct?comic_id=\(slug)&section_slot=\(section)&chapter_slot=\(slot)"
        let html = try await cachedGet("c:\(slug):\(section):\(slot)", url, referer: base + "/comic/\(slug)", ttl: 3600)
        let title = Self.firstGroup(#"<title>([^<]+)</title>"#, in: html).map { Self.stripTags($0) } ?? ""
        let re = try! NSRegularExpression(pattern: #"data-src="(https://[a-z0-9.-]+bzcdn\.net/[^"]+\.jpg)""#)
        let matches = re.matches(in: html, range: NSRange(html.startIndex..., in: html))
        var imgs: [String] = []
        for m in matches {
            guard let r = Range(m.range(at: 1), in: html) else { continue }
            imgs.append(String(html[r]))
        }
        let decoy = !imgs.isEmpty && !imgs.contains { $0.contains(slug) }
        return ChapterContent(title: title, images: imgs, decoy: decoy)
    }
}

// MARK: - WebView 引用保活 + 导航回调

final class BootKeeper {
    static let shared = BootKeeper()
    private var webviews: [WKWebView] = []
    func hold(_ wv: WKWebView) {
        webviews.append(wv)
        if webviews.count > 3 { webviews.removeFirst() }
    }
}

final class BootDelegate: NSObject, WKNavigationDelegate {
    private let onDone: (Bool) -> Void
    init(onDone: @escaping (Bool) -> Void) { self.onDone = onDone }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onDone(true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        onDone(false)
    }
}
