import Foundation

// MARK: - 再漫画（zaimanhua.com）
//
// 移植自开源项目 suiyuran/aidoku-zh-sources（Rust / Aidoku 源），全链路官方 JSON API、无需签名：
// - 列表：GET manhua.zaimanhua.com/api/v1/comic1/filter?sortType=0&page={p}&size=18&status=0&audience=0&theme=0&cate=0&firstLetter=
// - 搜索：GET manhua.zaimanhua.com/app/v1/search/index?keyword={kw}&source=0&page={p}&size=20
// - 详情：GET v4api.zaimanhua.com/app/v1/comic/detail/{id}（含全量章节，可能在多个分组里）
// - 阅读：GET manhua.zaimanhua.com/api/v1/comic1/chapter/detail?channel=pc&app_name=zmh&version=1.0.0&comic_id=&chapter_id=
// 图床 images.zaimanhua.com，无防盗链

final class ZaimanhuaSource: ComicSource {
    let id = "zaimanhua"
    let displayName = "再漫画"
    var onState: ((Bool, String) -> Void)?

    private(set) var isBooted = false
    private let api = "https://manhua.zaimanhua.com/api/v1"
    private let app = "https://manhua.zaimanhua.com/app/v1"
    private let v4 = "https://v4api.zaimanhua.com/app/v1"

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpAdditionalHeaders = ["User-Agent": AppUA]
        cfg.timeoutIntervalForRequest = 20
        return URLSession(configuration: cfg)
    }()

    // MARK: 启动

    func boot() async {
        report(false, "连接再漫画…")
        do {
            let cards = try await fetchList(page: 1)
            guard !cards.isEmpty else { throw SourceErr.invalidData }
            isBooted = true
            report(true, "已连接")
        } catch {
            report(false, "连接失败：再漫画不可达（可换网络或切换其他源）")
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

    private func str(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let i = v as? Int { return String(i) }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }

    // MARK: 列表 / 搜索

    func home() async throws -> [Card] {
        try await fetchList(page: 1)
    }

    func classify() async throws -> [Card] {
        try await fetchList(page: 1)
    }

    private func fetchList(page: Int) async throws -> [Card] {
        let url = "\(api)/comic1/filter?sortType=0&page=\(page)&size=18"
            + "&status=0&audience=0&theme=0&cate=0&firstLetter="
        let json = try await getJSON(url, referer: "https://m.zaimanhua.com/")
        guard let data = json["data"] as? [String: Any],
              let list = data["comicList"] as? [[String: Any]] else { throw SourceErr.invalidData }
        var cards: [Card] = []
        var seen = Set<String>()
        for it in list {
            let slug = str(it["id"])
            guard !slug.isEmpty, let title = it["name"] as? String else { continue }
            guard !seen.contains(slug) else { continue }
            seen.insert(slug)
            cards.append(Card(slug: slug, title: title, cover: it["cover"] as? String ?? "",
                              update: "", source: id))
        }
        return cards
    }

    func search(_ kw: String) async throws -> [Card] {
        let url = "\(app)/search/index?keyword=\(q(kw))&source=0&page=1&size=20"
        let json = try await getJSON(url, referer: "https://m.zaimanhua.com/")
        guard let data = json["data"] as? [String: Any],
              let list = data["list"] as? [[String: Any]] else { return [] }
        var cards: [Card] = []
        var seen = Set<String>()
        for it in list {
            let slug = str(it["id"] ?? it["comic_id"])
            guard !slug.isEmpty else { continue }
            let title = (it["title"] as? String) ?? (it["name"] as? String) ?? ""
            guard !title.isEmpty, !seen.contains(slug) else { continue }
            seen.insert(slug)
            cards.append(Card(slug: slug, title: title, cover: it["cover"] as? String ?? "",
                              update: "", source: id))
        }
        return cards
    }

    // MARK: 详情（一次拿全书 + 全量章节）

    func detail(slug: String) async throws -> Detail {
        let json = try await getJSON("\(v4)/comic/detail/\(slug)", referer: "https://m.zaimanhua.com/")
        guard let outer = json["data"] as? [String: Any],
              let d = outer["data"] as? [String: Any] else { throw SourceErr.invalidData }
        let title = (d["title"] as? String) ?? slug
        let cover = (d["cover"] as? String) ?? ""
        var authors: [String] = []
        for a in (d["authors"] as? [[String: Any]]) ?? [] {
            if let n = a["tag_name"] as? String, !n.isEmpty { authors.append(n) }
        }
        // 章节可能分「话/卷/番外」多个分组，全部合并
        var collected: [(cid: String, title: String)] = []
        for grp in (d["chapters"] as? [[String: Any]]) ?? [] {
            for ch in (grp["data"] as? [[String: Any]]) ?? [] {
                let cid = str(ch["chapter_id"])
                guard !cid.isEmpty else { continue }
                let t = (ch["chapter_title"] as? String) ?? ""
                collected.append((cid: cid, title: t.isEmpty ? "第\(collected.count + 1)话" : t))
            }
        }
        guard !collected.isEmpty else { throw SourceErr.invalidData }
        // 上游按「最新 → 最旧」返回；App 需要从第一话读起，故反转为正序
        collected.reverse()
        var chapters: [Chapter] = []
        for (i, c) in collected.enumerated() {
            chapters.append(Chapter(section: 0, slot: i, title: c.title, cid: c.cid))
        }
        return Detail(slug: slug, title: title, author: authors.joined(separator: ", "),
                      cover: cover, chapters: chapters, source: id)
    }

    func chapter(slug: String, cid: String, section: Int, slot: Int) async throws -> ChapterContent {
        let url = "\(api)/comic1/chapter/detail?channel=pc&app_name=zmh&version=1.0.0"
            + "&comic_id=\(slug)&chapter_id=\(cid)"
        let json = try await getJSON(url, referer: "https://m.zaimanhua.com/")
        guard let data = json["data"] as? [String: Any],
              let info = data["chapterInfo"] as? [String: Any],
              let pages = info["page_url"] as? [String] else {
            throw SourceErr.invalidData
        }
        let imgs = pages.filter { !$0.isEmpty }
        guard !imgs.isEmpty else { throw SourceErr.invalidData }
        return ChapterContent(title: (info["chapter_title"] as? String) ?? "",
                              images: imgs, decoy: false)
    }
}
