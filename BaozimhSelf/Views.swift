import SwiftUI
import UIKit

// MARK: - 图片加载（内存缓存）

final class ImageCache {
    static let shared = NSCache<NSString, UIImage>()
    private init() {}
}

struct RemoteImage: View {
    let url: String
    var body: some View {
        if let ui = ImageCache.shared.object(forKey: url as NSString) {
            Image(uiImage: ui).resizable().scaledToFit()
        } else {
            RemoteImageLoader(url: url)
        }
    }
}

private struct RemoteImageLoader: View {
    let url: String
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
                ImagePipeline.shared.load(url) { img, e in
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

// MARK: - 全局图片加载队列：FIFO 按页码顺序，最多 3 张并发（防跳页感）

final class ImagePipeline {
    static let shared = ImagePipeline()
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 3
        q.qualityOfService = .userInitiated
        return q
    }()

    func load(_ url: String, completion: @escaping (UIImage?, String) -> Void) {
        if let img = ImageCache.shared.object(forKey: url as NSString) {
            DispatchQueue.main.async { completion(img, "") }
            return
        }
        queue.addOperation {
            var lastErr = ""
            for attempt in 0..<2 {
                var u = url
                if attempt == 1 {
                    // 失败换 CDN 边缘改写 host（-ogsm1-uspho）
                    u = url.replacingOccurrences(of: ".bzcdn.net/", with: "-ogsm1-uspho.bzcdn.net/")
                }
                guard let u0 = URL(string: u) else { lastErr = "URL无效"; continue }
                var req = URLRequest(url: u0)
                req.setValue(BZSource.UA, forHTTPHeaderField: "User-Agent")
                req.setValue("https://cn.cnbzmg.com/", forHTTPHeaderField: "Referer")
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
                else { lastErr = "HTTP \(code)" }
            }
            DispatchQueue.main.async { completion(nil, lastErr) }
        }
    }
}

// MARK: - 首页：书架 + 搜索 + 最新

struct HomeView: View {
    @ObservedObject var app: AppState
    @State private var cards: [Card] = []
    @State private var loading = true
    @State private var errMsg = ""
    @State private var kw = ""
    @State private var reloadTick = 0
    @State private var showClassify = false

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
        .task(id: reloadTick) {
            await load()
        }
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
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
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
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 4)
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
                                    app.openReader(slug: item.slug, section: item.lastSection, slot: item.lastSlot)
                                } else {
                                    app.openComic(item.slug)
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
            let s = Store.shelf
            if !s.isEmpty {
                Text("书架")
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(s) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                RemoteImage(url: item.cover)
                                    .frame(width: 92, height: 121)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                Text(item.title).font(.caption2).lineLimit(2)
                                if !item.lastTitle.isEmpty {
                                    Text("读到 \(item.lastTitle)")
                                        .font(.system(size: 9))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(width: 92)
                            .onTapGesture { app.openComic(item.slug) }
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }
        }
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
                        CardView(card: c).onTapGesture { app.openComic(c.slug) }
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
                cards = try await BZSource.shared.classify()
            } else {
                cards = kw.isEmpty
                    ? try await BZSource.shared.home()
                    : try await BZSource.shared.search(kw)
            }
        } catch let e as BZSource.SourceErr {
            errMsg = e == .challenge ? "上游拦截（cookie 失效），重启 App 重试" : "加载失败"
        } catch {
            errMsg = "加载失败：\((error as NSError).localizedDescription)"
        }
        loading = false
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
    @State private var detail: Detail?
    @State private var errMsg = ""
    @State private var inShelf = false
    @State private var showChapters = true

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
            inShelf = Store.contains(slug)
            await load()
        }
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
                    if let last = Store.lastRead(slug) {
                        Button {
                            app.openReader(slug: slug, section: last.0, slot: last.1)
                        } label: {
                            Text("续读").font(.subheadline.bold())
                        }
                        .buttonStyle(.borderedProminent)
                    } else if let first = d.chapters.first {
                        Button {
                            app.openReader(slug: slug, section: first.section, slot: first.slot)
                        } label: {
                            Text("开始阅读").font(.subheadline.bold())
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button {
                        Store.toggle(slug, title: d.title, cover: d.cover)
                        inShelf = Store.contains(slug)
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
        VStack(spacing: 0) {
            Button {
                showChapters.toggle()
            } label: {
                HStack {
                    Text("目录 · \(d.chapters.count)话").font(.headline)
                    Spacer()
                    Image(systemName: showChapters ? "chevron.up" : "chevron.down")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            if showChapters {
                ForEach(d.chapters) { ch in
                    Button {
                        app.openReader(slug: slug, section: ch.section, slot: ch.slot)
                    } label: {
                        HStack {
                            Text(ch.title).font(.subheadline).lineLimit(1)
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
            detail = try await BZSource.shared.detail(slug: slug)
        } catch let e as BZSource.SourceErr {
            errMsg = e == .challenge ? "上游拦截（cookie 失效），重启 App 重试" : "加载失败"
        } catch {
            errMsg = "加载失败：\((error as NSError).localizedDescription)"
        }
    }
}

// MARK: - 阅读器

struct ReaderView: View {
    @ObservedObject var app: AppState
    let slug: String
    @State var section: Int
    @State var slot: Int

    @State private var content: ChapterContent?
    @State private var errMsg = ""
    @State private var showDrawer = false
    @State private var detail: Detail?

    private var chapterKey: String { "\(slug)|\(section)|\(slot)" }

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
                detail = try? await BZSource.shared.detail(slug: slug)
            }
        }
    }

    private func chapterBody(_ c: ChapterContent) -> some View {
        GeometryReader { geo in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(c.images.enumerated()), id: \.offset) { _, u in
                        RemoteImage(url: u)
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

    private func loadChapter() async {
        content = nil
        errMsg = ""
        do {
            // 确保 detail 已加载（拿章节的真实 cid，目录可能用变体 id）
            if detail == nil {
                detail = try? await BZSource.shared.detail(slug: slug)
            }
            let cid = detail?.chapters.first { $0.section == section && $0.slot == slot }?.cid ?? slug
            let c = try await BZSource.shared.chapter(slug: slug, cid: cid, section: section, slot: slot)
            content = c
            if !c.decoy {
                Store.markRead(slug: slug,
                               title: detail?.title ?? slug,
                               cover: detail?.cover ?? "",
                               section: section, slot: slot, chapterTitle: c.title)
                Prefetcher.prefetch(c.images, from: 0, limit: 6)
            }
        } catch let e as BZSource.SourceErr {
            if e == .challenge {
                // cookie 失效：自动重过挑战，成功则重试一次
                errMsg = "上游拦截，自动重连中…"
                await BZSource.shared.rechallenge()
                if BZSource.shared.booted {
                    errMsg = ""
                    let cid = detail?.chapters.first { $0.section == section && $0.slot == slot }?.cid ?? slug
                    let c = try? await BZSource.shared.chapter(slug: slug, cid: cid, section: section, slot: slot)
                    if let c = c {
                        content = c
                        if !c.decoy {
                            Store.markRead(slug: slug,
                                           title: detail?.title ?? slug,
                                           cover: detail?.cover ?? "",
                                           section: section, slot: slot, chapterTitle: c.title)
                            Prefetcher.prefetch(c.images, from: 0, limit: 6)
                        }
                        return
                    }
                }
                errMsg = "重连失败，请稍后重试"
            } else {
                errMsg = "加载失败"
            }
        } catch {
            errMsg = "加载失败：\((error as NSError).localizedDescription)"
        }
    }

    private func step(_ d: Int) {
        guard let list = detail?.chapters, !list.isEmpty else { return }
        let cur = list.firstIndex { $0.section == section && $0.slot == slot } ?? 0
        guard list.indices.contains(cur + d) else { return }
        section = list[cur + d].section
        slot = list[cur + d].slot
    }
}

// MARK: - 预加载（走全局队列，自动按序、限流）

enum Prefetcher {
    static func prefetch(_ urls: [String], from: Int, limit: Int) {
        guard from < urls.count else { return }
        for u in urls.dropFirst(from).prefix(limit) {
            ImagePipeline.shared.load(u) { _, _ in }
        }
    }
}
