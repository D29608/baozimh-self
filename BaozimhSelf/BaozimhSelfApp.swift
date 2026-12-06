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
    case boot
    case home
    case comic(String)
}

final class AppState: ObservableObject {
    @Published var screen: Screen = .home
    @Published var readerSlug: String?
    @Published var readerSection: Int = 0
    @Published var readerSlot: Int = 0

    func openComic(_ slug: String) {
        screen = .comic(slug)
    }

    func goHome() {
        screen = .home
    }

    func openReader(slug: String, section: Int, slot: Int) {
        readerSlug = slug
        readerSection = section
        readerSlot = slot
    }

    func closeReader() {
        readerSlug = nil
    }
}

struct RootView: View {
    @StateObject private var app = AppState()
    @StateObject private var source = BZSource.shared

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            if !source.booted {
                BootView(source: source, onRetry: {
                    Task { await source.boot() }
                })
            } else {
                switch app.screen {
                case .boot, .home:
                    HomeView(app: app)
                case .comic(let slug):
                    ComicDetailView(app: app, slug: slug)
                }
                if let slug = app.readerSlug {
                    ReaderView(app: app, slug: slug, section: app.readerSection, slot: app.readerSlot)
                        .transition(.opacity)
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: app.readerSlug)
        .task {
            await source.boot()
        }
    }
}

// MARK: - 启动过挑战页

struct BootView: View {
    @ObservedObject var source: BZSource
    var onRetry: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            ProgressView()
                .scaleEffect(1.4)
            Text("包子阅读")
                .font(.title2.bold())
            Text(source.bootMsg)
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 30)
            if source.bootMsg.contains("失败") {
                Button("重试", action: onRetry)
                    .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
