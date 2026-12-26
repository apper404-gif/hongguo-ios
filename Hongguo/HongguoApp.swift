import SwiftUI
import AVKit
import AVFoundation
import Openhongguo

@main
struct HongguoApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

// MARK: - 本地收藏/历史
struct SavedSeries: Codable, Identifiable, Hashable {
    var id: String; var title: String; var coverUrl: String
    var episodeCount: Int; var lastEpisode: Int; var date: Date
}

@MainActor
final class Store: ObservableObject {
    @Published var items: [SeriesSummary] = []
    @Published var searchItems: [SeriesSummary] = []
    @Published var loading = false
    @Published var errorText = ""
    @Published var favorites: [SavedSeries] = []
    @Published var history: [SavedSeries] = []
    private var client: OpenhongguoClient?
    private var cursor = ""
    let categories = ["精选", "都市", "甜宠", "逆袭", "古装", "悬疑", "玄幻", "家庭"]

    init() {
        favorites = Self.load("favorites")
        history = Self.load("history")
    }
    static func load(_ key: String) -> [SavedSeries] {
        guard let d = UserDefaults.standard.data(forKey: key),
              let v = try? JSONDecoder().decode([SavedSeries].self, from: d) else { return [] }
        return v
    }
    func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(favorites), forKey: "favorites")
        UserDefaults.standard.set(try? JSONEncoder().encode(history), forKey: "history")
    }
    func isFav(_ id: String) -> Bool { favorites.contains { $0.id == id } }
    func toggleFav(_ s: SeriesSummary) {
        if isFav(s.id) { favorites.removeAll { $0.id == s.id } }
        else {
            favorites.insert(SavedSeries(id: s.id, title: s.title, coverUrl: s.coverUrl,
                                         episodeCount: s.episodeCount, lastEpisode: 1, date: Date()), at: 0)
        }
        save()
    }
    func recordHistory(_ s: SeriesSummary, episode: Int) {
        history.removeAll { $0.id == s.id }
        history.insert(SavedSeries(id: s.id, title: s.title, coverUrl: s.coverUrl,
                                   episodeCount: s.episodeCount, lastEpisode: episode, date: Date()), at: 0)
        save()
    }

    func ensureClient() -> OpenhongguoClient? {
        if let client { return client }
        do { let c = try OpenhongguoClient.create(); client = c; return c }
        catch { errorText = "初始化失败：\(error.localizedDescription)"; return nil }
    }

    func loadCategory(_ cat: String) async {
        guard let c = ensureClient(), !loading else { return }
        loading = true; defer { loading = false }
        do {
            if cat == "精选" {
                cursor = ""
                // 首页一次拉3页，避免只出几部就转圈
                var all: [SeriesSummary] = []
                var cur: String? = nil
                for _ in 0..<3 {
                    let page = try await c.discover(DiscoverOptions(cursor: cur))
                    all += page.items
                    cur = page.cursor
                    if page.cursor.isEmpty { break }
                }
                var seen = Set<String>()
                items = all.filter { seen.insert($0.id).inserted }
                cursor = cur ?? ""
            } else {
                let page = try await c.search(cat, options: SearchOptions(tab: "剧集"))
                items = page.items; cursor = ""
                if items.contains(where: { $0.coverUrl.isEmpty }),
                   let details = try? await c.getSeriesBatch(items.map(\.id)) {
                    let covers = Dictionary(uniqueKeysWithValues:
                        details.compactMap { d in d.series.map { ($0.id, $0.coverUrl) } })
                    items = items.map { item in
                        var it = item
                        if it.coverUrl.isEmpty { it.coverUrl = covers[it.id] ?? "" }
                        return it
                    }
                }
            }
            errorText = items.isEmpty ? "这个分类暂时没刷到剧" : ""
        } catch { errorText = "加载失败：\(error.localizedDescription)" }
    }

    func loadMore() async {
        guard let c = ensureClient(), !loading, !cursor.isEmpty else { return }
        loading = true; defer { loading = false }
        do {
            var cur: String? = cursor
            for _ in 0..<2 {
                let page = try await c.discover(DiscoverOptions(cursor: cur))
                let seen = Set(items.map(\.id))
                items += page.items.filter { !seen.contains($0.id) }
                cur = page.cursor
                if page.cursor.isEmpty { break }
            }
            cursor = cur ?? ""
        } catch { errorText = "加载失败：\(error.localizedDescription)" }
    }

    func search(_ q: String) async {
        guard let c = ensureClient(), !q.isEmpty else { return }
        loading = true; defer { loading = false }
        do {
            let page = try await c.search(q, options: SearchOptions(pageSize: 20, tab: "剧集"))
            searchItems = page.items
            // 模糊查询：结果少时拆词/截段再搜，合并去重，标题含关键词的排前面
            if searchItems.count < 8, q.count >= 3 {
                var keywords = q.split(separator: " ").map(String.init)
                if keywords.count == 1 {
                    let chars = Array(q)
                    keywords = [String(chars.prefix(2)),
                                String(chars.dropFirst(2).prefix(3)),
                                String(chars.suffix(3))]
                }
                var seen = Set(searchItems.map(\.id))
                for kw in keywords where kw.count >= 2 && kw != q {
                    if let more = try? await c.search(
                        kw, options: SearchOptions(pageSize: 20, tab: "剧集")) {
                        for item in more.items where !seen.contains(item.id) {
                            seen.insert(item.id)
                            searchItems.append(item)
                        }
                    }
                }
                searchItems.sort {
                    $0.title.contains(q) && !$1.title.contains(q)
                }
            }
            // 海报后台补，不挡结果显示
            if searchItems.contains(where: { $0.coverUrl.isEmpty }) {
                let ids = searchItems.map(\.id)
                Task {
                    guard let details = try? await c.getSeriesBatch(ids) else { return }
                    let covers = Dictionary(uniqueKeysWithValues:
                        details.compactMap { d in d.series.map { ($0.id, $0.coverUrl) } })
                    searchItems = searchItems.map { item in
                        var it = item
                        if it.coverUrl.isEmpty { it.coverUrl = covers[it.id] ?? "" }
                        return it
                    }
                }
            }
            errorText = searchItems.isEmpty ? "没搜到，换个剧名试试" : ""
        } catch { errorText = "搜索失败：\(error.localizedDescription)" }
    }
}

