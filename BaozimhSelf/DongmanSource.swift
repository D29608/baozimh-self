import Foundation

// MARK: - 咚漫源（dongmanmanhua.cn，WEBTOON 官方中文站）
//
// 2026-12-06 全链路实测打通（逆向取证/tools/probe_dongman*.py）：
// - 卡片：href="//www.dongmanmanhua.cn/{GENRE}/{slug}/list?title_no={id}"，封面 cdn.dongmanmanhua.cn
// - 搜索：/search?keyword=（服务端渲染结果，title_no 可解析）
// - 详情：/{GENRE}/{slug}/list?title_no={id}，内嵌 viewer 链接（episode_no 序号）
// - 阅读页：/{GENRE}/{slug}/{标题}/viewer?title_no=&episode_no= 服务端直嵌 data-url 全量图
//   （实测单话 72 张，图床 cdn.dongmanmanhua.cn 无 Referer 校验，直连 200）
// - 限制：网页端每本书仅开放部分免费话（如实测书仅 6 话），完整目录需官方 App——如实在目录里呈现

final class DongmanSource: ComicSource {
    let id = "dongman"
    let displayName = "咚漫"
    var onState: ((Bool, String) -> Void)?

    private(set) var isBooted = false
    private var base = "https://www.dongmanmanhua.cn"

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpCookieStorage = HTTPCookieStorage.shared
        cfg.httpAdditionalHeaders = ["User-Agent": AppUA]
        cfg.timeoutIntervalForRequest = 20
        return URLSession(configuration: cfg)
    }()

    private var cache: [String: (Date, String)] = [:]
    private let cacheQueue = DispatchQueue(label: "dm.cache")

    // MARK: 启动

    func boot() async {
        report(false, "连接 \(base)…")
        do {
            let html = try await httpGet(base + "/", referer: nil)
            guard html.contains("title_no") else { throw SourceErr.invalidData }
            isBooted = true
            report(true, "已连接")
        } catch {
            report(false, "连接失败：咚漫不可达（可能被上游屏蔽，可换网络或切换其他源）")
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

    /// 卡片：href="//www.dongmanmanhua.cn/{GENRE}/{slug}/list?title_no={id}"
    /// slug 编码为 "{GENRE}/{slug}|{title_no}"
    private func parseCards(_ html: String) -> [Card] {
        var cards: [Card] = []
        var seen = Set<String>()
        let re = try! NSRegularExpression(pattern:
            #"href="(?:https?:)?//www\.dongmanmanhua\.cn/([A-Z]+)/([a-z0-9-]+)/list\?title_no=(\d+)"[^>]*>([\s\S]{0,500}?)</a>"#)
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let rGenre = Range(m.range(at: 1), in: html),
                  let rSlug = Range(m.range(at: 2), in: html),
                  let rTno = Range(m.range(at: 3), in: html),
                  let rBody = Range(m.range(at: 4), in: html) else { continue }
            let genre = String(html[rGenre])
            let slugPart = String(html[rSlug])
            let tno = String(html[rTno])
            let slug = "\(genre)/\(slugPart)|\(tno)"
            guard !seen.contains(tno) else { continue }
            let body = String(html[rBody])
            let cover = BZParse.firstGroup(#"(?:data-url|src)="(https://cdn\.dongmanmanhua\.cn/[^"\s]+\.(?:png|jpg|jpeg|webp)[^"\s]*)""#, in: body) ?? ""
            guard !cover.isEmpty else { continue }
            let title = BZParse.firstGroup(#"title="([^"]{1,60})""#, in: body)
                ?? BZParse.firstGroup(#"subj[^>]*>([^<]{1,60})"#, in: body)
                ?? BZParse.firstGroup(#"<strong[^>]*>([^<]{1,60})</strong>"#, in: body)
                ?? BZParse.firstGroup(#"recommend_title_title:'([^']{1,60})'"#, in: body) ?? ""
            guard !title.isEmpty else { continue }
            seen.insert(tno)
            cards.append(Card(slug: slug, title: title, cover: cover, update: "", source: id))
        }
        return cards
    }

    func home() async throws -> [Card] {
        let html = try await cachedGet("home", base + "/", referer: nil, ttl: 600)
        let cards = parseCards(html)
        guard !cards.isEmpty else { throw SourceErr.invalidData }
        return cards
    }

    func search(_ kw: String) async throws -> [Card] {
        let q = kw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? kw
        let html = try await httpGet(base + "/search?keyword=\(q)", referer: base + "/")
        return parseCards(html)
    }

    func detail(slug: String) async throws -> Detail {
        // slug = "{GENRE}/{slugPart}|{title_no}"
        guard let bar = slug.firstIndex(of: "|") else { throw SourceErr.invalidData }
        let pathPart = String(slug[..<bar])
        let tno = String(slug[slug.index(after: bar)...])
        let html = try await cachedGet("d:\(slug)", base + "/\(pathPart)/list?title_no=\(tno)", referer: base + "/", ttl: 600)
        let title = BZParse.firstGroup(#"subj[^>]*>([^<]{1,60})"#, in: html)
            ?? BZParse.firstGroup(#"<title>([^<（|]{1,60})"#, in: html).map { BZParse.stripTags($0) } ?? slug
        let author = ""
        let cover = BZParse.firstGroup(#"(?:property="og:image"|data-url|src)="(https://cdn\.dongmanmanhua\.cn/[^"\s]+\.(?:png|jpg|jpeg|webp)[^"\s]*)""#, in: html) ?? ""
        // 章节：viewer 链接（episode_no 序号；仅网页端免费开放的话数）
        let re = try! NSRegularExpression(pattern:
            #"href="((?:https?:)?//www\.dongmanmanhua\.cn/[^"]*?/viewer\?title_no=\d+&episode_no=(\d+))"[^>]*>([\s\S]{0,120}?)</a>"#)
        var pairs: [(ep: Int, cid: String, title: String)] = []
        var seenEp = Set<Int>()
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let rCid = Range(m.range(at: 1), in: html),
                  let rEp = Range(m.range(at: 2), in: html),
                  let rTxt = Range(m.range(at: 3), in: html) else { continue }
            guard let ep = Int(String(html[rEp])) else { continue }
            guard !seenEp.contains(ep) else { continue }
            seenEp.insert(ep)
            var cid = String(html[rCid])
            if cid.hasPrefix("//") { cid = "https:" + cid }
            let t = BZParse.stripTags(String(html[rTxt]))
            guard !t.isEmpty else { continue }
            pairs.append((ep, cid, t))
        }
        pairs.sort { $0.ep < $1.ep }
        var chapters: [Chapter] = []
        for p in pairs {
            chapters.append(Chapter(section: 0, slot: chapters.count, title: p.title, cid: p.cid))
        }
        guard !chapters.isEmpty else { throw SourceErr.invalidData }
        return Detail(slug: slug, title: title, author: author, cover: cover, chapters: chapters, source: id)
    }

    // MARK: 章节图片：viewer 页 data-url 全量直嵌

    func chapter(slug: String, cid: String, section: Int, slot: Int) async throws -> ChapterContent {
        var url = cid
        if url.hasPrefix("//") { url = "https:" + url }
        if !url.hasPrefix("http") { url = base + (cid.hasPrefix("/") ? cid : "/" + cid) }
        let html = try await cachedGet("c:\(cid)", url, referer: base + "/", ttl: 3600)
        let title = BZParse.firstGroup(#"<title>([^<（|]{1,60})"#, in: html).map { BZParse.stripTags($0) } ?? ""
        let re = try! NSRegularExpression(pattern:
            #"data-url="(https://cdn\.dongmanmanhua\.cn/[^"\s]+)""#)
        var imgs: [String] = []
        var seen = Set<String>()
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let r = Range(m.range(at: 1), in: html) else { continue }
            let u = String(html[r])
            guard !seen.contains(u) else { continue }
            seen.insert(u)
            imgs.append(u)
        }
        guard !imgs.isEmpty else { throw SourceErr.invalidData }
        return ChapterContent(title: title, images: imgs, decoy: false)
    }
}
