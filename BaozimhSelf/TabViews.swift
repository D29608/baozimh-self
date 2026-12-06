import SwiftUI

// MARK: - 主骨架：四页签（书架 / 浏览 / 历史 / 设置）
//
// 交互结构参考开源阅读器 Aidoku 的主导航（Library / Browse / History / Settings），
// 用 SwiftUI 重写：详情与阅读器仍以全屏层覆盖，保证沉浸阅读不受页签干扰。

enum AppTab: Int {
    case shelf, browse, history, settings
}

struct MainTabView: View {
    @ObservedObject var app: AppState

    var body: some View {
        TabView(selection: $app.tab) {
            ShelfView(app: app)
                .tabItem { Label("书架", systemImage: "books.vertical") }
                .tag(AppTab.shelf)

            BrowseView(app: app)
                .tabItem { Label("浏览", systemImage: "safari") }
                .tag(AppTab.browse)

            HistoryView(app: app)
                .tabItem { Label("历史", systemImage: "clock.arrow.circlepath") }
                .tag(AppTab.history)

            SettingsView(app: app)
                .tabItem { Label("设置", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
        .accentColor(.orange)
    }
}

// MARK: - 源角标（全局共用）

struct SourceBadge: View {
    let source: String
    var body: some View {
        let name = SourceCenter.shared.all.first { $0.id == source }?.displayName ?? source
        return Text(String(name.prefix(1)))
            .font(.system(size: 10, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Capsule().fill(.black.opacity(0.6)))
            .padding(4)
    }
}

// MARK: - 书架页

struct ShelfView: View {
    @ObservedObject var app: AppState
    @AppStorage("shelf.view") private var shelfView = "grid"
    @AppStorage("shelf.sort") private var shelfSort = "recent"
    @State private var kw = ""
    @State private var tick = 0

    private var items: [ShelfItem] {
        _ = tick   // 依赖已读/删除操作触发刷新
        var s = Store.shelf
        if !kw.isEmpty {
            s = s.filter { $0.title.localizedCaseInsensitiveContains(kw) }
        }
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
        NavigationView {
            Group {
                if items.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "books.vertical")
                            .font(.system(size: 46)).foregroundColor(.secondary)
                        Text(kw.isEmpty ? "书架还是空的" : "没有匹配的书")
                            .font(.headline)
                        if kw.isEmpty {
                            Text("去「浏览」找书，详情页点「加书架」")
                                .font(.footnote).foregroundColor(.secondary)
                            Button("去浏览") { app.tab = .browse }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        if shelfView == "grid" {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 12)],
                                      spacing: 16) {
                                ForEach(items) { it in card(it) }
                            }
                            .padding(14)
                        } else {
                            LazyVStack(spacing: 0) {
                                ForEach(items) { it in row(it) }
                            }
                        }
                    }
                }
            }
            .navigationTitle("书架")
            .navigationBarTitleDisplayMode(.large)
            .searchable(text: $kw, prompt: "搜索书架")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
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
                            Label(shelfView == "grid" ? "列表视图" : "网格视图",
                                  systemImage: shelfView == "grid"
                                    ? "list.bullet" : "square.grid.2x2")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
        .onAppear { tick += 1 }
    }

