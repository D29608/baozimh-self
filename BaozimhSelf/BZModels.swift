import Foundation

// MARK: - 数据模型（v1.1.0 多源：Card/Detail/ShelfItem 带 source 字段）

struct Card: Identifiable, Codable, Hashable {
    let slug: String
    let title: String
    let cover: String
    let update: String
    var source: String = "baozimh"
    var id: String { "\(source)|\(slug)" }
}

struct Chapter: Identifiable, Codable, Hashable {
    let section: Int
    let slot: Int
    let title: String
    let cid: String   // 目录链接里的真实章节 id（包子=变体 comic_id；漫画蜂=chapter 路径）
    var id: String { "\(section)-\(slot)" }
}

struct Detail: Codable {
    let slug: String
    let title: String
    let author: String
    let cover: String
    let chapters: [Chapter]
    var source: String = "baozimh"
}

struct ChapterContent {
    let title: String
    let images: [String]
    let decoy: Bool
}

struct SourceError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// MARK: - 书架 / 进度存储

struct ShelfItem: Codable, Identifiable {
    let slug: String
    let title: String
    let cover: String
    var lastSection: Int
    var lastSlot: Int
    var lastTitle: String
    var source: String   // 旧版本存储无此字段，解码时默认 baozimh
    var id: String { "\(source)|\(slug)" }

    enum CodingKeys: String, CodingKey {
        case slug, title, cover, lastSection, lastSlot, lastTitle, source
    }

    init(slug: String, title: String, cover: String,
         lastSection: Int, lastSlot: Int, lastTitle: String, source: String) {
        self.slug = slug; self.title = title; self.cover = cover
        self.lastSection = lastSection; self.lastSlot = lastSlot
        self.lastTitle = lastTitle; self.source = source
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        slug = try c.decode(String.self, forKey: .slug)
        title = try c.decode(String.self, forKey: .title)
        cover = try c.decode(String.self, forKey: .cover)
        lastSection = try c.decode(Int.self, forKey: .lastSection)
        lastSlot = try c.decode(Int.self, forKey: .lastSlot)
        lastTitle = try c.decode(String.self, forKey: .lastTitle)
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? "baozimh"
    }
}

enum Store {
    static let shelfKey = "bzshelf"
    static let lastKey = "bzlast"

    static var shelf: [ShelfItem] {
        get {
            if let d = UserDefaults.standard.data(forKey: shelfKey),
               let v = try? JSONDecoder().decode([ShelfItem].self, from: d) { return v }
            return []
        }
        set {
            if let d = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(d, forKey: shelfKey)
            }
        }
    }

    static func contains(_ slug: String, source: String) -> Bool {
        shelf.contains { $0.slug == slug && $0.source == source }
    }

    static func toggle(_ slug: String, title: String, cover: String, source: String) {
        var s = shelf
        if let i = s.firstIndex(where: { $0.slug == slug && $0.source == source }) {
            s.remove(at: i)
        } else {
            s.insert(ShelfItem(slug: slug, title: title, cover: cover,
                               lastSection: 0, lastSlot: 0, lastTitle: "", source: source), at: 0)
        }
        shelf = s
    }

    static func markRead(slug: String, title: String, cover: String, source: String,
                         section: Int, slot: Int, chapterTitle: String) {
        var s = shelf
        if let i = s.firstIndex(where: { $0.slug == slug && $0.source == source }) {
            s[i].lastSection = section
            s[i].lastSlot = slot
            s[i].lastTitle = chapterTitle
            shelf = s
        }
        // 历史记录（与书架独立，最多 30 条）
        var h = history
        if let i = h.firstIndex(where: { $0.slug == slug && $0.source == source }) {
            h.remove(at: i)
        }
        h.insert(ShelfItem(slug: slug, title: title, cover: cover,
                           lastSection: section, lastSlot: slot, lastTitle: chapterTitle,
                           source: source), at: 0)
        if h.count > 30 { h = Array(h.prefix(30)) }
        history = h
    }

    static let historyKey = "bzhistory"

    static var history: [ShelfItem] {
        get {
            if let d = UserDefaults.standard.data(forKey: historyKey),
               let v = try? JSONDecoder().decode([ShelfItem].self, from: d) { return v }
            return []
        }
        set {
            if let d = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(d, forKey: historyKey)
            }
        }
    }

    static func lastRead(_ slug: String, source: String) -> (Int, Int, String)? {
        guard let i = shelf.firstIndex(where: { $0.slug == slug && $0.source == source }) else { return nil }
        let it = shelf[i]
        if it.lastSlot == 0 && it.lastTitle.isEmpty { return nil }
        return (it.lastSection, it.lastSlot, it.lastTitle)
    }

    // MARK: 章节已读记录（v1.6.0，目录里打勾 / 统计已读数）

    private static let readKey = "bzread"

    private static var readMap: [String: [String]] {
        get {
            if let d = UserDefaults.standard.data(forKey: readKey),
               let v = try? JSONDecoder().decode([String: [String]].self, from: d) { return v }
            return [:]
        }
        set {
            if let d = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(d, forKey: readKey)
            }
        }
    }

    private static func chapterTag(_ section: Int, _ slot: Int) -> String { "\(section)-\(slot)" }

    static func markChapterRead(slug: String, source: String, section: Int, slot: Int) {
        var m = readMap
        let k = "\(source)|\(slug)"
        var arr = m[k] ?? []
        let tag = chapterTag(section, slot)
        guard !arr.contains(tag) else { return }
        arr.append(tag)
        // 单本最多记 5000 话，防止 UserDefaults 无限膨胀
        if arr.count > 5000 { arr.removeFirst(arr.count - 5000) }
        m[k] = arr
        readMap = m
    }

    static func readTags(slug: String, source: String) -> Set<String> {
        Set(readMap["\(source)|\(slug)"] ?? [])
    }

    // MARK: 清理（v1.7.0 设置页用）

    static func removeHistory(slug: String, source: String) {
        var h = history
        h.removeAll { $0.slug == slug && $0.source == source }
        history = h
    }

    static func clearHistory() { history = [] }

    static func clearShelf() { shelf = [] }

    static func removeFromShelf(slug: String, source: String) {
        var s = shelf
        s.removeAll { $0.slug == slug && $0.source == source }
        shelf = s
    }

    static func isChapterRead(_ ch: Chapter, slug: String, source: String) -> Bool {
        readTags(slug: slug, source: source).contains(chapterTag(ch.section, ch.slot))
    }
}
