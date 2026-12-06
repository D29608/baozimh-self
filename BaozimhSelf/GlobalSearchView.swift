import SwiftUI

// MARK: - 跨源搜索（一个关键词并发搜全部已接入源，结果按源分组）
//
// 每个源有自己的书库，单源经常搜不到某本书；这里并发请求所有源，
// 谁有结果就展示谁，并标注来源，点击可直接进详情（自动切到该源）。

struct GlobalSearchView: View {
    @ObservedObject var app: AppState
    @ObservedObject var center: SourceCenter
    @Environment(\.dismiss) private var dismiss

    @State private var kw = ""
    @State private var searching = false
    @State private var groups: [SearchGroup] = []
    @State private var doneCount = 0
    @State private var totalCount = 0

    struct SearchGroup: Identifiable {
        let sourceID: String
        let sourceName: String
        let cards: [Card]
        let error: String
        var id: String { sourceID }
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    TextField("输入书名，搜全部源…", text: $kw)
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.search)
                        .onSubmit { Task { await runSearch() } }
                        .autocapitalization(.none)
                    Button {
                        Task { await runSearch() }
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .disabled(kw.isEmpty || searching)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)

                if searching {
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.8)
                        Text("搜索中 \(doneCount)/\(totalCount)")
                            .font(.caption).foregroundColor(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(groups) { g in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(g.sourceName).font(.headline)
                                    if g.cards.isEmpty {
                                        Text(g.error.isEmpty ? "无结果" : g.error)
                                            .font(.caption2).foregroundColor(.secondary)
                                    } else {
                                        Text("\(g.cards.count) 本")
                                            .font(.caption2).foregroundColor(.secondary)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 14)
                                if !g.cards.isEmpty {
                                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 12)],
                                              spacing: 14) {
                                        ForEach(g.cards) { c in
                                            VStack(alignment: .leading, spacing: 4) {
                                                RemoteImage(url: c.cover)
                                                    .aspectRatio(285.0 / 375.0, contentMode: .fit)
                                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                                Text(c.title).font(.caption2).lineLimit(2)
                                            }
                                            .contentShape(Rectangle())
                                            .onTapGesture {
                                                dismiss()
                                                app.openComic(c.slug, source: c.source)
                                            }
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                }
                            }
                        }
                        if groups.isEmpty && !searching {
                            Text("输入书名后点搜索，会同时查 \(center.all.count) 个源")
                                .font(.footnote).foregroundColor(.secondary)
                                .frame(maxWidth: .infinity).padding(40)
                        }
                    }
                    .padding(.vertical, 8)
                }
            }
            .navigationTitle("跨源搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    @MainActor
    private func runSearch() async {
        let query = kw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        searching = true
        groups = []
        doneCount = 0
        let sources = center.all
        totalCount = sources.count

        await withTaskGroup(of: SearchGroup.self) { group in
            for s in sources {
                group.addTask {
                    do {
                        let cards = try await s.search(query)
                        return SearchGroup(sourceID: s.id, sourceName: s.displayName,
                                           cards: cards, error: "")
                    } catch let e as SourceErr {
                        return SearchGroup(sourceID: s.id, sourceName: s.displayName,
                                           cards: [], error: friendlyError(e))
                    } catch {
                        return SearchGroup(sourceID: s.id, sourceName: s.displayName,
                                           cards: [], error: "搜索失败")
                    }
                }
            }
            for await g in group {
                // 有结果的源排在前面
                if !g.cards.isEmpty {
                    groups.insert(g, at: 0)
                } else {
                    groups.append(g)
                }
                doneCount += 1
            }
        }
        searching = false
    }
}
