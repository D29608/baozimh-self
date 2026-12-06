import Foundation

// MARK: - 数据模型

struct Card: Identifiable, Codable, Hashable {
    let slug: String
    let title: String
    let cover: String
    let update: String
    var id: String { slug }
}

struct Chapter: Identifiable, Codable, Hashable {
    let section: Int
    let slot: Int
    let title: String
    let cid: String   // 目录链接里的真实 comic_id（可能带变体后缀）
    var id: String { "\(section)-\(slot)" }
}

struct Detail: Codable {
    let slug: String
    let title: String
    let author: String
    let cover: String
    let chapters: [Chapter]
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
    var id: String { slug }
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

    static func contains(_ slug: String) -> Bool {
        shelf.contains { $0.slug == slug }
    }

    static func toggle(_ slug: String, title: String, cover: String) {
        var s = shelf
        if let i = s.firstIndex(where: { $0.slug == slug }) {
            s.remove(at: i)
        } else {
            s.insert(ShelfItem(slug: slug, title: title, cover: cover,
                               lastSection: 0, lastSlot: 0, lastTitle: ""), at: 0)
        }
        shelf = s
    }

    static func markRead(slug: String, title: String, cover: String,
                         section: Int, slot: Int, chapterTitle: String) {
        var s = shelf
        if let i = s.firstIndex(where: { $0.slug == slug }) {
            s[i].lastSection = section
            s[i].lastSlot = slot
            s[i].lastTitle = chapterTitle
            shelf = s
        }
        // 历史记录（与书架独立，最多 30 条）
        var h = history
        if let i = h.firstIndex(where: { $0.slug == slug }) {
            h.remove(at: i)
        }
        h.insert(ShelfItem(slug: slug, title: title, cover: cover,
                           lastSection: section, lastSlot: slot, lastTitle: chapterTitle), at: 0)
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

    static func lastRead(_ slug: String) -> (Int, Int, String)? {
        guard let i = shelf.firstIndex(where: { $0.slug == slug }) else { return nil }
        let it = shelf[i]
        if it.lastSlot == 0 && it.lastTitle.isEmpty { return nil }
        return (it.lastSection, it.lastSlot, it.lastTitle)
    }
}
