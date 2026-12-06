import Foundation

// MARK: - 极速漫画源（1kkk.com，漫画人/漫画柜系）
//
// 2026-12-06 全链路实测打通（逆向取证/tools/probe_1kkk_*.py）：
// - 首页/详情/搜索全部服务端渲染，iPhone UA 直连
// - 首页：卡片 <a href="/manhua{id}/" title="…"><img src=…>
// - 搜索：GET /search?title=关键词（服务端渲染 22 结果；/search?keywords= 是空壳勿用）
// - 详情：/manhua{id}/，标题在 JS 变量 DM5_COMIC_MNAME="…"，作者在 detail-main-info-author
// - 章节：详情页服务端内嵌全量 157 个 <a href="/ch{N}-{cid}/" class="chapteritem">
//     （仅前 15 个可见，其余 CSS 隐藏——「展开全部章节」不发生 AJAX）
// - 章节页：/ch{N}-{cid}/ 内嵌 Dean Edwards packed JS，解包得 var newImgs=[全量签名图URL]
// - 图片防盗链：Referer 必须是「章节页 URL 且 cid 匹配」（首页 Referer 会 404 占位图）

final class OneKSource: ComicSource {
    let id = "kkk"
    let displayName = "极速漫画"
    var onState: ((Bool, String) -> Void)?