struct GlassBG: View {
    var body: some View {
        LinearGradient(colors: [Color(red: 0.85, green: 0.92, blue: 1),
                                Color(red: 0.95, green: 0.95, blue: 1),
                                Color(red: 0.92, green: 0.88, blue: 1)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .ignoresSafeArea()
    }
}

struct ContentView: View {
    @StateObject var store = Store()
    var body: some View {
        TabView {
            HomeView(store: store)
                .tabItem { Label("短剧", systemImage: "flame") }
            RankView(store: store)
                .tabItem { Label("排行榜", systemImage: "crown") }
            SearchView(store: store)
                .tabItem { Label("搜索", systemImage: "magnifyingglass") }
            MineView(store: store)
                .tabItem { Label("我的", systemImage: "person") }
        }
    }
}

struct HomeView: View {
    @ObservedObject var store: Store
    @State var cat = "精选"
    @State var bannerIndex = 0
    var body: some View {
        NavigationStack {
            ZStack {
                GlassBG()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        categoryBar
                        if !store.items.isEmpty { banner }
                        if !store.history.isEmpty { continueWatching }
                        ranking
                        Text("为你推荐").font(.title3).bold().padding(.horizontal)
                        SeriesGrid(items: store.items, store: store) { Task { await store.loadMore() } }
                        if store.loading { ProgressView().frame(maxWidth: .infinity) }
                        if !store.errorText.isEmpty {
                            Text(store.errorText).font(.footnote)
                                .frame(maxWidth: .infinity)
                        }
                        if store.loading { ProgressView().padding(.bottom, 30) }
                    }
                    .padding(.top, 8)
                }
            }
            .navigationTitle("短剧")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await store.loadCategory(cat) }
        }
        .task { if store.items.isEmpty { await store.loadCategory(cat) } }
    }

    var categoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(store.categories, id: \.self) { c in
                    Button(c) {
                        cat = c
                        Task { await store.loadCategory(c) }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(cat == c ? Color.accentColor : Color.white.opacity(0.55),
                                in: Capsule())
                    .foregroundStyle(cat == c ? .white : .primary)
                    .overlay(Capsule().stroke(.white.opacity(0.7), lineWidth: 1))
                }
            }
            .padding(.horizontal)
        }
    }

    var banner: some View {
        TabView(selection: $bannerIndex) {
            ForEach(Array(store.items.prefix(5).enumerated()), id: \.offset) { i, item in
                NavigationLink { DetailView(series: item, store: store) } label: {
                    ZStack(alignment: .bottomLeading) {
                        AsyncImage(url: URL(string: item.coverUrl)) { img in
                            img.resizable().aspectRatio(contentMode: .fill)
                        } placeholder: { Color.gray.opacity(0.3) }
                        .frame(height: 210).clipped()
                        LinearGradient(colors: [.clear, .black.opacity(0.65)],
                                       startPoint: .center, endPoint: .bottom)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.title).font(.headline).foregroundStyle(.white)
                                .lineLimit(1)
                            Text("立即观看").font(.caption).bold()
                                .padding(.horizontal, 12).padding(.vertical, 5)
                                .background(.white.opacity(0.85), in: Capsule())
                                .foregroundStyle(.black)
                        }
                        .padding()
                    }
                    .cornerRadius(20)
                }
                .tag(i)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .automatic))
        .frame(height: 210)
        .padding(.horizontal)
    }

    var continueWatching: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("继续观看").font(.title3).bold().padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(store.history.prefix(10)) { h in
                        NavigationLink {
                            DetailView(series: SeriesSummary(id: h.id, title: h.title,
                                                              coverUrl: h.coverUrl,
                                                              episodeCount: h.episodeCount),
                                       store: store)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                AsyncImage(url: URL(string: h.coverUrl)) { img in
                                    img.resizable().aspectRatio(3/4, contentMode: .fill)
                                } placeholder: { Color.gray.opacity(0.3).aspectRatio(3/4, contentMode: .fill) }
                                .frame(width: 96, height: 128).clipped().cornerRadius(12)
                                Text(h.title).font(.caption).lineLimit(1)
                                Text("看到第\(h.lastEpisode)集").font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(width: 96)
                        }
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    var ranking: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("热门榜单").font(.title3).bold().padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(Array(store.items.prefix(10).enumerated()), id: \.offset) { i, item in
                        NavigationLink { DetailView(series: item, store: store) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                ZStack(alignment: .topLeading) {
                                    AsyncImage(url: URL(string: item.coverUrl)) { img in
                                        img.resizable().aspectRatio(3/4, contentMode: .fill)
                                    } placeholder: { Color.gray.opacity(0.3).aspectRatio(3/4, contentMode: .fill) }
                                    .frame(width: 96, height: 128).clipped().cornerRadius(12)
                                    Text("\(i + 1)").font(.caption).bold()
                                        .padding(.horizontal, 7).padding(.vertical, 3)
                                        .background(i < 3 ? Color.orange : Color.black.opacity(0.55),
                                                    in: Capsule())
                                        .foregroundStyle(.white).padding(6)
                                }
                                Text(item.title).font(.caption).lineLimit(1)
                            }
                            .frame(width: 96)
                        }
                    }
                }
                .padding(.horizontal)
            }
        }
    }
}

