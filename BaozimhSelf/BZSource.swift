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
        // 1) 主站（首页/详情/搜索）
        var ok = false
        for host in candidates {
            bootMsg = "连接 \(host) …"
            if await tryBoot(host: host) {
                base = host
                ok = true
                break
            }
        }
        guard ok else {
            bootMsg = "连接失败：所有线路均不可达（上游可能换域名了）"
            return
        }
        // 2) 阅读站：章节 page_direct 会重定向到 cn.cnbzmg.com，它有独立的挑战门，
        //    不过这关章节必然 403。两条都必须过。
        let readerHost = "https://cn.cnbzmg.com"
        if base != readerHost {
            bootMsg = "连接阅读站（章节源）…"
            _ = await tryBoot(host: readerHost)
        }
        booted = true
        bootMsg = "已连接"
    }

    @MainActor
    private func tryBoot(host: String) async -> Bool {
        // 策略：WebView 加载 → 挑战 JS 自动跑 → 每 2 秒同步 cookie 并验证，
        // 最多 12 轮（约 25 秒）；中途两度失败则 reload 重跑挑战
        let cfg = WKWebViewConfiguration()
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: cfg)
        wv.customUserAgent = BZSource.UA
        BootKeeper.shared.hold(wv)
        wv.navigationDelegate = BootDelegate(onDone: { _ in }) // 结果由轮询判定
        wv.load(URLRequest(url: URL(string: host + "/")!))

        for attempt in 0..<12 {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            bootMsg = "连接 \(host)… 探测 \(attempt + 1)/12"
            // 同步 WebView 挑战写入的 cookie
            let cs = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
            for c in cs { HTTPCookieStorage.shared.setCookie(c) }
            do {
                let html = try await httpGet(host + "/", referer: nil)
                if !html.contains("__gatekeeper") && html.count > 5000 {
                    return true
                }
            } catch {
                // 验证请求失败（403/网络），继续轮询
            }
            if attempt == 4 || attempt == 8 {
                wv.reload() // 疑似挑战未完成，重跑一遍
            }
        }
        return false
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

    @MainActor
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
            let title = firstMatch(pattern: #"<h3[^>]*>([^<]{1,60})</h3>"#, in: block)
                .map { Self.stripTags($0) }
                ?? firstMatch(pattern: #"<a[^>]+href="/comic/[a-z0-9-]+"[^>]*\stitle="([^"]{1,60})""#, in: block)
                    .map { Self.stripTags($0) }
                ?? slug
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
        var keyCids: [String: [String: Int]] = [:]
        var keyTitles: [String: String] = [:]
        let re = try! NSRegularExpression(pattern:
            #"<a[^>]+href="/user/page_direct\?comic_id=([a-z0-9_-]+)&(?:amp;)?section_slot=(\d+)&(?:amp;)?chapter_slot=(\d+)"[^>]*>([\s\S]{1,150}?)</a>"#)
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard m.numberOfRanges >= 5,
                  let rCid = Range(m.range(at: 1), in: html),
                  let rSec = Range(m.range(at: 2), in: html),
                  let rSlot = Range(m.range(at: 3), in: html),
                  let rTxt = Range(m.range(at: 4), in: html),
                  let sec = Int(html[rSec]), let slot = Int(html[rSlot]) else { continue }
            let cid = String(html[rCid])
            // 只认本书的 id（含变体后缀，如 slug_96gh5w）
            guard cid == slug || cid.hasPrefix(slug + "_") else { continue }
            let t = Self.stripTags(String(html[rTxt]))
            guard !t.isEmpty else { continue }
            let key = "\(sec)-\(slot)"
            keyCids[key, default: [:]][cid, default: 0] += 1
            // 同一章节多次出现时取更长的标题
            if let old = keyTitles[key], old.count >= t.count { continue }
            keyTitles[key] = t
        }
        var chapters: [Chapter] = []
        for (key, cids) in keyCids {
            let parts = key.split(separator: "-")
            guard parts.count == 2, let sec = Int(parts[0]), let slot = Int(parts[1]) else { continue }
            let bestCid = cids.max(by: { $0.value < $1.value })?.key ?? slug
            chapters.append(Chapter(section: sec, slot: slot, title: keyTitles[key] ?? "", cid: bestCid))
        }
        chapters.sort { ($0.section, $0.slot) < ($1.section, $1.slot) }
        return Detail(slug: slug, title: title, author: author, cover: unescape(cover), chapters: chapters)
    }

    func chapter(slug: String, cid: String, section: Int, slot: Int) async throws -> ChapterContent {
        let url = "\(base)/user/page_direct?comic_id=\(cid)&section_slot=\(section)&chapter_slot=\(slot)"
        let html = try await cachedGet("c:\(cid):\(section):\(slot)", url, referer: base + "/comic/\(slug)", ttl: 3600)
        let title = Self.firstGroup(#"<title>([^<]+)</title>"#, in: html).map { Self.stripTags($0) } ?? ""
        let re = try! NSRegularExpression(pattern: #"data-src="(https://[a-z0-9.-]+bzcdn\.net/[^"]+\.jpg)""#)
        let matches = re.matches(in: html, range: NSRange(html.startIndex..., in: html))
        var imgs: [String] = []
        for m in matches {
            guard let r = Range(m.range(at: 1), in: html) else { continue }
            imgs.append(String(html[r]))
        }
        let decoy = !imgs.isEmpty && !imgs.contains { $0.contains(slug) || $0.contains(cid) }
        return ChapterContent(title: title, images: imgs, decoy: decoy)
    }

    /// 分类页（与首页同结构）
    func classify() async throws -> [Card] {
        let html = try await cachedGet("classify", base + "/classify", referer: base + "/", ttl: 600)
        return parseCards(html)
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
