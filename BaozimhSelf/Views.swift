import SwiftUI
import UIKit

// MARK: - 图片加载（内存缓存）

final class ImageCache {
    static let shared = NSCache<NSString, UIImage>()
    private init() {}
}

struct RemoteImage: View {
    let url: String
    var reader = false
    var body: some View {
        if let ui = ImageCache.shared.object(forKey: url as NSString) {
            Image(uiImage: ui).resizable().scaledToFit()
        } else {
            RemoteImageLoader(url: url, reader: reader)
        }
    }
}

private struct RemoteImageLoader: View {
    let url: String
    var reader = false
    @State private var ui: UIImage?
    @State private var err = ""
    @State private var attemptTick = 0

    var body: some View {
        Group {
            if let ui = ui {
                Image(uiImage: ui).resizable().scaledToFit()
            } else if !err.isEmpty {
                Color(.secondarySystemBackground)
                    .overlay(Text("加载失败 \(err) · 点按重试").font(.caption2).foregroundColor(.secondary))
                    .onTapGesture { err = ""; attemptTick += 1 }
            } else {
                Color(.secondarySystemBackground)
                    .overlay(ProgressView())
            }
        }
        .task(id: "\(url)#\(attemptTick)") {
            let result = await withCheckedContinuation { (cont: CheckedContinuation<(UIImage?, String), Never>) in
                ImagePipeline.shared.load(url, reader: reader) { img, e in
                    cont.resume(returning: (img, e))
                }
            }
            if let img = result.0 {
                ui = img
                err = ""
            } else {
                err = result.1
            }
        }
    }
}

// MARK: - 全局图片加载：阅读器串行队列（严格按页码顺序出图）+ 封面并行队列
//
// v1.3.0：并发 3 时大图慢图会先被小图"超车"，阅读时出现跳图；
// 阅读器改走单并发 FIFO，图片严格按页序逐张出现；封面/缩略图另走 3 并发队列互不干扰。

final class ImagePipeline {
    static let shared = ImagePipeline()

    // 阅读器 404 计数（签名图过期时整话 404，阅读器据此自动重拉本话）
    private static let errLock = NSLock()
    private static var _reader404 = 0
    static var reader404Count: Int {
        errLock.lock(); defer { errLock.unlock() }
        return _reader404
    }
    static func resetReader404() {
        errLock.lock(); defer { errLock.unlock() }
        _reader404 = 0
    }
    private static func noteReader404() {
        errLock.lock(); defer { errLock.unlock() }
        _reader404 += 1
    }
    private let readerQueue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1   // 串行：保证按页序
        q.qualityOfService = .userInitiated
        return q
    }()
    private let coverQueue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 3
        q.qualityOfService = .default
        return q
    }()

    func load(_ url: String, reader: Bool = false, completion: @escaping (UIImage?, String) -> Void) {
        if let img = ImageCache.shared.object(forKey: url as NSString) {
            DispatchQueue.main.async { completion(img, "") }
            return
        }
        let queue = reader ? readerQueue : coverQueue
        queue.addOperation {
            var lastErr = ""
            for attempt in 0..<2 {
                var u = url
                // 包子图源：第一次尝试走 CDN 边缘改写 host（实测更快），
                // 第二次回原始域名（边缘域个别图失效时兜底）
                if attempt == 0 && u.contains(".bzcdn.net/") {
                    u = u.replacingOccurrences(of: ".bzcdn.net/", with: "-ogsm1-uspho.bzcdn.net/")
                }
                guard let u0 = URL(string: u) else { lastErr = "URL无效"; continue }
                var req = URLRequest(url: u0)
                req.setValue(AppUA, forHTTPHeaderField: "User-Agent")
                if let referer = SourceCenter.imageReferer(for: u) {
                    req.setValue(referer, forHTTPHeaderField: "Referer")
                }
                req.timeoutInterval = 25
                let sem = DispatchSemaphore(value: 0)
                var data: Data?
                var code = 0
                URLSession.shared.dataTask(with: req) { d, resp, _ in
                    data = d
                    code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    sem.signal()
                }.resume()
                sem.wait()
                if code == 200, let d = data, let img = UIImage(data: d) {
                    ImageCache.shared.setObject(img, forKey: url as NSString)
                    DispatchQueue.main.async { completion(img, "") }
                    return
                }
                if code == 200 { lastErr = "解码失败" }
                else if code == 0 { lastErr = "网络错误" }
                else {
                    lastErr = "HTTP \(code)"
                    if code == 404 && reader { Self.noteReader404() }
                }
            }
            DispatchQueue.main.async { completion(nil, lastErr) }
        }
    }
}