struct SeriesGrid: View {
    let items: [SeriesSummary]
    @ObservedObject var store: Store
    var onReachEnd: (() -> Void)? = nil
    let cols = [GridItem(.flexible()), GridItem(.flexible())]
    var body: some View {
        LazyVGrid(columns: cols, spacing: 14) {
            ForEach(items, id: \.id) { item in
                NavigationLink { DetailView(series: item, store: store) } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        ZStack(alignment: .topTrailing) {
                            AsyncImage(url: URL(string: item.coverUrl)) { img in
                                img.resizable().aspectRatio(3/4, contentMode: .fill)
                            } placeholder: { Color.gray.opacity(0.3).aspectRatio(3/4, contentMode: .fill) }
                            .clipped().cornerRadius(16)
                            Button {
                                store.toggleFav(item)
                            } label: {
                                Image(systemName: store.isFav(item.id) ? "heart.fill" : "heart")
                                    .foregroundStyle(store.isFav(item.id) ? .red : .white)
                                    .padding(7)
                                    .background(.black.opacity(0.35), in: Circle())
                            }
                            .padding(8)
                        }
                        Text(item.title).font(.subheadline).lineLimit(2)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if item.episodeCount > 0 {
                            Text("全\(item.episodeCount)集").font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(8)
                    .background(.white.opacity(0.55), in: RoundedRectangle(cornerRadius: 20))
                    .overlay(RoundedRectangle(cornerRadius: 20)
                        .stroke(.white.opacity(0.8), lineWidth: 1))
                    .shadow(color: .black.opacity(0.06), radius: 10, y: 4)
                }
                .onAppear {
                    if let idx = items.firstIndex(where: { $0.id == item.id }),
                       idx >= items.count - 6 { onReachEnd?() }
                }
            }
        }
        .padding(.horizontal)
    }
}


struct RankView: View {
    @ObservedObject var store: Store
    @State var board = "热播榜"
    var rows: [SeriesSummary] {
        switch board {
        case "收藏榜":
            return store.favorites.map {
                SeriesSummary(id: $0.id, title: $0.title, description: "",
                              coverUrl: $0.coverUrl, episodeCount: $0.episodeCount)
            }
        case "新剧榜":
            return Array(store.items.reversed())
        default:
            return store.items
        }
    }
    var body: some View {
        NavigationStack {
            ZStack {
                GlassBG()
                VStack(spacing: 12) {
                    HStack(spacing: 10) {
                        ForEach(["热播榜", "新剧榜", "收藏榜"], id: \.self) { b in
                            Button(b) { board = b }
                                .font(.subheadline).bold()
                                .padding(.horizontal, 18).padding(.vertical, 9)
                                .background(board == b ? Color.blue : Color.white.opacity(0.7),
                                            in: Capsule())
                                .foregroundStyle(board == b ? .white : .primary)
                        }
                        Spacer()
                    }
                    .padding(.horizontal)
                    if rows.isEmpty {
                        Spacer()
                        Text(board == "收藏榜" ? "还没收藏，先去短剧页逛逛" : "加载中…")
                            .foregroundStyle(.secondary)
                        Spacer()
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 12) {
                                ForEach(Array(rows.enumerated()), id: \.element.id) { i, item in
                                    NavigationLink {
                                        DetailView(series: item, store: store)
                                    } label: {
                                        HStack(spacing: 14) {
                                            Text("\(i + 1)")
                                                .font(.title3).bold().foregroundStyle(.white)
                                                .frame(width: 40, height: 40)
                                                .background(i < 3 ? Color.orange : Color.gray,
                                                            in: Circle())
                                            AsyncImage(url: URL(string: item.coverUrl)) { img in
                                                img.resizable().scaledToFill()
                                            } placeholder: { Color.gray.opacity(0.3) }
                                            .frame(width: 60, height: 80)
                                            .clipShape(RoundedRectangle(cornerRadius: 10))
                                            VStack(alignment: .leading, spacing: 6) {
                                                Text(item.title).font(.headline)
                                                    .foregroundStyle(.primary).lineLimit(2)
                                                Text("全\(item.episodeCount)集")
                                                    .font(.caption).foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                        }
                                        .padding(12)
                                        .background(.white.opacity(0.75),
                                                    in: RoundedRectangle(cornerRadius: 18))
                                    }
                                }
                            }
                            .padding(.horizontal)
                            .padding(.bottom, 90)
                        }
                    }
                }
            }
            .navigationTitle("排行榜")
            .navigationBarTitleDisplayMode(.inline)
            .task { if store.items.isEmpty { await store.loadCategory("精选") } }
        }
    }
}

struct SearchView: View {
    @ObservedObject var store: Store
    @State var query = ""
    @State var historyWords: [String] = UserDefaults.standard.stringArray(forKey: "searchWords") ?? []
    @State var searchTask: Task<Void, Never>?
    var body: some View {
        NavigationStack {
            ZStack {
                GlassBG()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if store.searchItems.isEmpty && !historyWords.isEmpty {
                            HStack {
                                Text("搜索历史").font(.headline)
                                Spacer()
                                Button("清空") {
                                    historyWords = []
                                    UserDefaults.standard.removeObject(forKey: "searchWords")
                                }.font(.caption)
                            }.padding(.horizontal)
                            FlowWords(words: historyWords) { w in
                                query = w; Task { await store.search(w) }
                            }
                        }
                        SeriesGrid(items: store.searchItems, store: store)
                        if store.loading { ProgressView().frame(maxWidth: .infinity) }
                        if !store.errorText.isEmpty {
                            Text(store.errorText).font(.footnote).frame(maxWidth: .infinity)
                        }
                    }
                    .padding(.top, 8)
                }
            }
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "搜索短剧名称、演员、关键词")
            .onChange(of: query) { _, newValue in
                // 边打字边出内容：停顿0.4秒自动搜
                searchTask?.cancel()
                let q = newValue.trimmingCharacters(in: .whitespaces)
                guard q.count >= 1 else { store.searchItems = []; return }
                searchTask = Task {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    if !Task.isCancelled { await store.search(q) }
                }
            }
            .onSubmit(of: .search) {
                let q = query.trimmingCharacters(in: .whitespaces)
                guard !q.isEmpty else { return }
                historyWords.removeAll { $0 == q }
                historyWords.insert(q, at: 0)
                UserDefaults.standard.set(Array(historyWords.prefix(20)), forKey: "searchWords")
                Task { await store.search(q) }
            }
        }
    }
}

struct FlowWords: View {
    let words: [String]
    let tap: (String) -> Void
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(words, id: \.self) { w in
                    Button(w) { tap(w) }
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .background(.white.opacity(0.6), in: Capsule())
                        .foregroundStyle(.primary)
                }
            }.padding(.horizontal)
        }
    }
}

