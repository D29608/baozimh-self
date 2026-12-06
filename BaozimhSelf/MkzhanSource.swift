import Foundation

// MARK: - 漫客栈（mkzhan.com）
//
// 移植自开源项目 suiyuran/aidoku-zh-sources（Rust / Aidoku 源），全链路走官方 JSON API：
// - 列表：GET comic.mkzcdn.com/search/filter/?theme_id=0&order=3&page_num={p}&page_size=15
// - 搜索：GET comic.mkzcdn.com/search/keyword/?keyword={kw}&page_num={p}&page_size=20
// - 详情：GET comic.mkzcdn.com/comic/info/?comic_id={id}
// - 章节：GET comic.mkzcdn.com/chapter/v1/?comic_id={id}
// - 阅读：GET comic.mkzcdn.com/chapter/content/v1/?comic_id=&chapter_id=&format=1&quality=1&type=1&uid=&sign=
// 图片 content.mkzcdn.com 需 Referer https://www.mkzhan.com/（见 SourceCenter.imageReferer）

final class MkzhanSource: ComicSource {
    let id = "mkzhan"
    let displayName = "漫客栈"
    var onState: ((Bool, String) -> Void)?

    private(set) var isBooted = false
    private let api = "https://comic.mkzcdn.com"
    /// 阅读接口签名（上游客户端常量，长期有效；失效时阅读会报解析失败）
    private let uid = "77836140"
    private let sign = "8aa5c8dc2a9b1e831ab159a2166fb6f4"

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpAdditionalHeaders = ["User-Agent": AppUA]
        cfg.timeoutIntervalForRequest = 20
        return URLSession(configuration: cfg)
    }()

    // MARK: 启动

    func boot() async {
        report(false, "连接漫客栈…")
        do {
            let cards = try await fetchList(page: 1)
            guard !cards.isEmpty else { throw SourceErr.invalidData }
            isBooted = true
            report(true, "已连接")
        } catch {
            report(false, "连接失败：漫客栈不可达（可换网络或切换其他源）")
        }
    }

    func rechallenge() async {
        isBooted = false
        await boot()
    }

    // MARK: HTTP / JSON

    private func getJSON(_ url: String, referer: String? = nil) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: url)!)
        if let r = referer { req.setValue(r, forHTTPHeaderField: "Referer") }
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw SourceErr.badResponse(code) }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SourceErr.invalidData
        }
        return obj
    }

    private func q(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s
    }

    // MARK: API

    func home() async throws -> [Card] {
        try await fetchList(page: 1)
    }

    func classify() async throws -> [Card] {
        try await fetchList(page: 1)
    }

    /// 分类/列表页（theme_id=0 全部，order=3 人气）
    private func fetchList(page: Int) async throws -> [Card] {
        let url = "\(api)/search/filter/?theme_id=0&order=3&page_num=\(page)&page_size=15"
        let json = try await getJSON(url, referer: "https://www.mkzhan.com/")
        guard let data = json["data"] as? [String: Any],
              let list = data["list"] as? [[String: Any]] else { throw SourceErr.invalidData }
        var cards: [Card] = []
        var seen = Set<String>()
        for it in list {
            guard let cid = it["comic_id"], let title = it["title"] as? String else { continue }
            let slug = String(describing: cid)
            guard !seen.contains(slug) else { continue }
            seen.insert(slug)
            let cover = (it["cover"] as? String) ?? ""
            cards.append(Card(slug: slug, title: title, cover: cover, update: "", source: id))
        }
        return cards
    }

    func search(_ kw: String) async throws -> [Card] {
        let url = "\(api)/search/keyword/?keyword=\(q(kw))&page_num=1&page_size=20"
        let json = try await getJSON(url, referer: "https://www.mkzhan.com/")
        // 无结果时上游返回 {code:"199", message:"搜索结果为空"}
        guard let data = json["data"] as? [String: Any],
              let list = data["list"] as? [[String: Any]] else { return [] }
        var cards: [Card] = []
        var seen = Set<String>()
        for it in list {
            guard let cid = it["comic_id"], let title = it["title"] as? String else { continue }
            let slug = String(describing: cid)
            guard !seen.contains(slug) else { continue }
            seen.insert(slug)
            cards.append(Card(slug: slug, title: title, cover: (it["cover"] as? String) ?? "",
                              update: "", source: id))
        }
        return cards
    }

    func detail(slug: String) async throws -> Detail {
        // 基本信息与章节列表两个接口并行取
        async let infoTask = getJSON("\(api)/comic/info/?comic_id=\(slug)", referer: "https://www.mkzhan.com/")
        async let chapTask = getJSON("\(api)/chapter/v1/?comic_id=\(slug)", referer: "https://www.mkzhan.com/")
        let infoJSON = try await infoTask
        let chapJSON = try await chapTask

        var title = slug
        var cover = ""
        var author = ""
        if let d = infoJSON["data"] as? [String: Any] {
            title = (d["title"] as? String) ?? slug
            cover = (d["cover"] as? String) ?? ""
            // 详情接口只给 author_id 不给作者名，留空由 UI 显示「未知作者」
        }
        guard let data = chapJSON["data"] as? [[String: Any]] else {
            throw SourceErr.invalidData
        }
        // 上游按「第1话 → 最新」正序返回，直接保序即可（App 从第一话读起）
        var chapters: [Chapter] = []
        for (i, it) in data.enumerated() {
            guard let cid = it["chapter_id"] else { continue }
            let rawTitle = (it["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let vip = (it["is_vip"] as? String) == "1" || (it["is_vip"] as? Int) == 1
            let t = rawTitle.isEmpty ? "第\(i + 1)话" : (vip ? "🔒 \(rawTitle)" : rawTitle)
            chapters.append(Chapter(section: 0, slot: i, title: t, cid: String(describing: cid)))
        }
        guard !chapters.isEmpty else { throw SourceErr.invalidData }
        return Detail(slug: slug, title: title, author: author, cover: cover,
                      chapters: chapters, source: id)
    }

    func chapter(slug: String, cid: String, section: Int, slot: Int) async throws -> ChapterContent {
        let url = "\(api)/chapter/content/v1/?comic_id=\(slug)&chapter_id=\(cid)"
            + "&format=1&quality=1&type=1&uid=\(uid)&sign=\(sign)"
        let json = try await getJSON(url, referer: "https://www.mkzhan.com/")
        guard let data = json["data"] as? [String: Any],
              let pages = data["page"] as? [[String: Any]] else {
            // 付费/会员章节上游不给图
            throw SourceErr.invalidData
        }
        var imgs: [String] = []
        for p in pages {
            if let u = p["image"] as? String, !u.isEmpty { imgs.append(u) }
        }
        guard !imgs.isEmpty else { throw SourceErr.invalidData }
        return ChapterContent(title: "", images: imgs, decoy: false)
    }
}