// MARK: - 首页：换源 + 书架 + 搜索 + 最新

struct HomeView: View {
    @ObservedObject var app: AppState
    @StateObject private var center = SourceCenter.shared
    @State private var cards: [Card] = []
    @State private var loading = true
    @State private var errMsg = ""
    @State private var kw = ""
    @State private var reloadTick = 0
    @State private var showClassify = false
    @AppStorage("shelf.view") private var shelfView = "row"
    @AppStorage("shelf.sort") private var shelfSort = "added"
    @State private var shelfTick = 0
    @State private var showGlobalSearch = false

    /// 书架排序（「最近阅读」= 有进度的排前面，再按书名）
    private var sortedShelf: [ShelfItem] {
        let s = Store.shelf
        switch shelfSort {
        case "title":
            return s.sorted { $0.title < $1.title }
        case "recent":
            return s.sorted { a, b in
                let ra = a.lastTitle.isEmpty ? 0 : 1
                let rb = b.lastTitle.isEmpty ? 0 : 1
                if ra != rb { return ra > rb }
                return a.title < b.title
            }
        default:
            return s
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            modeBar
            ScrollView {
                if showClassify {
                    grid
                } else {
                    historySection
                    shelfSection
                    Text("最新上架")
                        .font(.headline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                    grid
                }
            }
            .refreshable { reloadTick += 1 }
        }
        .task(id: "\(reloadTick)|\(center.currentID)") {
            await load()
        }
        .onAppear { shelfTick += 1 }
    }

    private var modeBar: some View {
        HStack(spacing: 8) {
            Button {
                showClassify = false
                kw = ""
                reloadTick += 1
            } label: {
                Text("最新").font(.subheadline.bold())
            }
            .buttonStyle(.bordered)
            .tint(showClassify ? .secondary : .accentColor)
            Button {
                showClassify = true
                kw = ""
                reloadTick += 1
            } label: {
                Text("分类").font(.subheadline.bold())
            }
            .buttonStyle(.bordered)
            .tint(showClassify ? .accentColor : .secondary)
            Spacer()
            sourcePicker
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
    }

    /// 换源菜单：切换后 SourceCenter 重新 boot，boot 期间由启动页接管
    private var sourcePicker: some View {
        Menu {
            ForEach(center.all, id: \.id) { s in
                Button {
                    Task { await center.switchSource(s.id) }
                } label: {
                    if s.id == center.currentID {
                        Label(s.displayName, systemImage: "checkmark")
                    } else {
                        Text(s.displayName)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "square.stack.3d.up")
                Text(center.current.displayName).font(.subheadline.bold())
                Image(systemName: "chevron.down").font(.caption2)
            }
        }
        .buttonStyle(.bordered)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            TextField("搜漫画…", text: $kw)
                .textFieldStyle(.roundedBorder)
                .submitLabel(.search)
                .onSubmit { reloadTick += 1 }
            Button {
                reloadTick += 1
            } label: {
                Image(systemName: kw.isEmpty ? "arrow.clockwise" : "magnifyingglass")
            }
            // 跨源搜索：一本在单源搜不到时，一次查所有源
            Button {
                showGlobalSearch = true
            } label: {
                Image(systemName: "globe.asia.australia")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .sheet(isPresented: $showGlobalSearch) {
            GlobalSearchView(app: app, center: SourceCenter.shared)
        }
    }

    @ViewBuilder
    private var historySection: some View {
        if kw.isEmpty && !showClassify {
            let h = Store.history
            if !h.isEmpty {
                Text("历史记录")
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(h) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                RemoteImage(url: item.cover)
                                    .frame(width: 92, height: 121)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                    .overlay(alignment: .topLeading) {
                                        sourceBadge(item.source)
                                    }
                                Text(item.title).font(.caption2).lineLimit(2)
                                if !item.lastTitle.isEmpty {
                                    Text("读到 \(item.lastTitle)")
                                        .font(.system(size: 9))
                                        .foregroundColor(.orange)
                                        .lineLimit(1)
                                }
                            }
                            .frame(width: 92)
                            .onTapGesture {
                                if item.lastSlot > 0 {
                                    app.openReader(slug: item.slug, source: item.source,
                                                   section: item.lastSection, slot: item.lastSlot)
                                } else {
                                    app.openComic(item.slug, source: item.source)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }
        }
    }

    @ViewBuilder
    private var shelfSection: some View {
        if kw.isEmpty {
            _ = shelfTick
            let s = sortedShelf
            if !s.isEmpty {
                HStack(spacing: 10) {
                    Text("书架 · \(s.count)").font(.headline)
                    Spacer()
                    Menu {
                        Picker("排序", selection: $shelfSort) {
                            Text("最近阅读").tag("recent")
                            Text("书名").tag("title")
                            Text("添加顺序").tag("added")
                        }
                        Divider()
                        Button {
                            shelfView = shelfView == "grid" ? "row" : "grid"
                        } label: {
                            Label(shelfView == "grid" ? "换横滑卡片" : "换网格视图",
                                  systemImage: shelfView == "grid"
                                    ? "rectangle.grid.1x2" : "square.grid.2x2")
                        }
                    } label: {
                        Image(systemName: shelfView == "grid"
                              ? "square.grid.2x2" : "rectangle.grid.1x2")
                            .font(.subheadline)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                if shelfView == "grid" {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 12)],
                              spacing: 14) {
                        ForEach(s) { item in shelfCard(item, width: nil) }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 4)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(s) { item in shelfCard(item, width: 92) }
                        }
                        .padding(.horizontal, 14)
                    }
                    .padding(.top, 4)
                }
            }
        }
    }

    /// 书架卡片：横滑固定宽 92，网格自适应
    private func shelfCard(_ item: ShelfItem, width: CGFloat?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            RemoteImage(url: item.cover)
                .aspectRatio(285.0 / 375.0, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .topLeading) { sourceBadge(item.source) }
            Text(item.title).font(.caption2).lineLimit(2)
            if !item.lastTitle.isEmpty {
                Text("读到 \(item.lastTitle)")
                    .font(.system(size: 9))
                    .foregroundColor(.orange.opacity(0.9))
                    .lineLimit(1)
            }
        }
        .frame(width: width)
        .contentShape(Rectangle())
        .onTapGesture { app.openComic(item.slug, source: item.source) }
    }

    /// 源角标：取显示名首字（包 / 蜂）
    private func sourceBadge(_ source: String) -> some View {
        let name = SourceCenter.shared.all.first { $0.id == source }?.displayName ?? source
        return Text(String(name.prefix(1)))
            .font(.system(size: 10, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Capsule().fill(.black.opacity(0.6)))
            .padding(4)
    }

    private var grid: some View {
        Group {
            if loading {
                VStack { ProgressView().padding(40) }
            } else if !errMsg.isEmpty {
                Text(errMsg).font(.footnote).foregroundColor(.secondary).padding(30)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 12)], spacing: 14) {
                    ForEach(cards) { c in
                        CardView(card: c).onTapGesture { app.openComic(c.slug, source: c.source) }
                    }
                }
                .padding(14)
            }
        }
    }

    private func load() async {
        loading = true
        errMsg = ""
        do {
            if showClassify {
                cards = try await center.current.classify()
            } else {
                cards = kw.isEmpty
                    ? try await center.current.home()
                    : try await center.current.search(kw)
            }
        } catch let e as SourceErr {
            errMsg = friendlyError(e)
        } catch {
            errMsg = "加载失败：\((error as NSError).localizedDescription)"
        }
        loading = false
    }
}