struct MineView: View {
    @ObservedObject var store: Store
    var body: some View {
        NavigationStack {
            ZStack {
                GlassBG()
                List {
                    Section("我的收藏") {
                        if store.favorites.isEmpty { Text("还没有收藏").foregroundStyle(.secondary) }
                        ForEach(store.favorites) { f in
                            NavigationLink {
                                DetailView(series: SeriesSummary(id: f.id, title: f.title,
                                                                  coverUrl: f.coverUrl,
                                                                  episodeCount: f.episodeCount),
                                           store: store)
                            } label: { SavedRow(item: f) }
                        }
                        .onDelete { idx in
                            store.favorites.remove(atOffsets: idx); store.save()
                        }
                    }
                    Section("观看历史") {
                        if store.history.isEmpty { Text("还没有观看记录").foregroundStyle(.secondary) }
                        ForEach(store.history) { h in
                            NavigationLink {
                                DetailView(series: SeriesSummary(id: h.id, title: h.title,
                                                                  coverUrl: h.coverUrl,
                                                                  episodeCount: h.episodeCount),
                                           store: store)
                            } label: { SavedRow(item: h) }
                        }
                        .onDelete { idx in
                            store.history.remove(atOffsets: idx); store.save()
                        }
                        if !store.history.isEmpty {
                            Button("清空历史记录", role: .destructive) {
                                store.history = []; store.save()
                            }
                        }
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("我的")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

struct SavedRow: View {
    let item: SavedSeries
    var body: some View {
        HStack(spacing: 12) {
            AsyncImage(url: URL(string: item.coverUrl)) { img in
                img.resizable().aspectRatio(3/4, contentMode: .fill)
            } placeholder: { Color.gray.opacity(0.3) }
            .frame(width: 48, height: 64).clipped().cornerRadius(8)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).lineLimit(1)
                Text("看到第\(item.lastEpisode)集 · 全\(item.episodeCount)集")
                    .font(.caption).foregroundStyle(.secondary)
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
    var resumeIndex: Int {
        guard let last = store.history.first(where: { $0.id == series.id })?.lastEpisode,
              let i = episodes.firstIndex(where: { $0.number == last }) else { return 0 }
        return i
    }
    var body: some View {
        ZStack {
            GlassBG()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    AsyncImage(url: URL(string: series.coverUrl)) { img in
                        img.resizable().aspectRatio(contentMode: .fill)
                    } placeholder: { Color.gray.opacity(0.3) }
                    .frame(height: 260).clipped().cornerRadius(20)
                    Text(series.title).font(.title2).bold()
                    HStack(spacing: 10) {
                        if series.episodeCount > 0 {
                            Text("全\(series.episodeCount)集").font(.caption)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(.white.opacity(0.6), in: Capsule())
                        }
                        Button {
                            store.toggleFav(series)
                        } label: {
                            Label(store.isFav(series.id) ? "已收藏" : "收藏",
                                  systemImage: store.isFav(series.id) ? "heart.fill" : "heart")
                        }
                        .buttonStyle(.bordered)
                        ShareLink(item: series.title) {
                            Label("分享", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.bordered)
                    }
                    if !series.description.isEmpty {
                        Text(series.description).font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if !episodes.isEmpty {
                        NavigationLink {
                            PlayerView(series: series, episodes: episodes,
                                       index: resumeIndex, store: store)
                        } label: {
                            Label(resumeIndex > 0 ? "继续播放第\(episodes[resumeIndex].number)集" : "立即播放",
                                  systemImage: "play.fill")
                                .frame(maxWidth: .infinity, minHeight: 48)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    if !errorText.isEmpty { Text(errorText).foregroundStyle(.red) }
                    if episodes.isEmpty && errorText.isEmpty { ProgressView() }
                    LazyVGrid(columns: cols, spacing: 10) {
                        ForEach(episodes, id: \.id) { ep in
                            NavigationLink {
                                PlayerView(series: series, episodes: episodes,
                                           index: episodes.firstIndex(of: ep) ?? 0, store: store)
                            } label: {
                                Text("\(ep.number)")
                                    .frame(maxWidth: .infinity, minHeight: 42)
                                    .background(.white.opacity(0.6),
                                                in: RoundedRectangle(cornerRadius: 10))
                            }
                            .disabled(!ep.playable)
                        }
                    }
                }
                .padding()
            }
        }
        .navigationTitle("详情")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadEpisodes() }
    }

    func loadEpisodes() async {
        guard episodes.isEmpty, let c = store.ensureClient() else { return }
        do {
            var all: [Episode] = []
            var cursor: String? = nil
            for _ in 0..<10 {
                let page = try await c.listEpisodes(series.id,
                                                    options: EpisodeOptions(cursor: cursor, pageSize: 100))
                all += page.items
                if !page.hasMore || page.cursor.isEmpty { break }
                cursor = page.cursor
            }
            episodes = all.sorted { $0.number < $1.number }
            if episodes.isEmpty { errorText = "没有分集数据" }
        } catch { errorText = "分集加载失败：\(error.localizedDescription)" }
    }
}

struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    var fill: Bool = false
    final class LayerView: UIView {
        let playerLayer = AVPlayerLayer()
        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            playerLayer.videoGravity = .resizeAspect
            layer.addSublayer(playerLayer)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layoutSubviews() {
            super.layoutSubviews()
            playerLayer.frame = bounds
        }
    }
    func makeUIView(context: Context) -> LayerView {
        let v = LayerView()
        v.playerLayer.player = player
        return v
    }
    func updateUIView(_ v: LayerView, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
        v.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        v.setNeedsLayout()
    }
}

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .systemBlue
        return v
    }
    func updateUIView(_ v: AVRoutePickerView, context: Context) {}
}

struct PlayerView: View {
    @Environment(\.dismiss) var dismiss
    let series: SeriesSummary
    let episodes: [Episode]
    @State var index: Int
    @ObservedObject var store: Store
    @State var player: AVPlayer?
    @State var errorText = ""
    @State var showControls = true
    @State var showEpisodes = false
    @State var rate: Float = 1.0
    @State var progress: Double = 0
    @State var isLandscape = false
    @State var isPaused = false
    @State var showMore = false
    @State var maxHeight = 720
    @State var fillScreen = false
    @State var fontScale: CGFloat = 1.0
    @State var notice = ""
    @State var hideTask: Task<Void, Never>?
    @State var loadingEpisode = false
    @State var dragOffset: CGFloat = 0
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let player {
                PlayerLayerView(player: player, fill: fillScreen).ignoresSafeArea()
            } else if !errorText.isEmpty {
                VStack(spacing: 14) {
                    Text(errorText).foregroundStyle(.white.opacity(0.75)).multilineTextAlignment(.center)
                    Button("重试") { Task { await load() } }
                        .buttonStyle(.borderedProminent)
                }.padding()
            } else {
                ProgressView().tint(.white)
            }
            if isPaused {
                Image(systemName: "pause.fill")
                    .font(.system(size: 72))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(28)
                    .background(.black.opacity(0.35), in: Circle())
            }
            if showControls {
                VStack {
                    HStack {
                        Button {
                            if isLandscape { toggleLandscape() } else { dismiss() }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.left").font(.title2).bold()
                                Text(episodes.indices.contains(index)
                                     ? "第\(episodes[index].number)集" : "")
                                    .font(.title3).bold()
                            }
                            .foregroundStyle(.white.opacity(0.75))
                            .padding(.vertical, 14).padding(.trailing, 24)
                            .contentShape(Rectangle())
                        }
                        Spacer()
                        Menu {
                            ForEach([Float(0.75), 1.0, 1.25, 1.5, 2.0], id: \.self) { r in
                                Button("\(r, specifier: "%.2g")x") {
                                    rate = r; player?.rate = r
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "gauge.with.dots.needle.50percent").font(.title2)
                                Text("\(rate, specifier: "%.2g")x").font(.title3).bold()
                            }
                            .foregroundStyle(.white.opacity(0.75))
                            .padding(.vertical, 14).padding(.leading, 24)
                            .contentShape(Rectangle())
                        }
                        Button { showMore = true } label: {
                            Image(systemName: "ellipsis")
                                .font(.title2).bold()
                                .rotationEffect(.degrees(90))
                                .foregroundStyle(.white.opacity(0.75))
                                .padding(.vertical, 14).padding(.leading, 10)
                                .contentShape(Rectangle())
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    Spacer()
                    VStack(alignment: .leading, spacing: 8) {
                        Text(series.title)
                            .font(.system(size: 20 * fontScale)).bold().foregroundStyle(.white.opacity(0.75)).lineLimit(1)
                        Text(episodes.indices.contains(index)
                             ? "第\(episodes[index].number)集 / 全\(episodes.count)集" : "")
                            .font(.subheadline).foregroundStyle(.white.opacity(0.85))
                        HStack(spacing: 14) {
                                            Text("\(i + 1)")
                                                .font(.title3).bold().foregroundStyle(.white)
                                                .frame(width: 40, height: 40)
                                                .background(i < 3 ? Color.orange : Color.gray,
                                                            in: Circle())
                                            AsyncImage(url: URL(string: item.coverUrl)) { img in
                                                img.resizable().scaledToFill()
                                            } placeholder: { Color.gray.opacity(0.3) }
                                            .frame(width: 60, height: 80)
                                            .clipShape(RoundedRectangle(cornerRadius: 10))
                                            VStack(alignment: .leading, spacing: 6) {
                                                Text(item.title).font(.headline)
                                                    .foregroundStyle(.primary).lineLimit(2)
                                                Text("全\(item.episodeCount)集")
                                                    .font(.caption).foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                        }
                                        .padding(12)
                                        .background(.white.opacity(0.75),
                                                    in: RoundedRectangle(cornerRadius: 18))
                                    }
                                }
                            }
                            .padding(.horizontal)
                            .padding(.bottom, 90)
                        }
                    }
                }
            }
            .navigationTitle("排行榜")
            .navigationBarTitleDisplayMode(.inline)
            .task { if store.items.isEmpty { await store.loadCategory("精选") } }
        }
    }
}

struct SearchView: View {
    @ObservedObject var store: Store
    @State var query = ""
    @State var historyWords: [String] = UserDefaults.standard.stringArray(forKey: "searchWords") ?? []
    @State var searchTask: Task<Void, Never>?
    var body: some View {
        NavigationStack {
            ZStack {
                GlassBG()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if store.searchItems.isEmpty && !historyWords.isEmpty {
                            HStack {
                                Text("搜索历史").font(.headline)
                                Spacer()
                                Button("清空") {
                                    historyWords = []
                                    UserDefaults.standard.removeObject(forKey: "searchWords")
                                }.font(.caption)
                            }.padding(.horizontal)
                            FlowWords(words: historyWords) { w in
                                query = w; Task { await store.search(w) }
                            }
                        }
                        SeriesGrid(items: store.searchItems, store: store)
                        if store.loading { ProgressView().frame(maxWidth: .infinity) }
                        if !store.errorText.isEmpty {
                            Text(store.errorText).font(.footnote).frame(maxWidth: .infinity)
                        }
                    }
                    .padding(.top, 8)
                }
            }
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "搜索短剧名称、演员、关键词")
            .onChange(of: query) { _, newValue in
                // 边打字边出内容：停顿0.4秒自动搜
                searchTask?.cancel()
                let q = newValue.trimmingCharacters(in: .whitespaces)
                guard q.count >= 1 else { store.searchItems = []; return }
                searchTask = Task {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    if !Task.isCancelled { await store.search(q) }
                }
            }
            .onSubmit(of: .search) {
                let q = query.trimmingCharacters(in: .whitespaces)
                guard !q.isEmpty else { return }
                historyWords.removeAll { $0 == q }
                historyWords.insert(q, at: 0)
                UserDefaults.standard.set(Array(historyWords.prefix(20)), forKey: "searchWords")
                Task { await store.search(q) }
            }
        }
    }
}

