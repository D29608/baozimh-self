import Foundation

// MARK: - 野人漫画源（yemancomic.com）
//
// 2026-12-06 全链路实测打通（逆向取证/tools/probe_yeman_*.py）：
// - 搜索/详情/章节：iPhone UA 直连（桌面 UA 会被 302 到百度，App 全程 iPhone UA 无影响）
// - 搜索：/search/?searchkey=关键词
// - 章节：/chapter/{aid}/{cid}.html，页面内嵌图片占位槽（data-chapter-id/data-aid/data-ctok/data-pic-index）
// - 图片：POST /api/comic/read/pics {id, aid, offset, limit:5, ctok, js_ver:"p1a-20261202"}
//   → {code:1, data:{pic:[{pic:url}], total:N}}，URL 带签名；429 带 read_guard.retry_after 节流护栏
// - 会话 cookie（mk_rt_v1 等）由章节页 GET 写入，URLSession 共享存储自动携带

final class YemanSource: ComicSource {
    let id = "yeman"
    let displayName = "野人漫画"
    var onState: ((Bool, String) -> Void)?

    private(set) var isBooted = false
    private var base = "https://yemancomic.com"

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpCookieStorage = HTTPCookieStorage.shared
        cfg.httpAdditionalHeaders = ["User-Agent": AppUA]
        cfg.timeoutIntervalForRequest = 20
        return URLSession(configuration: cfg)
    }()

    private var cache: [String: (Date, String)] = [:]
    private let cacheQueue = DispatchQueue(label: "ym.cache")

    // MARK: 启动（直连源：首页试抓即验证）

    func boot() async {
        report(false, "连接 \(base)…")
        do {
            let html = try await httpGet(base + "/", referer: nil)
            // boot 只验证可达性（不同线路/变体首页可能整段注释卡片，真正的列表解析在 home() 里多重兜底）
            guard html.count > 2000 else { throw SourceErr.invalidData }
            isBooted = true
            report(true, "已连接")
        } catch {
            report(false, "连接失败：野人漫画不可达（可能被上游屏蔽，可换网络或切换其他源）")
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
        // 桌面 UA 才会被踢去百度；iPhone UA 若出现跳转页视为异常
        if text.contains("www.baidu.com") && text.count < 2000 { throw SourceErr.challenge }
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

    // MARK: 解析（首页有整段注释掉的卡片，必须先剥注释）

    private func stripComments(_ html: String) -> String {
        let re = try! NSRegularExpression(pattern: "<!--[\\s\\S]*?-->")
        return re.stringByReplacingMatches(in: html, range: NSRange(html.startIndex..., in: html), withTemplate: "")
    }

    private func parseCards(_ html: String) -> [Card] {
        var cards = parseCardsStrict(html)
        if cards.isEmpty { cards = parseCardsLoose(html) }
        return cards
    }

    /// 严格版：title 属性存在（PC 样张结构）
    private func parseCardsStrict(_ html: String) -> [Card] {
        var cards: [Card] = []
        var seen = Set<String>()
        let clean = stripComments(html)
        let re = try! NSRegularExpression(pattern:
            #"<a[^>]+href="(/book/(\d+)/)"[^>]*title="([^"]{1,80})"[^>]*>([\s\S]{0,400}?)</a>"#)
        for m in re.matches(in: clean, range: NSRange(clean.startIndex..., in: clean)) {
            guard let rSlug = Range(m.range(at: 2), in: clean),
                  let rTitle = Range(m.range(at: 3), in: clean),
                  let rBody = Range(m.range(at: 4), in: clean) else { continue }
            let slug = String(clean[rSlug])
            guard !seen.contains(slug) else { continue }
            let body = String(clean[rBody])
            // 首页封面多为 "//pic.sunaya.xyz/..." 协议相对地址，必须归一化否则整页只剩 9 本
            let raw = BZParse.firstGroup(#"(?:data-src|src)="((?:https?:)?//[^"\s]+\.(?:webp|jpg|jpeg|png)[^"\s]*)""#, in: body) ?? ""
            let cover = raw.hasPrefix("//") ? "https:" + raw : raw
            guard !cover.isEmpty else { continue }
            // title 属性形如 "异世界叔叔~,异世界叔叔~漫画"：取逗号前第一段
            var title = BZParse.stripTags(String(clean[rTitle]))
            if let c = title.firstIndex(of: ",") { title = String(title[..<c]) }
            title = title.hasSuffix("~漫画") ? String(title.dropLast(3)) : title
            guard !title.isEmpty else { continue }
            seen.insert(slug)
            cards.append(Card(slug: slug, title: title, cover: cover, update: "", source: id))
        }
        return cards
    }

    /// 宽松版：title 属性可能缺失/换序（真机变体页兜底），标题取 title 属性或 card-text 块
    private func parseCardsLoose(_ html: String) -> [Card] {
        var cards: [Card] = []
        var seen = Set<String>()
        let clean = stripComments(html)
        let re = try! NSRegularExpression(pattern:
            #"<a[^>]+href="(/book/(\d+)/)"[^>]*>([\s\S]{0,600}?)</a>"#)
        for m in re.matches(in: clean, range: NSRange(clean.startIndex..., in: clean)) {
            guard let rSlug = Range(m.range(at: 2), in: clean),
                  let rBody = Range(m.range(at: 3), in: clean) else { continue }
            let slug = String(clean[rSlug])
            guard !seen.contains(slug) else { continue }
            let body = String(clean[rBody])
            let raw = BZParse.firstGroup(#"(?:data-src|src)="((?:https?:)?//[^"\s]+\.(?:webp|jpg|jpeg|png)[^"\s]*)""#, in: body) ?? ""
            let cover = raw.hasPrefix("//") ? "https:" + raw : raw
            guard !cover.isEmpty else { continue }
            var title = BZParse.firstGroup(#"title="([^"]{1,80})""#, in: body)
                ?? BZParse.firstGroup(#"alt="([^"]{1,80})""#, in: body)
                ?? BZParse.firstGroup(#"card-text[^"]*">([^<]{1,80})"#, in: body).map { BZParse.stripTags($0) } ?? ""
            if let c = title.firstIndex(of: ",") { title = String(title[..<c]) }
            title = title.hasSuffix("~漫画") ? String(title.dropLast(3)) : title
            while title.hasSuffix("~") || title.hasSuffix(" ") || title.hasSuffix(" ") { title = String(title.dropLast()) }
            guard !title.isEmpty else { continue }
            seen.insert(slug)
            cards.append(Card(slug: slug, title: title, cover: cover, update: "", source: id))
        }
        return cards
    }

    func home() async throws -> [Card] {
        // 首页卡片 + 分类列表页（各 40+ 本）合并去重，保证书量充足
        async let homeHtml = cachedGet("home", base + "/", referer: nil, ttl: 600)
        async let list1 = cachedGet("list1", base + "/comiclists/9/%E6%90%9E%E7%AC%91/3/1.html", referer: base + "/", ttl: 900)
        async let list2 = cachedGet("list2", base + "/comiclists/9/%E6%90%9E%E7%AC%91/3/2.html", referer: base + "/", ttl: 900)
        var cards = parseCards(try await homeHtml)
        if cards.isEmpty {
            // 首页变体兜底：整段注释/JS 渲染时靠分类列表撑住
            cards = parseCards(try await list1)
        }
        var seen = Set(cards.map { $0.slug })
        for extra in [try? await list1, try? await list2].compactMap({ $0 }) {
            for c in parseCards(extra) where !seen.contains(c.slug) {
                seen.insert(c.slug)
                cards.append(c)
            }
        }
        guard !cards.isEmpty else { throw SourceErr.invalidData }
        return cards
    }

    func search(_ kw: String) async throws -> [Card] {
        let q = kw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? kw
        let html = try await httpGet(base + "/search/?searchkey=\(q)", referer: base + "/")
        return parseCards(html)
    }

    func detail(slug: String) async throws -> Detail {
        let html = try await cachedGet("d:\(slug)", base + "/book/\(slug)/", referer: base + "/", ttl: 600)
        let clean = stripComments(html)
        let title = BZParse.firstGroup(#"<h1[^>]*>([^<]{1,60})</h1>"#, in: clean)
            ?? BZParse.firstGroup(#"<title>([^<]{1,60})[-—]</title>"#, in: clean)
            ?? slug
        let author = BZParse.firstGroup(#"作者[：:]\s*</?[^>]*>?\s*([^<，。\s"]{1,25})"#, in: clean)
            ?? BZParse.firstGroup(#"class="author"[^>]*>([^<]{1,25})<"#, in: clean) ?? ""
        var coverRaw = BZParse.firstGroup(#"(?:data-src|src)="((?:https?:)?//[^"\s]*(?:cover|picbed)[^"\s]*\.(?:webp|jpg|jpeg|png)[^"\s]*)""#, in: clean)
            ?? BZParse.firstGroup(#"(?:data-src|src)="((?:https?:)?//[^"\s]+\.(?:webp|jpg|jpeg|png)[^"\s]*)""#, in: clean) ?? ""
        if coverRaw.hasPrefix("//") { coverRaw = "https:" + coverRaw }
        let cover = coverRaw
        // 章节：/chapter/{aid}/{cid}.html（文档顺序即话数顺序）
        let re = try! NSRegularExpression(pattern:
            #"href="(/chapter/\d+/(\d+)\.html)"[^>]*>([\s\S]{0,120}?)</a>"#)
        var chapters: [Chapter] = []
        var seenPath = Set<String>()
        for m in re.matches(in: clean, range: NSRange(clean.startIndex..., in: clean)) {
            guard let rPath = Range(m.range(at: 1), in: clean),
                  let rTxt = Range(m.range(at: 3), in: clean) else { continue }
            let path = String(clean[rPath])
            guard !seenPath.contains(path) else { continue }
            seenPath.insert(path)
            let t = BZParse.stripTags(String(clean[rTxt]))
            guard !t.isEmpty else { continue }
            let slot = chapters.count
            chapters.append(Chapter(section: 0, slot: slot, title: t, cid: path))
        }
        guard !chapters.isEmpty else { throw SourceErr.invalidData }
        return Detail(slug: slug, title: title, author: author, cover: cover, chapters: chapters, source: id)
    }

    // MARK: 章节图片：占位槽取令牌 → /api/comic/read/pics 分批拉全量

    func chapter(slug: String, cid: String, section: Int, slot: Int) async throws -> ChapterContent {
        let path = cid.hasPrefix("/") ? cid : "/" + cid
        let html = try await cachedGet("c:\(path)", base + path, referer: base + "/book/\(slug)/", ttl: 600)
        guard let cidNum = BZParse.firstGroup(#"data-chapter-id="(\d+)""#, in: html),
              let aid = BZParse.firstGroup(#"data-aid="(\d+)""#, in: html) ?? BZParse.firstGroup(#"/chapter/(\d+)/"#, in: path),
              let ctok = BZParse.firstGroup(#"data-ctok="([^"]+)""#, in: html) else {
            throw SourceErr.invalidData
        }
        let title = BZParse.firstGroup(#"<h1[^>]*>([^<]{1,80})</h1>"#, in: html)
            ?? BZParse.firstGroup(#"<title>([^<]{1,80})</title>"#, in: html).map { BZParse.stripTags($0) } ?? ""

        var imgs: [String] = []
        var offset = 0
        var total = Int.max
        var throttleRetries = 0
        while offset < total && offset < 400 {
            var req = URLRequest(url: URL(string: base + "/api/comic/read/pics")!)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            req.setValue(base + path, forHTTPHeaderField: "Referer")
            req.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
            let body = "id=\(cidNum)&aid=\(aid)&offset=\(offset)&limit=5&ctok=\(urlEncode(ctok))&js_ver=p1a-20261202"
            req.httpBody = body.data(using: .utf8)
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 429 {
                // 读节流护栏：按 retry_after 等待后重试（限 3 次）
                throttleRetries += 1
                if throttleRetries <= 3,
                   let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let guard0 = j["read_guard"] as? [String: Any],
                   let wait = guard0["retry_after"] as? Int, wait > 0, wait <= 180 {
                    try? await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000)
                    continue
                }
                throw SourceErr.challenge
            }
            guard code == 200 else { throw SourceErr.badResponse(code) }
            guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (j["code"] as? Int) == 1,
                  let d = j["data"] as? [String: Any] else {
                throw SourceErr.challenge
            }
            if let t = d["total"] as? Int { total = t }
            guard let pics = d["pic"] as? [[String: Any]] else { break }
            let urls = pics.compactMap { $0["pic"] as? String }
            imgs.append(contentsOf: urls)
            if pics.count < 5 { break }
            offset += 5
        }
        guard !imgs.isEmpty else { throw SourceErr.invalidData }
        return ChapterContent(title: title, images: imgs, decoy: false)
    }

    private func urlEncode(_ s: String) -> String {
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=?#+"))
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}
