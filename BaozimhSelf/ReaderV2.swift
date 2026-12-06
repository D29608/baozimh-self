import SwiftUI
import UIKit

// MARK: - 阅读设置模型（交互参考 Aidoku 阅读器设置：模式 / 方向 / 间距 / 点击隐藏）

enum ReadMode: String, CaseIterable, Identifiable {
    case scroll, paged
    var id: String { rawValue }
    var label: String { self == .scroll ? "连续竖滑" : "左右翻页" }
}

enum ReadDirection: String, CaseIterable, Identifiable {
    case ltr, rtl
    var id: String { rawValue }
    var label: String { self == .ltr ? "从左到右" : "从右到左（日漫）" }
}

struct ReaderSettingsSheet: View {
    @AppStorage("rd.mode") private var modeRaw = ReadMode.scroll.rawValue
    @AppStorage("rd.dir") private var dirRaw = ReadDirection.ltr.rawValue
    @AppStorage("rd.gap") private var gap: Double = 0
    @AppStorage("rd.taphide") private var tapHide = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            Form {
                Section("翻页方式") {
                    Picker("模式", selection: $modeRaw) {
                        ForEach(ReadMode.allCases) { m in
                            Text(m.label).tag(m.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                Section("阅读方向（仅左右翻页生效）") {
                    Picker("方向", selection: $dirRaw) {
                        ForEach(ReadDirection.allCases) { d in
                            Text(d.label).tag(d.rawValue)
                        }
                    }
                }
                Section("页面间距") {
                    HStack {
                        Slider(value: $gap, in: 0...16, step: 2)
                        Text("\(Int(gap))").font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                            .frame(width: 26)
                    }
                }
                Section {
                    Toggle("点按隐藏工具栏", isOn: $tapHide)
                }
            }
            .navigationTitle("阅读设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

// MARK: - 缩放层（双指缩放 + 双击放大，UIView 包装避免与翻页手势冲突）

final class ZoomScrollView: UIScrollView, UIScrollViewDelegate {
    private let iv = UIImageView()

    init(image: UIImage) {
        super.init(frame: .zero)
        backgroundColor = .black
        minimumZoomScale = 1
        maximumZoomScale = 4
        bouncesZoom = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        delegate = self
        iv.image = image
        iv.contentMode = .scaleAspectFit
        iv.isUserInteractionEnabled = true
        addSubview(iv)
        let dbl = UITapGestureRecognizer(target: self, action: #selector(onDoubleTap(_:)))
        dbl.numberOfTapsRequired = 2
        addGestureRecognizer(dbl)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let img = iv.image, bounds.width > 1, bounds.height > 1 else { return }
        // 仅在未放大时按 aspectFit 布局，避免缩放过程被打断
        guard zoomScale <= 1.001 else { return }
        let scale = min(bounds.width / img.size.width, bounds.height / img.size.height)
        let w = img.size.width * scale
        let h = img.size.height * scale
        iv.frame = CGRect(x: 0, y: 0, width: w, height: h)
        contentSize = CGSize(width: w, height: h)
        let ox = max(0, (bounds.width - w) / 2)
        let oy = max(0, (bounds.height - h) / 2)
        iv.center = CGPoint(x: ox + w / 2, y: oy + h / 2)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { iv }

    @objc private func onDoubleTap(_ g: UITapGestureRecognizer) {
        if zoomScale > 1.05 {
            setZoomScale(1, animated: true)
        } else {
            let p = g.location(in: iv)
            let w = bounds.width / 2.4
            let h = bounds.height / 2.4
            zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
        }
    }
}

struct ZoomableImage: UIViewRepresentable {
    let image: UIImage
    func makeUIView(context: Context) -> ZoomScrollView { ZoomScrollView(image: image) }
    func updateUIView(_ uiView: ZoomScrollView, context: Context) {}
}

/// 双击某页后进入的全屏缩放层：双指缩放 / 双击放大 / 单击关闭
struct ZoomLayer: View {
    let url: String
    var onClose: () -> Void
    @State private var img: UIImage?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let img = img {
                ZoomableImage(image: img).ignoresSafeArea()
            } else {
                ProgressView().tint(.white).scaleEffect(1.3)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onClose() }
        .task {
            if let cached = ImageCache.shared.object(forKey: url as NSString) {
                img = cached
                return
            }
            let r = await withCheckedContinuation { (c: CheckedContinuation<(UIImage?, String), Never>) in
                ImagePipeline.shared.load(url, reader: true) { i, e in c.resume(returning: (i, e)) }
            }
            if let i = r.0 { img = i }
        }
    }
}

// MARK: - 阅读器 v2（支持连续竖滑 / 左右翻页 + 页码进度 + 工具栏自动隐藏 + 双击缩放）

struct ReaderView: View {
    @ObservedObject var app: AppState
    let slug: String
    let source: String
    @State var section: Int
    @State var slot: Int

    @AppStorage("rd.mode") private var modeRaw = ReadMode.scroll.rawValue
    @AppStorage("rd.dir") private var dirRaw = ReadDirection.ltr.rawValue
    @AppStorage("rd.gap") private var gap: Double = 0
    @AppStorage("rd.taphide") private var tapHide = true

    @State private var content: ChapterContent?
    @State private var errMsg = ""
    @State private var showDrawer = false
    @State private var showSettings = false
    @State private var detail: Detail?
    @State private var page = 0
    @State private var showControls = true
    @State private var zoomURL: String?
    @State private var scrollProxy: ScrollViewProxy?
    @State private var jumping = false

    private var chapterKey: String { "\(source)|\(slug)|\(section)|\(slot)" }
    private var images: [String] { content?.images ?? [] }
    private var mode: ReadMode { ReadMode(rawValue: modeRaw) ?? .scroll }
    private var dir: ReadDirection { ReadDirection(rawValue: dirRaw) ?? .ltr }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let c = content {
                if c.decoy {
                    decoyView
                } else if c.images.isEmpty {
                    errorText("本话没有取到图片（上游限制或章节异常）")
                } else {
                    readerBody
                }
            } else if !errMsg.isEmpty {
                errorText(errMsg)
            } else {
                ProgressView().tint(.white).scaleEffect(1.3)
            }
        }
        .overlay(alignment: .top) {
            if showControls { topBar.transition(.move(edge: .top).combined(with: .opacity)) }
        }
        .overlay(alignment: .bottom) {
            if showControls { bottomBar.transition(.move(edge: .bottom).combined(with: .opacity)) }
        }
        .overlay {
            if let u = zoomURL {
                ZoomLayer(url: u, onClose: { zoomURL = nil })
            }
        }
        .sheet(isPresented: $showDrawer) { chapterDrawer }
        .sheet(isPresented: $showSettings) { ReaderSettingsSheet() }
        .task(id: chapterKey) { await loadChapter() }
        .task {
            if detail == nil {
                detail = try? await SourceCenter.shared.current.detail(slug: slug)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: showControls)
        .onChange(of: modeRaw) { _ in page = 0 }
    }

    // MARK: 阅读主体

    @ViewBuilder
    private var readerBody: some View {
        if mode == .paged {
            pagedReader
        } else {
            scrollReader
        }
    }

    /// 左右翻页：TabView 分页 + layoutDirection 翻转实现从右往左读
    private var pagedReader: some View {
        TabView(selection: $page) {
            ForEach(Array(images.enumerated()), id: \.offset) { idx, u in
                ZStack {
                    Color.black
                    RemoteImage(url: u, reader: true)
                        .padding(gap)
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { zoomURL = u }
                .onTapGesture(count: 1) { toggleControls() }
                .tag(idx)
            }
        }
        .tabViewStyle(PageTabViewStyle(indexDisplayMode: .never))
        .environment(\.layoutDirection, dir == .rtl ? .rightToLeft : .leftToRight)
        .ignoresSafeArea()
    }

    /// 连续竖滑：保留原有按序加载，额外支持页码联动与双击缩放
    private var scrollReader: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: gap) {
                        ForEach(Array(images.enumerated()), id: \.offset) { idx, u in
                            RemoteImage(url: u, reader: true)
                                .frame(width: geo.size.width)
                                .id(idx)
                                .onAppear {
                                    if !jumping && page != idx { page = idx }
                                }
                                .onTapGesture(count: 2) { zoomURL = u }
                                .onTapGesture(count: 1) { toggleControls() }
                        }
                        Text("已到本话末尾")
                            .font(.caption).foregroundColor(.white.opacity(0.45))
                            .padding(.vertical, 26)
                    }
                }
                .onAppear { scrollProxy = proxy }
            }
        }
        .ignoresSafeArea()
    }

    private var decoyView: some View {
        VStack(spacing: 10) {
            Image(systemName: "lock.shield").font(.largeTitle)
            Text("本话网页端暂未开放（上游限制）\n可看前一话")
                .font(.footnote).multilineTextAlignment(.center)
        }.foregroundColor(.white)
    }

    private func errorText(_ s: String) -> some View {
        Text(s).foregroundColor(.white).font(.footnote)
            .multilineTextAlignment(.center).padding(24)
    }

    // MARK: 工具栏

    private var topBar: some View {
        HStack(spacing: 12) {
            Button { app.closeReader() } label: {
                Image(systemName: "chevron.left").font(.title3)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(detail?.title ?? "")
                    .font(.caption2).foregroundColor(.white.opacity(0.6)).lineLimit(1)
                Text(content?.title.isEmpty == false ? content!.title : "…")
                    .font(.subheadline.bold()).lineLimit(1)
            }
            Spacer()
            Button { showSettings = true } label: {
                Image(systemName: "textformat.size").font(.body)
            }
        }
        .foregroundColor(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            if images.count > 1 {
                HStack(spacing: 10) {
                    Text("\(min(page + 1, images.count))")
                        .font(.caption2.monospacedDigit())
                    Slider(value: Binding(get: { Double(page) },
                                          set: { jump(to: Int($0.rounded())) }),
                           in: 0...Double(max(1, images.count - 1)))
                    Text("\(images.count)")
                        .font(.caption2.monospacedDigit())
                }
                .foregroundColor(.white)
                .padding(.horizontal, 18)
            }
            HStack {
                Button { step(-1) } label: { Text("上一话").font(.subheadline) }
                    .buttonStyle(.bordered)
                Spacer()
                Button { showDrawer = true } label: {
                    Label("目录", systemImage: "list.bullet").font(.subheadline)
                }
                .buttonStyle(.bordered)
                Spacer()
                Button { step(1) } label: { Text("下一话").font(.subheadline) }
                    .buttonStyle(.bordered)
            }
            .padding(.horizontal, 16)
        }
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    private var chapterDrawer: some View {
        NavigationView {
            List {
                if let d = detail {
                    ForEach(Array(d.chapters.enumerated()), id: \.element.id) { idx, ch in
                        Button {
                            showDrawer = false
                            section = ch.section
                            slot = ch.slot
                            page = 0
                        } label: {
                            HStack(spacing: 8) {
                                if Store.isChapterRead(ch, slug: slug, source: source) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.caption).foregroundColor(.green)
                                }
                                Text(ch.title).font(.subheadline).lineLimit(1)
                                Spacer()
                                if ch.section == section && ch.slot == slot {
                                    Text("在读").font(.caption2).foregroundColor(.orange)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { showDrawer = false }
                }
            }
        }
    }

    // MARK: 交互

    private func toggleControls() {
        guard tapHide else { return }
        showControls.toggle()
    }

    private func jump(to idx: Int) {
        guard !images.isEmpty else { return }
        let t = max(0, min(images.count - 1, idx))
        page = t
        jumping = true
        if mode == .scroll {
            scrollProxy?.scrollTo(t, anchor: .top)
        }
        // 让 onAppear 的页码回写稍后再恢复，避免拖动时被覆盖
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { jumping = false }
    }

    // MARK: 加载

    private func loadChapter(refresh: Bool = false) async {
        content = nil
        errMsg = ""
        page = 0
        do {
            if detail == nil {
                detail = try? await SourceCenter.shared.current.detail(slug: slug)
            }
            let cid = detail?.chapters.first { $0.section == section && $0.slot == slot }?.cid ?? slug
            let c = refresh
                ? try await SourceCenter.shared.current.chapterRefresh(slug: slug, cid: cid, section: section, slot: slot)
                : try await SourceCenter.shared.current.chapter(slug: slug, cid: cid, section: section, slot: slot)

            // 长话拆节合并：同一话标题在目录里连续多条（包子 section 0/1/2…），
            // 自动把后续同名分页的图片接在本话后面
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
                Store.markChapterRead(slug: slug, source: source, section: section, slot: slot)
                Prefetcher.prefetch(merged.images, from: 0, limit: 10)
            }
            // 404 自动重载：签名图 URL 过期（如极速每日零点到期）会整话 404
            if !refresh {
                ImagePipeline.resetReader404()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if !Task.isCancelled, content != nil, ImagePipeline.reader404Count >= 3 {
                    await loadChapter(refresh: true)
                }
            }
        } catch let e as SourceErr {
            if e == .challenge {
                errMsg = "上游拦截，自动重连中…"
                await SourceCenter.shared.rechallenge()
                if SourceCenter.shared.current.isBooted {
                    errMsg = ""
                    let cid = detail?.chapters.first { $0.section == section && $0.slot == slot }?.cid ?? slug
                    if let c = try? await SourceCenter.shared.current.chapter(
                        slug: slug, cid: cid, section: section, slot: slot) {
                        content = c
                        if !c.decoy {
                            Store.markRead(slug: slug, title: detail?.title ?? slug,
                                           cover: detail?.cover ?? "", source: source,
                                           section: section, slot: slot, chapterTitle: c.title)
                            Store.markChapterRead(slug: slug, source: source, section: section, slot: slot)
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