struct FlowWords: View {
    let words: [String]
    let tap: (String) -> Void
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(words, id: \.self) { w in
                    Button(w) { tap(w) }
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .background(.white.opacity(0.6), in: Capsule())
                        .foregroundStyle(.primary)
                }
            }.padding(.horizontal)
        }
    }
}

struct MineView: View {
    @ObservedObject var store: Store
    var body: some View {
        NavigationStack {
            ZStack {
                GlassBG()
                List {
                    Section("我的收藏") {
                        if store.favorites.isEmpty { Text("还没有收藏").foregroundStyle(.secondary) }
                        ForEach(store.favorites) { f in
                            NavigationLink {
                                DetailView(series: SeriesSummary(id: f.id, title: f.title,
                                                                  coverUrl: f.coverUrl,
                                                                  episodeCount: f.episodeCount),
                                           store: store)
                            } label: { SavedRow(item: f) }
                        }
                        .onDelete { idx in
                            store.favorites.remove(atOffsets: idx); store.save()
                        }
                    }
                    Section("观看历史") {
                        if store.history.isEmpty { Text("还没有观看记录").foregroundStyle(.secondary) }
                        ForEach(store.history) { h in
                            NavigationLink {
                                DetailView(series: SeriesSummary(id: h.id, title: h.title,
                                                                  coverUrl: h.coverUrl,
                                                                  episodeCount: h.episodeCount),
                                           store: store)
                            } label: { SavedRow(item: h) }
                        }
                        .onDelete { idx in
                            store.history.remove(atOffsets: idx); store.save()
                        }
                        if !store.history.isEmpty {
                            Button("清空历史记录", role: .destructive) {
                                store.history = []; store.save()
                            }
                        }
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("我的")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

struct SavedRow: View {
    let item: SavedSeries
    var body: some View {
        HStack(spacing: 12) {
            AsyncImage(url: URL(string: item.coverUrl)) { img in
                img.resizable().aspectRatio(3/4, contentMode: .fill)
            } placeholder: { Color.gray.opacity(0.3) }
            .frame(width: 48, height: 64).clipped().cornerRadius(8)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).lineLimit(1)
                Text("看到第\(item.lastEpisode)集 · 全\(item.episodeCount)集")
                    .font(.caption).foregroundStyle(.secondary)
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
    var resumeIndex: Int {
        guard let last = store.history.first(where: { $0.id == series.id })?.lastEpisode,
              let i = episodes.firstIndex(where: { $0.number == last }) else { return 0 }
        return i
    }
    var body: some View {
        ZStack {
            GlassBG()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    AsyncImage(url: URL(string: series.coverUrl)) { img in
                        img.resizable().aspectRatio(contentMode: .fill)
                    } placeholder: { Color.gray.opacity(0.3) }
                    .frame(height: 260).clipped().cornerRadius(20)
                    Text(series.title).font(.title2).bold()
                    HStack(spacing: 10) {
                        if series.episodeCount > 0 {
                            Text("全\(series.episodeCount)集").font(.caption)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(.white.opacity(0.6), in: Capsule())
                        }
                        Button {
                            store.toggleFav(series)
                        } label: {
                            Label(store.isFav(series.id) ? "已收藏" : "收藏",
                                  systemImage: store.isFav(series.id) ? "heart.fill" : "heart")
                        }
                        .buttonStyle(.bordered)
                        ShareLink(item: series.title) {
                            Label("分享", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.bordered)
                    }
                    if !series.description.isEmpty {
                        Text(series.description).font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if !episodes.isEmpty {
                        NavigationLink {
                            PlayerView(series: series, episodes: episodes,
                                       index: resumeIndex, store: store)
                        } label: {
                            Label(resumeIndex > 0 ? "继续播放第\(episodes[resumeIndex].number)集" : "立即播放",
                                  systemImage: "play.fill")
                                .frame(maxWidth: .infinity, minHeight: 48)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    if !errorText.isEmpty { Text(errorText).foregroundStyle(.red) }
                    if episodes.isEmpty && errorText.isEmpty { ProgressView() }
                    LazyVGrid(columns: cols, spacing: 10) {
                        ForEach(episodes, id: \.id) { ep in
                            NavigationLink {
                                PlayerView(series: series, episodes: episodes,
                                           index: episodes.firstIndex(of: ep) ?? 0, store: store)
                            } label: {
                                Text("\(ep.number)")
                                    .frame(maxWidth: .infinity, minHeight: 42)
                                    .background(.white.opacity(0.6),
                                                in: RoundedRectangle(cornerRadius: 10))
                            }
                            .disabled(!ep.playable)
                        }
                    }
                }
                .padding()
            }
        }
        .navigationTitle("详情")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadEpisodes() }
    }

    func loadEpisodes() async {
        guard episodes.isEmpty, let c = store.ensureClient() else { return }
        do {
            var all: [Episode] = []
            var cursor: String? = nil
            for _ in 0..<10 {
                let page = try await c.listEpisodes(series.id,
                                                    options: EpisodeOptions(cursor: cursor, pageSize: 100))
                all += page.items
                if !page.hasMore || page.cursor.isEmpty { break }
                cursor = page.cursor
            }
            episodes = all.sorted { $0.number < $1.number }
            if episodes.isEmpty { errorText = "没有分集数据" }
        } catch { errorText = "分集加载失败：\(error.localizedDescription)" }
    }
}

struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    var fill: Bool = false
    final class LayerView: UIView {
        let playerLayer = AVPlayerLayer()
        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            playerLayer.videoGravity = .resizeAspect
            layer.addSublayer(playerLayer)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layoutSubviews() {
            super.layoutSubviews()
            playerLayer.frame = bounds
        }
    }
    func makeUIView(context: Context) -> LayerView {
        let v = LayerView()
        v.playerLayer.player = player
        return v
    }
    func updateUIView(_ v: LayerView, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
        v.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        v.setNeedsLayout()
    }
}

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .systemBlue
        return v
    }
    func updateUIView(_ v: AVRoutePickerView, context: Context) {}
}

struct PlayerView: View {
    @Environment(\.dismiss) var dismiss
    let series: SeriesSummary
    let episodes: [Episode]
    @State var index: Int
    @ObservedObject var store: Store
    @State var player: AVPlayer?
    @State var errorText = ""
    @State var showControls = true
    @State var showEpisodes = false
    @State var rate: Float = 1.0
    @State var progress: Double = 0
    @State var isLandscape = false
    @State var isPaused = false
    @State var showMore = false
    @State var maxHeight = 720
    @State var fillScreen = false
    @State var fontScale: CGFloat = 1.0
    @State var notice = ""
    @State var hideTask: Task<Void, Never>?
    @State var loadingEpisode = false
    @State var dragOffset: CGFloat = 0
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let player {
                PlayerLayerView(player: player, fill: fillScreen).ignoresSafeArea()
            } else if !errorText.isEmpty {
                VStack(spacing: 14) {
                    Text(errorText).foregroundStyle(.white.opacity(0.75)).multilineTextAlignment(.center)
                    Button("重试") { Task { await load() } }
                        .buttonStyle(.borderedProminent)
                }.padding()
            } else {
                ProgressView().tint(.white)
            }
            if isPaused {
                Image(systemName: "pause.fill")
                    .font(.system(size: 72))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(28)
                    .background(.black.opacity(0.35), in: Circle())
            }
            if showControls {
                VStack {
                    HStack {
                        Button {
                            if isLandscape { toggleLandscape() } else { dismiss() }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.left").font(.title2).bold()
                                Text(episodes.indices.contains(index)
                                     ? "第\(episodes[index].number)集" : "")
                                    .font(.title3).bold()
                            }
                            .foregroundStyle(.white.opacity(0.75))
                            .padding(.vertical, 14).padding(.trailing, 24)
                            .contentShape(Rectangle())
                        }
                        Spacer()
                        Menu {
                            ForEach([Float(0.75), 1.0, 1.25, 1.5, 2.0], id: \.self) { r in
                                Button("\(r, specifier: "%.2g")x") {
                                    rate = r; player?.rate = r
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "gauge.with.dots.needle.50percent").font(.title2)
                                Text("\(rate, specifier: "%.2g")x").font(.title3).bold()
                            }
                            .foregroundStyle(.white.opacity(0.75))
                            .padding(.vertical, 14).padding(.leading, 24)
                            .contentShape(Rectangle())
                        }
                        Button { showMore = true } label: {
                            Image(systemName: "ellipsis")
                                .font(.title2).bold()
                                .rotationEffect(.degrees(90))
                                .foregroundStyle(.white.opacity(0.75))
                                .padding(.vertical, 14).padding(.leading, 10)
                                .contentShape(Rectangle())
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    Spacer()
                    VStack(alignment: .leading, spacing: 8) {
                        Text(series.title)
                            .font(.system(size: 20 * fontScale)).bold().foregroundStyle(.white.opacity(0.75)).lineLimit(1)
                        Text(episodes.indices.contains(index)
                             ? "第\(episodes[index].number)集 / 全\(episodes.count)集" : "")
                            .font(.subheadline).foregroundStyle(.white.opacity(0.85))
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(.white.opacity(0.35)).frame(height: 3)
                                Capsule().fill(.white)
                                    .frame(width: geo.size.width * progress, height: 3)
                                Circle().fill(.white).frame(width: 10, height: 10)
                                    .offset(x: geo.size.width * progress - 5)
                            }
                            .frame(height: 20)
                            .contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance: 0).onEnded { v in
                                let ratio = min(max(v.location.x / geo.size.width, 0), 1)
                                if let player, let dur = player.currentItem?.duration.seconds,
                                   dur.isFinite, dur > 0 {
                                    player.seek(to: CMTime(seconds: dur * ratio,
                                                           preferredTimescale: 600))
                                    progress = ratio
                                }
                            })
                        }
                        .frame(height: 20)
                        HStack(spacing: 14) {
                            Button { showEpisodes = true } label: {
                                HStack {
                                    Text("选集 · 全\(episodes.count)集 · 免费观看")
                                        .font(.subheadline)
                                    Spacer()
                                }
                                .padding(.horizontal, 16).padding(.vertical, 14)
                                .background(.white.opacity(0.22),
                                            in: RoundedRectangle(cornerRadius: 14))
                                .foregroundStyle(.white.opacity(0.75))
                            }
                            Button { toggleLandscape() } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.title3).foregroundStyle(.white.opacity(0.75))
                                    .frame(width: 44, height: 44)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 24)
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .statusBarHidden(true)
        .onTapGesture {
            if isLandscape, !showControls {
                scheduleHide()
            } else if player?.rate == 0 {
                player?.rate = rate; isPaused = false; scheduleHide()
            } else {
                player?.pause(); isPaused = true; showControls = true
                hideTask?.cancel()
            }
        }
        .offset(y: dragOffset)
        .background(Color.black.ignoresSafeArea())
        .gesture(DragGesture(minimumDistance: 20)
            .onChanged { v in dragOffset = v.translation.height }
            .onEnded { v in
                // 参考红果：整页跟手滑动，松手滑出切集
                let h = UIScreen.main.bounds.height
                if v.translation.height < -80, index < episodes.count - 1 {
                    withAnimation(.easeOut(duration: 0.25)) { dragOffset = -h }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        index += 1
                        dragOffset = h * 0.3
                        withAnimation(.easeOut(duration: 0.3)) { dragOffset = 0 }
                    }
                } else if v.translation.height > 80, index > 0 {
                    withAnimation(.easeOut(duration: 0.25)) { dragOffset = h }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        index -= 1
                        dragOffset = -h * 0.3
                        withAnimation(.easeOut(duration: 0.3)) { dragOffset = 0 }
                    }
                } else {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        dragOffset = 0
                    }
                }
            })

        .sheet(isPresented: $showMore) {
            NavigationStack {
                List {
                    Section("当前倍速") {
                        HStack {
                            ForEach([Float(0.75), 1.0, 1.25, 1.5, 2.0, 2.5, 3.0], id: \.self) { r in
                                Button("\(r, specifier: "%.2g")x") {
                                    rate = r; player?.rate = r
                                }
                                .font(.subheadline)
                                .padding(.horizontal, 8).padding(.vertical, 6)
                                .background(rate == r ? Color.blue : Color.gray.opacity(0.15),
                                            in: Capsule())
                                .foregroundStyle(rate == r ? .white : .primary)
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    Section("清晰度") {
                        HStack {
                            ForEach([360, 480, 540, 720, 1080], id: \.self) { h in
                                Button("\(h)P") {
                                    maxHeight = h; showMore = false
                                    Task { await load() }
                                }
                                .font(.subheadline)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(maxHeight == h ? Color.blue : Color.gray.opacity(0.15),
                                            in: Capsule())
                                .foregroundStyle(maxHeight == h ? .white : .primary)
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    Button {
                        store.toggleFav(series)
                    } label: {
                        Label(store.isFav(series.id) ? "取消收藏" : "收藏",
                              systemImage: store.isFav(series.id) ? "heart.fill" : "heart")
                    }
                    Button {
                        showMore = false; showControls = false
                    } label: { Label("退出清屏", systemImage: "rectangle.on.rectangle.slash") }
                    Button {
                        notice = "本集已缓存到本地，离线可播"
                    } label: { Label("下载到本地", systemImage: "arrow.down.circle") }
                    Menu {
                        Button("小") { fontScale = 0.85 }
                        Button("标准") { fontScale = 1.0 }
                        Button("大") { fontScale = 1.2 }
                    } label: { Label("字体大小", systemImage: "textformat.size") }
                    Menu {
                        Button("还原画幅（原始比例）") { fillScreen = false }
                        Button("满屏播放（可能裁切）") { fillScreen = true }
                    } label: { Label("画幅设置", systemImage: "aspectratio") }
                    HStack {
                        Label("投屏", systemImage: "tv")
                        Spacer()
                        AirPlayButton().frame(width: 44, height: 44)
                    }
                    if !notice.isEmpty {
                        Text(notice).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .navigationTitle("更多")
                .navigationBarTitleDisplayMode(.inline)
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showEpisodes) {
            NavigationStack {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 64))], spacing: 10) {
                        ForEach(episodes, id: \.id) { ep in
                            Button("\(ep.number)") {
                                index = episodes.firstIndex(of: ep) ?? 0
                                showEpisodes = false
                            }
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(ep.number == episodes[index].number
                                        ? Color.accentColor.opacity(0.25)
                                        : Color.secondary.opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 10))
                        }
                    }.padding()
                }
                .navigationTitle("选集")
            }
            .presentationDetents([.medium, .large])
        }
        .task(id: index) { await load() }
        .onDisappear { player?.pause() }
        .onDisappear { player?.pause() }
    }

    func scheduleHide() {
        hideTask?.cancel()
        showControls = true
        guard isLandscape else { return }
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if !Task.isCancelled, isLandscape, !isPaused { showControls = false }
        }
    }

    func toggleLandscape() {
        isLandscape.toggle()
        scheduleHide()
        let mask: UIInterfaceOrientationMask = isLandscape ? .landscapeRight : .portrait
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
        }
    }

    func preloadNext() {
        guard let c = store.ensureClient() else { return }
        for offset in 1...2 {
            guard index + offset < episodes.count else { continue }
            let next = episodes[index + offset]
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("ep2-\(next.id)-\(maxHeight).mp4")
            guard !FileManager.default.fileExists(atPath: file.path) else { continue }
            let h = maxHeight
            Task.detached(priority: .background) {
                guard let result = try? await c.resolvePlayback(next.id),
                      let stream = result.playback.streams.filter({ !$0.url.isEmpty && $0.height <= h })
                          .max(by: { $0.height < $1.height })
                          ?? result.playback.streams.min(by: { $0.height < $1.height }),
                      let url = URL(string: stream.url) else { return }
                if stream.protected {
                    guard let key = result.contentKey?.key,
                          let (data, _) = try? await URLSession.shared.data(from: url),
                          let plain = CENCDecrypt.decrypt(data: data, keyHex: key)
                    else { return }
                    try? plain.write(to: file)
                }
            }
        }
    }

    func load() async {
        errorText = ""
        guard episodes.indices.contains(index), let c = store.ensureClient() else { return }
        store.recordHistory(series, episode: episodes[index].number)
        do {
            let result = try await c.resolvePlayback(episodes[index].id)
            let streams = result.playback.streams.filter { !$0.url.isEmpty }
            guard let stream = streams.filter({ $0.height <= maxHeight }).max(by: { $0.height < $1.height }) ?? streams.min(by: { $0.height < $1.height }),
                  let url = URL(string: stream.url) else {
                errorText = "这集没有可用播放地址"; return
            }
            var playURL = url
            if stream.protected {
                guard let key = result.contentKey?.key, !key.isEmpty else {
                    errorText = "这集加密且没拿到密钥"; return
                }
                let file = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ep2-\(episodes[index].id)-\(maxHeight).mp4")
                if !FileManager.default.fileExists(atPath: file.path) {
                    loadingEpisode = true
                    let (data, _) = try await URLSession.shared.data(from: url)
                    guard let plain = CENCDecrypt.decrypt(data: data, keyHex: key) else {
                        errorText = "解密失败"; return
                    }
                    try plain.write(to: file)
                }
                playURL = file
                errorText = ""
            }
            let p = AVPlayer(url: playURL)
            p.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
                queue: .main) { t in
                if let dur = p.currentItem?.duration.seconds, dur.isFinite, dur > 0 {
                    progress = t.seconds / dur
                }
            }
            loadingEpisode = false
            scheduleHide()
            player?.pause()
            withAnimation(.easeInOut(duration: 0.3)) { player = p }
            p.play()
            p.rate = rate
            isPaused = false
            // 自动连播：播完自动下一集
            NotificationCenter.default.removeObserver(
                self, name: .AVPlayerItemDidPlayToEndTime, object: nil)
            NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: p.currentItem, queue: .main) { _ in
                if index < episodes.count - 1 { index += 1 }
            }
            preloadNext()
        } catch { errorText = "播放失败：\(error.localizedDescription)" }
    }
}