/// 统一错误文案
func friendlyError(_ e: SourceErr) -> String {
    switch e {
    case .challenge: return "上游拦截（cookie 失效），重启 App 重试"
    case .unavailable: return "源暂不可用（广告墙拦截/站点异常），可换网络或切换其他源"
    case .blocked: return "该漫画已被上游下架或版权屏蔽，换其他源试试"
    case .invalidData: return "解析失败（页面结构可能已变化）"
    case .badResponse(let c): return "加载失败（HTTP \(c)）"
    }
}

struct CardView: View {
    let card: Card
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            RemoteImage(url: card.cover)
                .aspectRatio(285.0/375.0, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            Text(card.title).font(.caption).lineLimit(2)
            Text(card.update).font(.system(size: 10)).foregroundColor(.secondary).lineLimit(1)
        }
    }
}

// MARK: - 详情

struct ComicDetailView: View {
    @ObservedObject var app: AppState
    let slug: String
    let source: String
    @State private var detail: Detail?
    @State private var errMsg = ""
    @State private var inShelf = false
    @State private var showChapters = true
    @State private var reverseChapters = false
    @State private var readTick = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { app.goHome() } label: { Image(systemName: "chevron.left").font(.title3) }
                Spacer()
                Text(detail?.title ?? "加载中").font(.headline).lineLimit(1)
                Spacer()
                Color.clear.frame(width: 28)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            ScrollView {
                if let d = detail {
                    hero(d)
                    chapterList(d)
                } else if !errMsg.isEmpty {
                    Text(errMsg).padding(30).font(.footnote)
                } else {
                    ProgressView().padding(50)
                }
            }
        }
        .task {
            inShelf = Store.contains(slug, source: source)
            await load()
        }
        // 从阅读器返回后刷新已读标记
        .onAppear { readTick += 1 }
    }

    private func hero(_ d: Detail) -> some View {
        HStack(alignment: .top, spacing: 14) {
            RemoteImage(url: d.cover)
                .frame(width: 110, height: 145)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 8) {
                Text(d.title).font(.title3.bold())
                Text("\(d.author.isEmpty ? "未知作者" : d.author) · 共\(d.chapters.count)话")
                    .font(.caption).foregroundColor(.secondary)
                HStack(spacing: 8) {
                    if let last = Store.lastRead(slug, source: source) {
                        Button {
                            app.openReader(slug: slug, source: source, section: last.0, slot: last.1)
                        } label: {
                            Text("续读").font(.subheadline.bold())
                        }
                        .buttonStyle(.borderedProminent)
                    } else if let first = d.chapters.first {
                        Button {
                            app.openReader(slug: slug, source: source,
                                           section: first.section, slot: first.slot)
                        } label: {
                            Text("开始阅读").font(.subheadline.bold())
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button {
                        Store.toggle(slug, title: d.title, cover: d.cover, source: source)
                        inShelf = Store.contains(slug, source: source)
                    } label: {
                        Text(inShelf ? "移出书架" : "加书架").font(.subheadline)
                    }
                    .buttonStyle(.bordered)
                }
            }
            Spacer()
        }
        .padding(14)
    }

    private func chapterList(_ d: Detail) -> some View {
        _ = readTick   // 依赖已读记录变化触发刷新
        let readSet = Store.readTags(slug: slug, source: source)
        let readCount = d.chapters.filter { readSet.contains("\($0.section)-\($0.slot)") }.count
        let list = reverseChapters ? Array(d.chapters.reversed()) : d.chapters
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { showChapters.toggle() } label: {
                    Text("目录 · \(d.chapters.count)话").font(.headline)
                }
                .buttonStyle(.plain)
                Spacer()
                if readCount > 0 {
                    Text("已读 \(readCount)")
                        .font(.caption2).foregroundColor(.green)
                }
                Button { reverseChapters.toggle() } label: {
                    Label(reverseChapters ? "最新在前" : "从头看",
                          systemImage: "arrow.up.arrow.down")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                Button { showChapters.toggle() } label: {
                    Image(systemName: showChapters ? "chevron.up" : "chevron.down")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            if showChapters {
                ForEach(list) { ch in
                    let isRead = readSet.contains("\(ch.section)-\(ch.slot)")
                    Button {
                        app.openReader(slug: slug, source: source,
                                       section: ch.section, slot: ch.slot)
                    } label: {
                        HStack(spacing: 8) {
                            if isRead {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption).foregroundColor(.green.opacity(0.8))
                            }
                            Text(ch.title)
                                .font(.subheadline)
                                .lineLimit(1)
                                .foregroundColor(isRead ? .secondary : .primary)
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption2).foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Divider().padding(.leading, 14)
                }
            }
        }
    }

    private func load() async {
        do {
            detail = try await SourceCenter.shared.current.detail(slug: slug)
        } catch let e as SourceErr {
            errMsg = friendlyError(e)
        } catch {
            errMsg = "加载失败：\((error as NSError).localizedDescription)"
        }
    }
}

// MARK: - 阅读器（v1 旧版，v1.6.0 起由 ReaderV2.swift 的 ReaderView 取代）

struct LegacyReaderView: View {
    @ObservedObject var app: AppState
    let slug: String
    let source: String
    @State var section: Int
    @State var slot: Int

    @State private var content: ChapterContent?
    @State private var errMsg = ""
    @State private var showDrawer = false
    @State private var detail: Detail?

    private var chapterKey: String { "\(source)|\(slug)|\(section)|\(slot)" }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { app.closeReader() } label: {
                    Image(systemName: "chevron.left").font(.title3)
                }
                Text(content?.title ?? "…").font(.headline).lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.thinMaterial)

            ZStack {
                Color.black.ignoresSafeArea()
                if let c = content {
                    if c.decoy {
                        VStack(spacing: 10) {
                            Image(systemName: "lock.shield").font(.largeTitle)
                            Text("本话网页端暂未开放（上游限制）\n可看前一话")
                                .font(.footnote).multilineTextAlignment(.center)
                        }.foregroundColor(.white)
                    } else {
                        chapterBody(c)
                    }
                } else if !errMsg.isEmpty {
                    Text(errMsg).foregroundColor(.white).font(.footnote).padding(20)
                } else {
                    ProgressView().tint(.white).scaleEffect(1.3)
                }
            }
        }
        .background(Color.black)
        .overlay(alignment: .bottom) { bottomBar }
        .task(id: chapterKey) {
            await loadChapter()
        }
        .task {
            if detail == nil {
                detail = try? await SourceCenter.shared.current.detail(slug: slug)
            }
        }
    }

    private func chapterBody(_ c: ChapterContent) -> some View {
        GeometryReader { geo in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(c.images.enumerated()), id: \.offset) { _, u in
                        RemoteImage(url: u, reader: true)
                            .frame(width: geo.size.width)
                            .contentShape(Rectangle())
                    }
                    Text("已到本话末尾 · 底部按钮翻话")
                        .font(.caption).foregroundColor(.white.opacity(0.5)).padding(20)
                }
            }
        }
    }

    private var bottomBar: some View {
        HStack {
            Button { step(-1) } label: { Text("上一话").font(.subheadline) }
                .buttonStyle(.bordered)
            Spacer()
            Button { showDrawer = true } label: { Text("目录").font(.subheadline) }
                .buttonStyle(.bordered)
            Spacer()
            Button { step(1) } label: { Text("下一话").font(.subheadline) }
                .buttonStyle(.bordered)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.thinMaterial)
        .sheet(isPresented: $showDrawer) { chapterDrawer }
    }

    private var chapterDrawer: some View {
        NavigationView {
            List {
                if let d = detail {
                    ForEach(d.chapters) { ch in
                        Button {
                            showDrawer = false
                            section = ch.section
                            slot = ch.slot
                        } label: {
                            HStack {
                                Text(ch.title).font(.subheadline)
                                Spacer()
                                if ch.section == section && ch.slot == slot {
                                    Image(systemName: "checkmark").foregroundColor(.orange)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func loadChapter(refresh: Bool = false) async {
        content = nil
        errMsg = ""
        do {
            // 确保 detail 已加载（拿章节的真实 cid）
            if detail == nil {
                detail = try? await SourceCenter.shared.current.detail(slug: slug)
            }
            let cid = detail?.chapters.first { $0.section == section && $0.slot == slot }?.cid ?? slug
            let c = refresh
                ? try await SourceCenter.shared.current.chapterRefresh(slug: slug, cid: cid, section: section, slot: slot)
                : try await SourceCenter.shared.current.chapter(slug: slug, cid: cid, section: section, slot: slot)
            // 长话拆节合并：同一话标题在目录里连续多条（包子 section 0/1/2…），
            // 自动把后续同名分页的图片接在本话后面，避免"一话只能看一部分"
            var imgs = c.images
            if let list = detail?.chapters,
               let idx = list.firstIndex(where: { $0.section == section && $0.slot == slot }) {
                var i = idx + 1
                while i < list.count, !c.title.isEmpty, list[i].title == c.title, imgs.count < 600 {
                    if let more = try? await SourceCenter.shared.current.chapter(
                        slug: slug, cid: list[i].cid, section: list[i].section, slot: list[i].slot),
                       !more.decoy {
                        imgs.append(contentsOf: more.images)
                    } else {
                        break
                    }
                    i += 1
                }
            }
            let merged = ChapterContent(title: c.title, images: imgs, decoy: c.decoy)
            content = merged
            if !merged.decoy {
                Store.markRead(slug: slug,
                               title: detail?.title ?? slug,
                               cover: detail?.cover ?? "",
                               source: source,
                               section: section, slot: slot, chapterTitle: c.title)
                Prefetcher.prefetch(merged.images, from: 0, limit: 10)
            }
            // 404 自动重载：签名图 URL 过期（如极速每日零点到期）会整话 404。
            // 等 3 秒统计阅读队列 404 数，≥3 则绕缓存强制重拉一次本话（新签名）。
            if !refresh {
                ImagePipeline.resetReader404()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if !Task.isCancelled, content != nil, ImagePipeline.reader404Count >= 3 {
                    await loadChapter(refresh: true)
                }
            }
        } catch let e as SourceErr {
            if e == .challenge {
                // cookie 失效：自动重过挑战，成功则重试一次
                errMsg = "上游拦截，自动重连中…"
                await SourceCenter.shared.rechallenge()
                if SourceCenter.shared.current.isBooted {
                    errMsg = ""
                    let cid = detail?.chapters.first { $0.section == section && $0.slot == slot }?.cid ?? slug
                    let c = try? await SourceCenter.shared.current.chapter(slug: slug, cid: cid, section: section, slot: slot)
                    if let c = c {
                        content = c
                        if !c.decoy {
                            Store.markRead(slug: slug,
                                           title: detail?.title ?? slug,
                                           cover: detail?.cover ?? "",
                                           source: source,
                                           section: section, slot: slot, chapterTitle: c.title)
                            Prefetcher.prefetch(c.images, from: 0, limit: 10)
                        }
                        return
                    }
                }
                errMsg = "重连失败，请稍后重试"
            } else {
                errMsg = friendlyError(e)
            }
        } catch {
            errMsg = "加载失败：\((error as NSError).localizedDescription)"
        }
    }

    private func step(_ d: Int) {
        guard let list = detail?.chapters, !list.isEmpty,
              let cur = list.firstIndex(where: { $0.section == section && $0.slot == slot }) else { return }
        var t = cur + d
        // 跳过同名分页（长话拆节已在阅读时合并，翻话直接落到下一话）
        while list.indices.contains(t), !list[cur].title.isEmpty, list[t].title == list[cur].title {
            t += d
        }
        guard list.indices.contains(t) else { return }
        section = list[t].section
        slot = list[t].slot
    }
}

// MARK: - 预加载（走全局队列，自动按序、限流）

enum Prefetcher {
    static func prefetch(_ urls: [String], from: Int, limit: Int) {
        guard from < urls.count else { return }
        for u in urls.dropFirst(from).prefix(limit) {
            ImagePipeline.shared.load(u, reader: true) { _, _ in }
        }
    }
}
