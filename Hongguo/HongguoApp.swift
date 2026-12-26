import SwiftUI
import AVKit
import Openhongguo

@main
struct HongguoApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

@MainActor
final class Store: ObservableObject {
    @Published var discoverItems: [SeriesSummary] = []
    @Published var searchItems: [SeriesSummary] = []
    @Published var loading = false
    @Published var errorText = ""
    private var client: OpenhongguoClient?
    private var cursor = ""

    func ensureClient() -> OpenhongguoClient? {
        if let client { return client }
        do {
            let c = try OpenhongguoClient.create()
            client = c
            return c
        } catch {
            errorText = "初始化失败：\(error.localizedDescription)"
            return nil
        }
    }

    func loadDiscover(reset: Bool = false) async {
        guard let c = ensureClient(), !loading else { return }
        loading = true
        defer { loading = false }
        do {
            if reset { cursor = "" }
            let page = try await c.discover(DiscoverOptions(cursor: cursor.isEmpty ? nil : cursor))
            if reset { discoverItems = page.items } else { discoverItems += page.items }
            cursor = page.cursor
            errorText = ""
        } catch {
            errorText = "加载失败：\(error.localizedDescription)"
        }
    }

    func search(_ q: String) async {
        guard let c = ensureClient(), !q.isEmpty else { return }
        loading = true
        defer { loading = false }
        do {
            let page = try await c.search(q, options: SearchOptions(tab: "剧集"))
            searchItems = page.items
            errorText = page.items.isEmpty ? "没搜到，换个剧名试试" : ""
        } catch {
            errorText = "搜索失败：\(error.localizedDescription)"
        }
    }
}

struct ContentView: View {
    @StateObject var store = Store()
    @State var query = ""
    var body: some View {
        TabView {
            NavigationStack {
                SeriesGrid(items: store.discoverItems, store: store)
                    .navigationTitle("红果剧场")
                    .refreshable { await store.loadDiscover(reset: true) }
            }
            .tabItem { Label("发现", systemImage: "flame") }

            NavigationStack {
                SeriesGrid(items: store.searchItems, store: store)
                    .navigationTitle("搜索")
                    .searchable(text: $query, prompt: "输入剧名")
                    .onSubmit(of: .search) { Task { await store.search(query) } }
            }
            .tabItem { Label("搜索", systemImage: "magnifyingglass") }
        }
        .overlay(alignment: .bottom) {
            if store.loading { ProgressView().padding() }
            else if !store.errorText.isEmpty {
                Text(store.errorText).font(.footnote).padding(8)
                    .background(.ultraThinMaterial, in: Capsule()).padding(.bottom, 60)
            }
        }
        .task { if store.discoverItems.isEmpty { await store.loadDiscover(reset: true) } }
    }
}

struct SeriesGrid: View {
    let items: [SeriesSummary]
    @ObservedObject var store: Store
    let cols = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
    var body: some View {
        ScrollView {
            LazyVGrid(columns: cols, spacing: 12) {
                ForEach(items, id: \.id) { item in
                    NavigationLink {
                        DetailView(series: item, store: store)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            AsyncImage(url: URL(string: item.coverUrl)) { img in
                                img.resizable().aspectRatio(3/4, contentMode: .fill)
                            } placeholder: {
                                Color.gray.opacity(0.3).aspectRatio(3/4, contentMode: .fill)
                            }
                            .clipped().cornerRadius(8)
                            Text(item.title).font(.caption).lineLimit(2)
                                .foregroundStyle(.primary)
                            if item.episodeCount > 0 {
                                Text("全\(item.episodeCount)集").font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .padding()
            if !items.isEmpty {
                Button("加载更多") { Task { await store.loadDiscover() } }
                    .padding()
            }
        }
    }
}

struct DetailView: View {
    let series: SeriesSummary
    @ObservedObject var store: Store
    @State var episodes: [Episode] = []
    @State var errorText = ""
    let cols = [GridItem(.adaptive(minimum: 64))]
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(series.title).font(.title3).bold()
                if !series.description.isEmpty {
                    Text(series.description).font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if !errorText.isEmpty { Text(errorText).foregroundStyle(.red) }
                LazyVGrid(columns: cols, spacing: 10) {
                    ForEach(episodes, id: \.id) { ep in
                        NavigationLink {
                            PlayerView(episodes: episodes, index: episodes.firstIndex(of: ep) ?? 0, store: store)
                        } label: {
                            Text("\(ep.number)")
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                        }
                        .disabled(!ep.playable)
                    }
                }
            }
            .padding()
        }
        .navigationTitle("选集")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard let c = store.ensureClient() else { return }
            do {
                var all: [Episode] = []
                var cursor: String? = nil
                for _ in 0..<10 {
                    let page = try await c.listEpisodes(series.id, options: EpisodeOptions(cursor: cursor, pageSize: 100))
                    all += page.items
                    if !page.hasMore || page.cursor.isEmpty { break }
                    cursor = page.cursor
                }
                episodes = all.sorted { $0.number < $1.number }
                if episodes.isEmpty { errorText = "没有分集数据" }
            } catch {
                errorText = "分集加载失败：\(error.localizedDescription)"
            }
        }
    }
}

struct PlayerView: View {
    let episodes: [Episode]
    @State var index: Int
    @ObservedObject var store: Store
    @State var player: AVPlayer?
    @State var errorText = ""
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let player {
                VideoPlayer(player: player).ignoresSafeArea()
            } else if !errorText.isEmpty {
                Text(errorText).foregroundStyle(.white).padding()
            } else {
                ProgressView().tint(.white)
            }
        }
        .navigationTitle(episodes.indices.contains(index) ? "第\(episodes[index].number)集" : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Button("上一集") { if index > 0 { index -= 1 } }
                    .disabled(index <= 0)
                Spacer()
                Button("下一集") { if index < episodes.count - 1 { index += 1 } }
                    .disabled(index >= episodes.count - 1)
            }
        }
        .task(id: index) { await load() }
        .onDisappear { player?.pause() }
    }

    func load() async {
        player?.pause(); player = nil; errorText = ""
        guard episodes.indices.contains(index), let c = store.ensureClient() else { return }
        do {
            let result = try await c.resolvePlayback(episodes[index].id)
            let streams = result.playback.streams.filter { !$0.url.isEmpty }
            guard let stream = streams.max(by: { $0.height < $1.height }),
                  let url = URL(string: stream.url) else {
                errorText = "这集没有可用播放地址"
                return
            }
            if stream.protected {
                errorText = "这集是加密流，当前版本暂不能播"
                return
            }
            let p = AVPlayer(url: url)
            player = p
            p.play()
        } catch {
            errorText = "播放失败：\(error.localizedDescription)"
        }
    }
}
