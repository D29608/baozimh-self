import SwiftUI

@main
struct BaozimhSelfApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
                .preferredColorScheme(.dark)
        }
    }
}

// MARK: - 全局路由（轻量自研，避免 NavigationStack 版本坑）

enum Screen {
    case home
    case comic(String, String)   // slug, source
}

final class AppState: ObservableObject {
    @Published var screen: Screen = .home
    @Published var tab: AppTab = .shelf
    @Published var readerSlug: String?
    @Published var readerSource: String = "baozimh"
    @Published var readerSection: Int = 0
    @Published var readerSlot: Int = 0

    /// 打开详情；跨源时先自动 boot 目标源（期间由启动页接管）
    func openComic(_ slug: String, source: String) {
        Task { @MainActor in
            await SourceCenter.shared.ensure(source)
            screen = .comic(slug, source)
        }
    }

    func goHome() {
        screen = .home
    }

    func openReader(slug: String, source: String, section: Int, slot: Int) {
        Task { @MainActor in
            await SourceCenter.shared.ensure(source)
            readerSlug = slug
            readerSource = source
            readerSection = section
            readerSlot = slot
        }
    }

    func closeReader() {
        readerSlug = nil
    }
}

struct RootView: View {
    @StateObject private var app = AppState()
    @StateObject private var center = SourceCenter.shared

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            if !center.booted {
                BootView(center: center, onRetry: {
                    Task { await center.boot() }
                })
            } else {
                switch app.screen {
                case .home:
                    MainTabView(app: app)
                case .comic(let slug, let source):
                    ComicDetailView(app: app, slug: slug, source: source)
                }
                if let slug = app.readerSlug {
                    ReaderView(app: app, slug: slug, source: app.readerSource,
                               section: app.readerSection, slot: app.readerSlot)
                        .transition(.opacity)
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: app.readerSlug)
        .task {
            await center.boot()
        }
    }
}

// MARK: - 启动过挑战页（含换源入口）

struct BootView: View {
    @ObservedObject var center: SourceCenter
    var onRetry: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            ProgressView()
                .scaleEffect(1.4)
            Text("包子阅读")
                .font(.title2.bold())
            Text(center.bootMsg)
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 30)
            if center.bootMsg.contains("失败") {
                Button("重试", action: onRetry)
                    .buttonStyle(.borderedProminent)
            }
            sourcePicker
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 任何时候都能直接换源（boot 失败时的逃生门）
    private var sourcePicker: some View {
        HStack(spacing: 8) {
            Text("源：").font(.footnote).foregroundColor(.secondary)
            ForEach(center.all, id: \.id) { s in
                Button {
                    Task { await center.switchSource(s.id) }
                } label: {
                    Text(s.displayName)
                        .font(.subheadline.bold())
                }
                .buttonStyle(.bordered)
                .tint(s.id == center.currentID ? .accentColor : .secondary)
            }
        }
    }
}
