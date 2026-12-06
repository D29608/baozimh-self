import Foundation
import WebKit

// MARK: - v1.1.0 多源架构：ComicSource 协议 + 源中心
//
// 每个漫画源实现本协议；SourceCenter 负责当前源切换、boot 状态汇聚与持久化。
// 书架/历史按 source 字段隔离，跨源打开会自动先 boot 对应源。

let AppUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Mobile/15E148 Safari/604.1"

enum SourceErr: Error, Equatable {
    case challenge          // 403 / 挑战门未过（cookie 失效）
    case unavailable        // 源彻底不可用（广告墙死循环 / 全线路挂）
    case blocked            // 该漫画被上游下架 / 版权屏蔽
    case badResponse(Int)
    case invalidData
}

// MARK: - 源协议

protocol ComicSource: AnyObject {
    var id: String { get }
    var displayName: String { get }
    var isBooted: Bool { get }
    /// 状态上报：SourceCenter 注入，参数 (booted, msg)
    var onState: ((Bool, String) -> Void)? { get set }

    func boot() async
    func rechallenge() async
    func home() async throws -> [Card]
    func search(_ kw: String) async throws -> [Card]
    func classify() async throws -> [Card]
    func detail(slug: String) async throws -> Detail
    func chapter(slug: String, cid: String, section: Int, slot: Int) async throws -> ChapterContent
    /// 绕过本地缓存强制重拉章节（签名图过期 404 时阅读器自动重载用）
    func chapterRefresh(slug: String, cid: String, section: Int, slot: Int) async throws -> ChapterContent
}

extension ComicSource {
    /// 默认实现：与 chapter 相同（无缓存的源天然满足）
    func chapterRefresh(slug: String, cid: String, section: Int, slot: Int) async throws -> ChapterContent {
        try await chapter(slug: slug, cid: cid, section: section, slot: slot)
    }
    /// 没有独立分类页的源默认回退到首页
    func classify() async throws -> [Card] { try await home() }
    func report(_ booted: Bool, _ msg: String) {
        onState?(booted, msg)
    }
}

// MARK: - 通用正则/文本工具（各源解析器共用）

enum BZParse {
    static func firstGroup(_ pattern: String, in text: String) -> String? {
        let re = try! NSRegularExpression(pattern: pattern)
        if let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) {
            return String(text[r])
        }
        return nil
    }

    static func stripTags(_ s: String) -> String {
        let re = try! NSRegularExpression(pattern: "<[^>]+>")
        let plain = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
        return plain
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - 源中心（唯一被 UI 观察的对象）

final class SourceCenter: ObservableObject {
    static let shared = SourceCenter()

    static let currentKey = "bzsource"

    @Published private(set) var currentID: String
    @Published var booted = false
    @Published var bootMsg = "正在连接漫画源…"

    // 野人漫画（yemancomic）上游已关站：aidoku-zh-sources 已将其标记失效，
    // 实测首页仅 9 本、多书仅 1 话且封面缺失 → v1.5.0 起移出源列表（文件保留备查）
    let all: [ComicSource] = [BaozimhSource(), KanmanSource(), OneKSource(), DongmanSource(),
                              MkzhanSource(), ZaimanhuaSource()]

    var current: ComicSource {
        all.first { $0.id == currentID } ?? all[0]
    }

    private init() {
        let saved = UserDefaults.standard.string(forKey: SourceCenter.currentKey) ?? "baozimh"
        currentID = saved
        for s in all {
            s.onState = { [weak self] booted, msg in
                Task { @MainActor in
                    self?.booted = booted
                    self?.bootMsg = msg
                }
            }
        }
    }

    /// 启动当前源（App 冷启动 / 重试）
    func boot() async {
        booted = false
        bootMsg = "正在连接 \(current.displayName)…"
        await current.boot()
        // 源内部会 report 终态；若源没报（理论上不会），这里兜底
    }

    /// 切换源并重新 boot
    func switchSource(_ id: String) async {
        guard id != currentID else { return }
        guard all.contains(where: { $0.id == id }) else { return }
        currentID = id
        UserDefaults.standard.set(id, forKey: SourceCenter.currentKey)
        await boot()
    }

    /// 若当前源与目标源不一致则先切换（书架/历史跨源打开时用）
    func ensure(_ id: String) async {
        if id != currentID { await switchSource(id) }
    }

    func rechallenge() async {
        booted = false
        bootMsg = "重连 \(current.displayName)…"
        await current.rechallenge()
    }

    // MARK: 图片 Referer 映射（图源 CDN 按站点配 Referer）

    static func imageReferer(for url: String) -> String? {
        if url.contains("bzcdn.net") { return "https://cn.cnbzmg.com/" }
        // 漫客栈图床（content.mkzcdn.com / oss.mkzcdn.com）：校验站点 Referer
        if url.contains("mkzcdn.com") { return "https://www.mkzhan.com/" }
        // 再漫画图床：images.zaimanhua.com（无强校验，带上更稳）
        if url.contains("zaimanhua.com") { return "https://m.zaimanhua.com/" }
        if url.contains("maofly.com") || url.contains("mhxysf.com") { return "https://www.maofly.com/" }
        if url.contains("kakeno.xyz") || url.contains("sunaya.xyz") || url.contains("yemancomic.com") {
            return "https://yemancomic.com/"
        }
        if url.contains("kaimanhua.com") || url.contains("yqmh.com") || url.contains("321mh.com") {
            return "https://m.kanman.com/"
        }
        // 极速漫画 cdndm5 图床：Referer 必须是章节页 URL 且 CID 与图链一致（首页 Referer 会 404）
        if url.contains("cdndm5.com"),
           let cid = BZParse.firstGroup(#"[?&]cid=(\d+)"#, in: url) {
            return "https://www.1kkk.com/ch1-\(cid)/"
        }
        return nil
    }
}
