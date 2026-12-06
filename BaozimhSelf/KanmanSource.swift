import Foundation

// MARK: - 看漫画源（kanman.com，321mh 系）
//
// 2026-12-06 全链路实测打通（逆向取证/tools/probe_kanman_*.py）：
// - 搜索：GET /api/getsortlist/?key=关键词 → JSON {data:[{comic_id, comic_name, comic_author, cover_img, last_chapter_name}]}
// - 详情：/{id}/ HTML（章节链接 /{id}/{name}-{ts}.html）
// - 图片：移动端章节页 m.kanman.com/{id}/{name}-{ts}.html 服务端直嵌 chapter_img_list
//   （全量带 auth_key 签名图 URL 数组，实测 84 张、首图 809KB 下载成功），无需 WebView
// - 图源 CDN：*.kaimanhua.com（章节）/ image.yqmh.com（封面）

final class KanmanSource: ComicSource {
    let id = "kanman"
    let displayName = "看漫画"
    var onState: ((Bool, String) -> Void)?

    private(set) var isBooted = false
    private var base = "https://www.kanman.com"
    private var mBase = "https://m.kanman.com"

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpCookieStorage = HTTPCookieStorage.shared
        cfg.httpAdditionalHeaders = ["User-Agent": AppUA]
        cfg.timeoutIntervalForRequest = 20
        return URLSession(configuration: cfg)
    }()

    private var cache: [String: (Date, String)] = [:]
    private let cacheQueue = DispatchQueue(label: "km.cache")

    // MARK: 启动（直连源：首页试抓即验证）

    func boot() async {
        report(false, "连接 \(base)…")
        do {
            let html = try await httpGet(base + "/", referer: nil)
            guard html.contains("image.yqmh.com") || html.contains("/108") else { throw SourceErr.invalidData }
            isBooted = true
            report(true, "已连接")
        } catch {
            report(false, "连接失败：看漫画不可达（可能被上游屏蔽，可换网络或切换其他源）")
        }
    }

    func rechallenge() async {
        isBooted = false
        await boot()
    }

    // MARK: HTTP

    func httpGet(_ url: String, referer: String?) async throws -> String {
        var req = URLRequest(url: URL(string: url)!)
        if let r = referer { req.setValue(r, forHTTPHeaderField: "Referer") }
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, let text = String(data: data, encoding: .utf8) else {
            throw SourceErr.badResponse(code)
        }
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

    // MARK: 解析

    /// PC 站封面/推荐位卡片：href="/数字id/" + img data-src（//image.yqmh.com/mh/...）
    private func parseCards(_ html: String) -> [Card] {
        var cards: [Card] = []
        var seen = Set<String>()
        let re = try! NSRegularExpression(pattern:
            #"<a[^>]+href="/(\d{3,})/"[^>]*>([\s\S]{0,400}?)</a>"#)
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let rSlug = Range(m.range(at: 1), in: html),
                  let rBody = Range(m.range(at: 2), in: html) else { continue }
            let slug = String(html[rSlug])
            guard !seen.contains(slug) else { continue }
            let body = String(html[rBody])
            let coverRaw = BZParse.firstGroup(#"(?:data-src|src)="(//[^"\s]+(?:yqmh|mhxk)[^"\s]*\.(?:webp|jpg|jpeg|png)[^"\s]*)""#, in: body)
                ?? BZParse.firstGroup(#"(?:data-src|src)="(https?://[^"\s]+(?:yqmh|mhxk)[^"\s]*\.(?:webp|jpg|jpeg|png)[^"\s]*)""#, in: body) ?? ""
            guard !coverRaw.isEmpty else { continue }
            let cover = coverRaw.hasPrefix("//") ? "https:" + coverRaw : coverRaw
            let title = BZParse.firstGroup(#"alt="([^"]{1,60})""#, in: body)
                ?? BZParse.firstGroup(#"title="([^"]{1,60})""#, in: body).map { BZParse.stripTags($0) } ?? slug
            let upd = BZParse.firstGroup(#"(?:连载至|更新至|最新)[：:]?\s*([^<"]{1,40})"#, in: body).map { BZParse.stripTags($0) } ?? ""
            seen.insert(slug)
            cards.append(Card(slug: slug, title: title, cover: cover, update: upd, source: id))
        }
        return cards
    }

    /// PC 站热门榜 JSON（/api/getsortlist/ 不带 key 返回 25 本热门，补首页书量）
    private func cardsFromListJSON(_ json: String) -> [Card] {
        guard let d = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let list = d["data"] as? [[String: Any]] else { return [] }
        var cards: [Card] = []
        for it in list {
            guard let cid = it["comic_id"] as? Int,
                  let name = it["comic_name"] as? String else { continue }
            let cover = (it["cover_img"] as? String) ?? ""
            let upd = (it["last_chapter_name"] as? String) ?? ""
            cards.append(Card(slug: String(cid), title: name, cover: cover, update: upd, source: id))
        }
        return cards
    }

    func home() async throws -> [Card] {
        let html = try await cachedGet("home", base + "/", referer: nil, ttl: 600)
        var cards = parseCards(html)
        var seen = Set(cards.map { $0.slug })
        if let pop = try? await cachedGet("popular", base + "/api/getsortlist/", referer: base + "/sort/", ttl: 600) {
            for c in cardsFromListJSON(pop) where !seen.contains(c.slug) {
                seen.insert(c.slug)
                cards.append(c)
            }
        }
        guard !cards.isEmpty else { throw SourceErr.invalidData }
        return cards
    }

    /// 搜索走 JSON 接口：/api/getsortlist/?key=关键词
    func search(_ kw: String) async throws -> [Card] {
        let q = kw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? kw
        let json = try await cachedGet("search:\(kw)", base + "/api/getsortlist/?key=\(q)", referer: base + "/sort/", ttl: 300)
        guard let d = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let list = d["data"] as? [[String: Any]] else { return [] }
        var cards: [Card] = []
        for it in list {
            guard let cid = it["comic_id"] as? Int,
                  let name = it["comic_name"] as? String else { continue }
            let cover = (it["cover_img"] as? String) ?? ""
            let upd = (it["last_chapter_name"] as? String) ?? ""
            cards.append(Card(slug: String(cid), title: name, cover: cover, update: upd, source: id))
        }
        return cards
    }

    func detail(slug: String) async throws -> Detail {
        let html = try await cachedGet("d:\(slug)", base + "/\(slug)/", referer: base + "/", ttl: 600)
        let title = BZParse.firstGroup(#"<h1[^>]*>([^<]{1,60})</h1>"#, in: html)
            ?? BZParse.firstGroup(#"<title>([^<]{1,60})</title>"#, in: html).map { BZParse.stripTags($0) } ?? slug
        let author = BZParse.firstGroup(#"作者[：:）]?\s*</?[^>]*>?\s*([^<，。\s"]{1,25})"#, in: html) ?? ""
        // 封面锚定 /mh/{slug}/ 路径（详情页有推荐位，泛匹配会抓到别的书的封面）
        // 注意：raw string 里 \(...) 不是插值，必须用普通字符串拼接构造含 slug 的正则
        let coverAnchored = "(?:data-src|src)=\"(//image\\.yqmh\\.com/mh/" + slug + "[^\"]*)\""
        let coverRaw = BZParse.firstGroup(coverAnchored, in: html)
            ?? BZParse.firstGroup(#"(?:data-src|src)="((?:https?:)?//[^"\s]*yqmh[^"\s]*\.(?:webp|jpg|jpeg|png)[^"\s]*)""#, in: html) ?? ""
        let cover = coverRaw.hasPrefix("//") ? "https:" + coverRaw : coverRaw
        // 章节链接两种格式并存：/{id}/{name}-{ts}.html 与 /{id}/{ts}.html（PC/m 站均已改版为纯数字 ts）
        // title 属性可能在 href 之前，所以抓整个 <a> 后再取属性或内文
        let re = try! NSRegularExpression(pattern:
            #"<a[^>]+href="(/\d+/([a-z0-9]+(?:-\d+)?)\.html)"[^>]*>([\s\S]{0,150}?)</a>"#)
        var chapters: [Chapter] = []
        var seenPath = Set<String>()
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let rPath = Range(m.range(at: 1), in: html),
                  let rBody = Range(m.range(at: 3), in: html) else { continue }
            let whole = String(html[Range(m.range, in: html)!])
            let path = String(html[rPath])
            guard !seenPath.contains(path) else { continue }
            // 特殊页（最终话排行/人物档案/预告页）按链接名过滤
            if path.contains("zuizhonghua") || path.contains("renwudangan") || path.contains("yugao") { continue }
            seenPath.insert(path)
            let titleAttr = BZParse.firstGroup(#"title="([^"]{1,60})""#, in: whole)
            var t = titleAttr ?? BZParse.stripTags(String(html[rBody]))
            t = t.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, t.count <= 40, t != "详情" else { continue }
            let slot = chapters.count
            chapters.append(Chapter(section: 0, slot: slot, title: t, cid: path))
        }
        guard !chapters.isEmpty else { throw SourceErr.invalidData }
        return Detail(slug: slug, title: title, author: author, cover: cover, chapters: chapters, source: id)
    }

    // MARK: 章节图片：移动端章节页直嵌 chapter_img_list 全量签名图

    func chapter(slug: String, cid: String, section: Int, slot: Int) async throws -> ChapterContent {
        let path = cid.hasPrefix("/") ? cid : "/" + cid
        let html = try await cachedGet("c:\(path)", mBase + path, referer: mBase + "/", ttl: 3600)
        let title = BZParse.firstGroup(#"<h1[^>]*>([^<]{1,80})</h1>"#, in: html)
            ?? BZParse.firstGroup(#"<title>([^<]{1,80})</title>"#, in: html).map { BZParse.stripTags($0) } ?? ""
        // 主数据块里的全量图列表（数组形式）
        var imgs: [String] = []
        if let arr = BZParse.firstGroup(#"chapter_img_list\s*[:=]\s*\[([\s\S]*?)\]"#, in: html) {
            let re = try! NSRegularExpression(pattern: #"https?://[^"'\\\s]+"#)
            for m in re.matches(in: arr, range: NSRange(arr.startIndex..., in: arr)) {
                let u = String(arr[Range(m.range, in: arr)!])
                if u.contains("kaimanhua") || u.contains("auth_key") { imgs.append(u) }
            }
        }
        // 兜底：直接抓页面内全部签名图
        if imgs.count < 3 {
            let re = try! NSRegularExpression(pattern: #"https?://[a-z0-9.-]*kaimanhua\.com/[^"'\s<>\\]+\.(?:webp|jpg|jpeg|png)[^"'\s<>\\]*"#)
            for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                imgs.append(String(html[Range(m.range, in: html)!]))
            }
        }
        guard !imgs.isEmpty else { throw SourceErr.invalidData }
        return ChapterContent(title: title, images: imgs, decoy: false)
    }
}