    private(set) var isBooted = false
    private var base = "https://www.1kkk.com"

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpCookieStorage = HTTPCookieStorage.shared
        cfg.httpAdditionalHeaders = ["User-Agent": AppUA]
        cfg.timeoutIntervalForRequest = 20
        return URLSession(configuration: cfg)
    }()

    private var cache: [String: (Date, String)] = [:]
    private let cacheQueue = DispatchQueue(label: "kkk.cache")

    // MARK: 启动

    func boot() async {
        report(false, "连接 \(base)…")
        do {
            let html = try await httpGet(base + "/", referer: nil)
            guard html.contains("/manhua") else { throw SourceErr.invalidData }
            isBooted = true
            report(true, "已连接")
        } catch {
            report(false, "连接失败：极速漫画不可达（可能被上游屏蔽，可换网络或切换其他源）")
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

    private func stripComments(_ html: String) -> String {
        let re = try! NSRegularExpression(pattern: "<!--[\\s\\S]*?-->")
        return re.stringByReplacingMatches(in: html, range: NSRange(html.startIndex..., in: html), withTemplate: "")
    }

    /// 卡片：<a href="/manhua{id}/" title="…"> … <img …>
    private func parseCards(_ html: String) -> [Card] {
        var cards: [Card] = []
        var seen = Set<String>()
        let clean = stripComments(html)
        let re = try! NSRegularExpression(pattern:
            #"<a[^>]+href="/manhua(\d+)/"[^>]*title="([^"]{1,60})"[^>]*>([\s\S]{0,400}?)</a>"#)
        for m in re.matches(in: clean, range: NSRange(clean.startIndex..., in: clean)) {
            guard let rSlug = Range(m.range(at: 1), in: clean),
                  let rTitle = Range(m.range(at: 2), in: clean),
                  let rBody = Range(m.range(at: 3), in: clean) else { continue }
            let slug = String(clean[rSlug])
            guard !seen.contains(slug) else { continue }
            let body = String(clean[rBody])
            let cover = BZParse.firstGroup(#"(?:data-original|src)="(https?://[^"\s]+\.(?:webp|jpg|jpeg|png|gif)[^"\s]*)""#, in: body) ?? ""
            var title = BZParse.stripTags(String(clean[rTitle]))
            // 首页横幅标题形如「《打爆诸天》更新至157节」，去掉书名号外侧冗余
            if title.hasPrefix("《") {
                title = title.replacingOccurrences(of: "《", with: "").replacingOccurrences(of: "》", with: "")
                if let r = title.range(of: "更新至") { title = String(title[..<r.lowerBound]) }
            }
            guard !title.isEmpty else { continue }
            seen.insert(slug)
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
        let html = try await httpGet(base + "/search?title=\(q)", referer: base + "/")
        return parseCards(html)
    }

    func detail(slug: String) async throws -> Detail {
        let html = try await cachedGet("d:\(slug)", base + "/manhua\(slug)/", referer: base + "/", ttl: 600)
        let title = BZParse.firstGroup(#"DM5_COMIC_MNAME="([^"]{1,60})""#, in: html)
            ?? BZParse.firstGroup(#"<title>([^<_]{1,40})漫画"#, in: html).map { BZParse.stripTags($0) }
            ?? slug
        let author = BZParse.firstGroup(#"detail-main-info-author">作者：<a[^>]*>([^<]{1,25})</a>"#, in: html) ?? ""
        let cover = BZParse.firstGroup(#"data-original="(https?://[^"\s]+\.(?:webp|jpg|jpeg|png)[^"\s]*)""#, in: html) ?? ""
        // 章节两套模板并存：
        // A) <a href="/ch{N}-{cid}/" class="chapteritem">…<p class="detail-list-2-info-title">标题</p>（带封面大卡）
        // B) <a href="/ch{N}-{cid}/" title="" class="chapteritem">第X话</a>（纯文本列表，如坂本 DAYS）
        var pairs: [(n: Int, cid: String, title: String)] = []
        var byCid: [String: Int] = [:]
        let reA = try! NSRegularExpression(pattern:
            #"href="/ch(\d+)-(\d+)/"[\s\S]{0,800}?detail-list-2-info-title">([^<]{1,80})</p>"#)
        for m in reA.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let rN = Range(m.range(at: 1), in: html),
                  let rCid = Range(m.range(at: 2), in: html),
                  let rTxt = Range(m.range(at: 3), in: html) else { continue }
            let cid = "/ch\(String(html[rN]))-\(String(html[rCid]))/"
            let t = BZParse.stripTags(String(html[rTxt]))
            guard !t.isEmpty else { continue }
            if let idx = byCid[cid] { pairs[idx].title = t; continue }
            byCid[cid] = pairs.count
            pairs.append((Int(String(html[rN])) ?? 0, cid, t))
        }
        let reB = try! NSRegularExpression(pattern:
            #"<a[^>]+href="/ch(\d+)-(\d+)/"[^>]*>([^<]{1,60})</a>"#)
        for m in reB.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let rN = Range(m.range(at: 1), in: html),
                  let rCid = Range(m.range(at: 2), in: html),
                  let rTxt = Range(m.range(at: 3), in: html) else { continue }
            let n = Int(String(html[rN])) ?? 0
            let cid = "/ch\(String(html[rN]))-\(String(html[rCid]))/"
            let t = BZParse.stripTags(String(html[rTxt]))
            if let idx = byCid[cid] {
                if pairs[idx].title.isEmpty { pairs[idx].title = t }
                continue
            }
            byCid[cid] = pairs.count
            pairs.append((n, cid, t.isEmpty ? "第\(n)话" : t))
        }
        pairs.sort { $0.n < $1.n }
        var chapters: [Chapter] = []
        for p in pairs {
            chapters.append(Chapter(section: 0, slot: chapters.count, title: p.title, cid: p.cid))
        }
        if chapters.isEmpty && html.contains("全网搜索") {
            // 上游已下架/版权屏蔽的书（如海贼王）：详情页只剩"用第三方搜索引擎"按钮
            throw SourceErr.blocked
        }
        guard !chapters.isEmpty else { throw SourceErr.invalidData }
        return Detail(slug: slug, title: title, author: author, cover: cover, chapters: chapters, source: id)
    }

    // MARK: 章节图片：解 Dean Edwards packed JS → newImgs 全量签名图

    func chapter(slug: String, cid: String, section: Int, slot: Int) async throws -> ChapterContent {
        let path = cid.hasPrefix("/") ? cid : "/" + cid
        let html = try await cachedGet("c:\(path)", base + path, referer: base + "/manhua\(slug)/", ttl: 300)
        return try parseChapter(html)
    }

    /// 绕缓存重拉：签名图 URL 有时效（t 参数当日到期），过期整话 404 时由阅读器自动重载
    func chapterRefresh(slug: String, cid: String, section: Int, slot: Int) async throws -> ChapterContent {
        let path = cid.hasPrefix("/") ? cid : "/" + cid
        let html = try await httpGet(base + path, referer: base + "/manhua\(slug)/")
        return try parseChapter(html)
    }

    private func parseChapter(_ html: String) throws -> ChapterContent {
        guard let packed = extractPacked(html) else { throw SourceErr.invalidData }
        let unpacked = deanEdwardsUnpack(packed)
        var urls = extractImageUrls(unpacked)
        if urls.isEmpty {
            // 兜底：部分章节可能用普通 imgData 数组
            urls = extractImageUrls(html)
        }
        guard !urls.isEmpty else { throw SourceErr.invalidData }
        let title = BZParse.firstGroup(#"<h1[^>]*>([^<]{1,80})</h1>"#, in: html)
            ?? BZParse.firstGroup(#"detail-list-2-info-title">([^<]{1,80})</p>"#, in: html)
            ?? BZParse.firstGroup(#"<title>([^<_]{1,40})[^<]*</title>"#, in: html).map { BZParse.stripTags($0) } ?? ""
        return ChapterContent(title: title, images: urls, decoy: false)
    }

    // MARK: Dean Edwards packer 解包（1kkk 章节页同款混淆，包子 App 已有同思路先例）

    private struct PackedJS {
        let p: String, a: Int, c: Int, k: [String]
    }

    private func extractPacked(_ html: String) -> PackedJS? {
        let full = try! NSRegularExpression(pattern:
            #"eval\(function\(p,a,c,k,e,[a-z]\)\{[\s\S]*?\}\('((?:[^'\\]|\\.)*)',(\d+),(\d+),'((?:[^'\\]|\\.)*)'\.split\('\|'\)"#)
        guard let mm = full.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              mm.numberOfRanges >= 5,
              let rP = Range(mm.range(at: 1), in: html),
              let rA = Range(mm.range(at: 2), in: html),
              let rC = Range(mm.range(at: 3), in: html),
              let rK = Range(mm.range(at: 4), in: html),
              let a = Int(String(html[rA])),
              let c = Int(String(html[rC])) else { return nil }
        let p = String(html[rP])
        let k = String(html[rK]).components(separatedBy: "|")
        return PackedJS(p: p, a: a, c: c, k: k)
    }

    /// Dean Edwards unpack：k[i] 为空时该 token 保持原样
    private func deanEdwardsUnpack(_ pk: PackedJS) -> String {
        func digit(_ n: Int, _ base: Int) -> String {
            var s = ""
            var n = n
            while true {
                let r = n % base
                n /= base
                let ch = r > 35 ? Character(UnicodeScalar(r + 29)!) :
                    Array("0123456789abcdefghijklmnopqrstuvwxyz")[r]
                s.insert(ch, at: s.startIndex)
                if n == 0 { break }
            }
            return s
        }
        var terms: [(tok: String, val: String)] = []
        for i in 0..<pk.c {
            let tok = digit(i, pk.a)
            let val = (i < pk.k.count && !pk.k[i].isEmpty) ? pk.k[i] : tok
            terms.append((tok, val))
        }
        // 长 token 先替换，避免短 token 是长 token 前缀时误伤
        terms.sort { $0.tok.count > $1.tok.count }
        var out = pk.p
        for (tok, val) in terms where val != tok {
            guard let re = try? NSRegularExpression(pattern: "\\b\(NSRegularExpression.escapedPattern(for: tok))\\b") else { continue }
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: escapedTemplate(val))
        }
        return out.replacingOccurrences(of: "\\'", with: "'")
    }

    /// 替换模板里的反斜杠引用（$ 等元字符转义）
    private func escapedTemplate(_ s: String) -> String {
        var out = ""
        for ch in s {
            if ch == "\\" || ch == "$" { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    private func extractImageUrls(_ text: String) -> [String] {
        let clean = text.replacingOccurrences(of: "\\/", with: "/")
        let re = try! NSRegularExpression(pattern: #"https?://[^'"\[\]]+?\.(?:jpg|webp|png)\?[^'"\[\]]+"#)
        var urls: [String] = []
        var seen = Set<String>()
        for m in re.matches(in: clean, range: NSRange(clean.startIndex..., in: clean)) {
            guard let r = Range(m.range, in: clean) else { continue }
            let u = String(clean[r])
            if !seen.contains(u) { seen.insert(u); urls.append(u) }
        }
        return urls
    }
}