    private func card(_ it: ShelfItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            RemoteImage(url: it.cover)
                .aspectRatio(285.0 / 375.0, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .topLeading) { SourceBadge(source: it.source) }
            Text(it.title).font(.caption).lineLimit(2)
            if !it.lastTitle.isEmpty {
                Text("读到 \(it.lastTitle)")
                    .font(.system(size: 9)).foregroundColor(.orange.opacity(0.9)).lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { app.openComic(it.slug, source: it.source) }
        .contextMenu {
            Button(role: .destructive) {
                Store.removeFromShelf(slug: it.slug, source: it.source)
                tick += 1
            } label: { Label("移出书架", systemImage: "trash") }
            if !it.lastTitle.isEmpty {
                Button {
                    app.openReader(slug: it.slug, source: it.source,
                                   section: it.lastSection, slot: it.lastSlot)
                } label: { Label("继续阅读", systemImage: "book") }
            }
        }
    }

    private func row(_ it: ShelfItem) -> some View {
        HStack(spacing: 12) {
            RemoteImage(url: it.cover)
                .frame(width: 62, height: 82)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(alignment: .topLeading) { SourceBadge(source: it.source) }
            VStack(alignment: .leading, spacing: 4) {
                Text(it.title).font(.subheadline.bold()).lineLimit(2)
                if !it.lastTitle.isEmpty {
                    Text("读到 \(it.lastTitle)")
                        .font(.caption2).foregroundColor(.orange).lineLimit(1)
                } else {
                    Text("未开始").font(.caption2).foregroundColor(.secondary)
                }
            }
            Spacer()
            Image(systemName: "chevron.right").font(.caption).foregroundColor(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .onTapGesture { app.openComic(it.slug, source: it.source) }
    }
}

// MARK: - 浏览页（换源 / 最新 / 分类 / 单源搜索 / 跨源搜索）

struct BrowseView: View {
    @ObservedObject var app: AppState
    @StateObject private var center = SourceCenter.shared
    @State private var cards: [Card] = []
    @State private var loading = true
    @State private var errMsg = ""
    @State private var kw = ""
    @State private var mode = 0          // 0 = 最新，1 = 分类
    @State private var reloadTick = 0
    @State private var showGlobalSearch = false

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                modeBar
                ScrollView {
                    if loading {
                        ProgressView().padding(50)
                    } else if !errMsg.isEmpty {
                        VStack(spacing: 12) {
                            Text(errMsg).font(.footnote).foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                            Button("重试") { reloadTick += 1 }.buttonStyle(.bordered)
                        }
                        .padding(40)
                    } else if cards.isEmpty {
                        Text("没有内容").font(.footnote).foregroundColor(.secondary).padding(50)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 108), spacing: 12)],
                                  spacing: 16) {
                            ForEach(cards) { c in
                                VStack(alignment: .leading, spacing: 4) {
                                    RemoteImage(url: c.cover)
                                        .aspectRatio(285.0 / 375.0, contentMode: .fit)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                    Text(c.title).font(.caption).lineLimit(2)
                                }
                                .contentShape(Rectangle())
                                .onTapGesture { app.openComic(c.slug, source: c.source) }
                            }
                        }
                        .padding(14)
                    }
                }
                .refreshable { reloadTick += 1 }
            }
            .navigationTitle(center.current.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $kw, prompt: "在本源搜索")
            .onSubmit(of: .search) { reloadTick += 1 }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    sourceMenu
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showGlobalSearch = true } label: {
                        Image(systemName: "globe.asia.australia")
                    }
                }
            }
        }
        .sheet(isPresented: $showGlobalSearch) {
            GlobalSearchView(app: app, center: SourceCenter.shared)
        }
        .task(id: "\(reloadTick)|\(center.currentID)|\(mode)|\(kw)") {
            await load()
        }
    }

    private var sourceMenu: some View {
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
            HStack(spacing: 3) {
                Image(systemName: "square.stack.3d.up")
                Text(center.current.displayName).font(.subheadline.bold())
            }
        }
    }

    private var modeBar: some View {
        HStack(spacing: 8) {
            Button {
                mode = 0; kw = ""; reloadTick += 1
            } label: {
                Text("最新").font(.subheadline.bold())
            }
            .buttonStyle(.bordered)
            .tint(mode == 0 ? .orange : .secondary)

            Button {
                mode = 1; kw = ""; reloadTick += 1
            } label: {
                Text("分类").font(.subheadline.bold())
            }
            .buttonStyle(.bordered)
            .tint(mode == 1 ? .orange : .secondary)

            Spacer()
            Text("\(cards.count) 本").font(.caption2).foregroundColor(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private func load() async {
        loading = true
        errMsg = ""
        do {
            if !kw.isEmpty {
                cards = try await center.current.search(kw)
            } else if mode == 1 {
                cards = try await center.current.classify()
            } else {
                cards = try await center.current.home()
            }
        } catch let e as SourceErr {
            errMsg = friendlyError(e)
        } catch {
            errMsg = "加载失败：\((error as NSError).localizedDescription)"
        }
        loading = false
    }
}

// MARK: - 历史页

struct HistoryView: View {
    @ObservedObject var app: AppState
    @State private var tick = 0

    private var items: [ShelfItem] {
        _ = tick
        return Store.history
    }

    var body: some View {
        NavigationView {
            Group {
                if items.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 44)).foregroundColor(.secondary)
                        Text("还没有阅读记录").font(.headline)
                        Text("读过的漫画会出现在这里").font(.footnote).foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(items) { it in
                            HStack(spacing: 12) {
                                RemoteImage(url: it.cover)
                                    .frame(width: 54, height: 72)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(it.title).font(.subheadline.bold()).lineLimit(1)
                                    if !it.lastTitle.isEmpty {
                                        Text("读到 \(it.lastTitle)")
                                            .font(.caption2).foregroundColor(.orange).lineLimit(1)
                                    }
                                    Text(sourceName(it.source))
                                        .font(.system(size: 9)).foregroundColor(.secondary)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if it.lastSlot > 0 || !it.lastTitle.isEmpty {
                                    app.openReader(slug: it.slug, source: it.source,
                                                   section: it.lastSection, slot: it.lastSlot)
                                } else {
                                    app.openComic(it.slug, source: it.source)
                                }
                            }
                        }
                        .onDelete { idx in
                            for i in idx {
                                let it = items[i]
                                Store.removeHistory(slug: it.slug, source: it.source)
                            }
                            tick += 1
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("历史")
            .toolbar {
                if !items.isEmpty {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button(role: .destructive) {
                            Store.clearHistory()
                            tick += 1
                        } label: { Text("清空") }
                    }
                }
            }
        }
        .onAppear { tick += 1 }
    }

    private func sourceName(_ id: String) -> String {
        SourceCenter.shared.all.first { $0.id == id }?.displayName ?? id
    }
}

// MARK: - 设置页

struct SettingsView: View {
    @ObservedObject var app: AppState
    @StateObject private var center = SourceCenter.shared

    @AppStorage("rd.mode") private var modeRaw = ReadMode.scroll.rawValue
    @AppStorage("rd.dir") private var dirRaw = ReadDirection.ltr.rawValue
    @AppStorage("rd.gap") private var gap: Double = 0
    @AppStorage("rd.taphide") private var tapHide = true

    var body: some View {
        NavigationView {
            Form {
                Section("阅读") {
                    Picker("翻页方式", selection: $modeRaw) {
                        ForEach(ReadMode.allCases) { m in Text(m.label).tag(m.rawValue) }
                    }
                    Picker("阅读方向", selection: $dirRaw) {
                        ForEach(ReadDirection.allCases) { d in Text(d.label).tag(d.rawValue) }
                    }
                    HStack {
                        Text("页面间距")
                        Slider(value: $gap, in: 0...16, step: 2)
                        Text("\(Int(gap))").font(.caption.monospacedDigit())
                            .foregroundColor(.secondary).frame(width: 24)
                    }
                    Toggle("点按隐藏工具栏", isOn: $tapHide)
                }

                Section("漫画源") {
                    ForEach(center.all, id: \.id) { s in
                        Button {
                            Task { await center.switchSource(s.id) }
                        } label: {
                            HStack {
                                Text(s.displayName).foregroundColor(.primary)
                                Spacer()
                                if s.id == center.currentID {
                                    Text(center.booted ? "当前" : "连接中")
                                        .font(.caption).foregroundColor(.orange)
                                    Image(systemName: "checkmark").foregroundColor(.orange)
                                }
                            }
                        }
                    }
                }

                Section("数据") {
                    Button {
                        Store.clearHistory()
                    } label: { Text("清空阅读历史") }
                    Button(role: .destructive) {
                        Store.clearShelf()
                    } label: { Text("清空书架") }
                }

                Section("关于") {
                    HStack {
                        Text("版本")
                        Spacer()
                        Text("1.7.0 (10)").foregroundColor(.secondary)
                    }
                    HStack {
                        Text("漫画源数量")
                        Spacer()
                        Text("\(center.all.count)").foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle("设置")
        }
    }
}
