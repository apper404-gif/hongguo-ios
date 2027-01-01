import SwiftUI
import AVKit
import AVFoundation
import Openhongguo

@main
struct HongguoApp: App {
    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
    }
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
    @Published var newItems: [SeriesSummary] = []
    @Published var searchItems: [SeriesSummary] = []
    @Published var guesses: [HotItem] = []
    @Published var hotBoards: [HotBoard] = []
    @Published var suggestions: [Suggestion] = []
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
        if let d = UserDefaults.standard.data(forKey: "homeItems"),
           let v = try? JSONDecoder().decode([SeriesSummary].self, from: d) { items = v }
        if let d = UserDefaults.standard.data(forKey: "homeNewItems"),
           let v = try? JSONDecoder().decode([SeriesSummary].self, from: d) { newItems = v }
        // 封面图大缓存，二次打开封面秒出
        URLCache.shared = URLCache(memoryCapacity: 64 << 20, diskCapacity: 512 << 20)
    }
    func saveHomeCache() {
        if !items.isEmpty {
            UserDefaults.standard.set(try? JSONEncoder().encode(Array(items.prefix(60))), forKey: "homeItems")
        }
        if !newItems.isEmpty {
            UserDefaults.standard.set(try? JSONEncoder().encode(Array(newItems.prefix(30))), forKey: "homeNewItems")
        }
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

    func loadSearchHome() async {
        guard let c = ensureClient(), hotBoards.isEmpty else { return }
        if let hot = try? await c.hotSearch() {
            guesses = hot.guesses
            hotBoards = hot.boards
        }
    }
    func loadSuggestions(_ prefix: String) async {
        guard let c = ensureClient(), !prefix.isEmpty else { suggestions = []; return }
        suggestions = (try? await c.suggest(prefix)) ?? []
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
            if cat == "精选" { saveHomeCache() }
            errorText = items.isEmpty ? "这个分类暂时没刷到剧" : ""
        } catch { errorText = "加载失败：\(error.localizedDescription)" }
    }

    // 今日上新：走上新日历接口，今天刚更新的剧搜索索引还没收录时靠它。
    // 不按 online 过滤（字段不可靠会把整页滤空），今天为空就退到昨天。
    func loadNewReleases() async {
        guard let c = ensureClient() else { return }
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd"
        for dayOffset in [0, -1] {
            let date = fmt.string(from: Calendar.current.date(
                byAdding: .day, value: dayOffset, to: Date()) ?? Date())
            var all: [SeriesSummary] = []
            var cursor: String? = nil
            for _ in 0..<3 {
                guard let page = try? await c.newReleases(
                    NewReleaseQuery(date: date, cursor: cursor))
                else { break }
                all += page.items.map {
                    SeriesSummary(id: $0.seriesId, title: $0.title,
                                  description: $0.description, coverUrl: $0.coverUrl,
                                  episodeCount: $0.episodeCount)
                }
                if !page.hasMore || page.cursor.isEmpty { break }
                cursor = page.cursor
            }
            var seen = Set<String>()
            let deduped = all.filter { seen.insert($0.id).inserted }
            if !deduped.isEmpty { newItems = deduped; saveHomeCache(); return }
        }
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
            // 今天刚更新的剧常只在综合结果里、或排在第二页，一并合并
            var seenIds = Set(searchItems.map(\.id))
            if let mixed = try? await c.search(q, options: SearchOptions(pageSize: 20)) {
                for item in mixed.items where !seenIds.contains(item.id) {
                    seenIds.insert(item.id); searchItems.append(item)
                }
            }
            if !page.cursor.isEmpty,
               let page2 = try? await c.search(
                   q, options: SearchOptions(cursor: page.cursor, pageSize: 20, tab: "剧集")) {
                for item in page2.items where !seenIds.contains(item.id) {
                    seenIds.insert(item.id); searchItems.append(item)
                }
            }
            searchItems.sort { $0.title == q && $1.title != q }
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
                        if !store.newItems.isEmpty { newReleases }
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
        .task {
            async let category: Void = store.loadCategory(cat)
            async let releases: Void = store.loadNewReleases()
            _ = await (category, releases)
        }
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

    var newReleases: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("今日上新").font(.title3).bold().padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(store.newItems, id: \.id) { item in
                        NavigationLink { DetailView(series: item, store: store) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                AsyncImage(url: URL(string: item.coverUrl)) { img in
                                    img.resizable().aspectRatio(3/4, contentMode: .fill)
                                } placeholder: { Color.gray.opacity(0.3).aspectRatio(3/4, contentMode: .fill) }
                                .frame(width: 96, height: 128).clipped().cornerRadius(12)
                                Text(item.title).font(.caption).lineLimit(1)
                                    .foregroundStyle(.primary)
                                if item.episodeCount > 0 {
                                    Text("全\(item.episodeCount)集")
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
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
    @State var submitted = false
    var body: some View {
        NavigationStack {
            ZStack {
                GlassBG()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if submitted {
                            SeriesGrid(items: store.searchItems, store: store)
                            if store.loading { ProgressView().frame(maxWidth: .infinity) }
                            if !store.errorText.isEmpty {
                                Text(store.errorText).font(.footnote).frame(maxWidth: .infinity)
                            }
                        } else if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                            suggestionList
                        } else {
                            searchHome
                        }
                    }
                    .padding(.top, 8)
                }
            }
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "搜索短剧名称、演员、关键词")
            .task { await store.loadSearchHome() }
            .onChange(of: query) { _, newValue in
                submitted = false
                searchTask?.cancel()
                let q = newValue.trimmingCharacters(in: .whitespaces)
                guard !q.isEmpty else { store.suggestions = []; return }
                searchTask = Task {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    if !Task.isCancelled { await store.loadSuggestions(q) }
                }
            }
            .onSubmit(of: .search) { runSearch(query) }
        }
    }

    func runSearch(_ raw: String) {
        let q = raw.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        query = q
        submitted = true
        historyWords.removeAll { $0 == q }
        historyWords.insert(q, at: 0)
        UserDefaults.standard.set(Array(historyWords.prefix(20)), forKey: "searchWords")
        Task { await store.search(q) }
    }

    // 空状态：搜索历史 + 猜你想搜 + 热搜榜（参考红果搜索页）
    @ViewBuilder var searchHome: some View {
        if !historyWords.isEmpty {
            HStack {
                Text("搜索历史").font(.headline)
                Spacer()
                Button {
                    historyWords = []
                    UserDefaults.standard.removeObject(forKey: "searchWords")
                } label: { Image(systemName: "trash").foregroundStyle(.secondary) }
            }.padding(.horizontal)
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading),
                                GridItem(.flexible(), alignment: .leading)], spacing: 10) {
                ForEach(historyWords.prefix(6), id: \.self) { w in
                    Button(w) { runSearch(w) }
                        .lineLimit(1).foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }.padding(.horizontal)
        }
        if !store.guesses.isEmpty {
            Text("猜你想搜").font(.headline).padding(.horizontal)
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading),
                                GridItem(.flexible(), alignment: .leading)], spacing: 10) {
                ForEach(store.guesses.prefix(4), id: \.title) { g in
                    Button(g.title) { runSearch(g.title) }
                        .lineLimit(1).foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }.padding(.horizontal)
        }
        ForEach(store.hotBoards, id: \.name) { board in
            if !board.items.isEmpty {
                Text(board.name.isEmpty ? "热搜榜" : board.name)
                    .font(.headline).padding(.horizontal)
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()),
                                    GridItem(.flexible())], spacing: 10) {
                    ForEach(board.items.prefix(6), id: \.seriesId) { item in
                        NavigationLink {
                            DetailView(series: SeriesSummary(
                                id: item.seriesId, title: item.title,
                                coverUrl: item.coverUrl,
                                episodeCount: item.episodeCount), store: store)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                ZStack(alignment: .topLeading) {
                                    AsyncImage(url: URL(string: item.coverUrl)) { img in
                                        img.resizable().scaledToFill()
                                    } placeholder: { Color.gray.opacity(0.2) }
                                    .aspectRatio(3/4, contentMode: .fill)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                    Text("\(item.position)")
                                        .font(.caption).bold().foregroundStyle(.white)
                                        .padding(.horizontal, 7).padding(.vertical, 3)
                                        .background(item.position <= 3 ? Color.orange : Color.black.opacity(0.45),
                                                    in: Capsule())
                                        .padding(6)
                                    if !item.tag.isEmpty {
                                        Text(item.tag).font(.caption2).bold()
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(Color.green, in: Capsule())
                                            .frame(maxWidth: .infinity, alignment: .trailing)
                                            .padding(6)
                                    }
                                }
                                Text(item.title).font(.caption).lineLimit(1)
                                    .foregroundStyle(.primary)
                                if !item.searchScore.isEmpty {
                                    Text(item.searchScore).font(.caption2)
                                        .foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                }.padding(.horizontal)
            }
        }
    }

    // 打字联想：关键词橙色高亮，点一条直接搜
    var suggestionList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(store.suggestions, id: \.text) { sug in
                Button { runSearch(sug.text) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary).font(.footnote)
                        Text(highlighted(sug.text, keyword: query))
                            .foregroundStyle(.primary).lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal).padding(.vertical, 11)
                    .contentShape(Rectangle())
                }
                Divider().padding(.leading, 44)
            }
        }
    }

    func highlighted(_ text: String, keyword: String) -> AttributedString {
        var attr = AttributedString(text)
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        if !kw.isEmpty, let range = attr.range(of: kw) {
            attr[range].foregroundColor = .orange
        }
        return attr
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
    @State var authorName = ""
    @State var authorWorks: [SeriesSummary] = []
    @State var seasonList: [Season] = []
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
                    if seasonList.count > 1 {
                        Text("选季").font(.headline)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(seasonList, id: \.seriesId) { season in
                                    if season.seriesId == series.id {
                                        Text("第\(season.index)季 · 当前")
                                            .padding(.horizontal, 14).padding(.vertical, 8)
                                            .background(Color.accentColor, in: Capsule())
                                            .foregroundStyle(.white)
                                    } else {
                                        NavigationLink {
                                            DetailView(series: SeriesSummary(
                                                id: season.seriesId, title: season.title,
                                                coverUrl: season.coverUrl,
                                                episodeCount: season.episodeCount), store: store)
                                        } label: {
                                            Text("第\(season.index)季")
                                                .padding(.horizontal, 14).padding(.vertical, 8)
                                                .background(.white.opacity(0.6), in: Capsule())
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if !authorWorks.isEmpty {
                        Text(authorName.isEmpty ? "作者其他作品" : "\(authorName) 的其他作品")
                            .font(.headline)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(alignment: .top, spacing: 12) {
                                ForEach(authorWorks, id: \.id) { work in
                                    NavigationLink {
                                        DetailView(series: work, store: store)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 6) {
                                            AsyncImage(url: URL(string: work.coverUrl)) { img in
                                                img.resizable().aspectRatio(3/4, contentMode: .fill)
                                            } placeholder: { Color.gray.opacity(0.3) }
                                            .frame(width: 110, height: 147).clipped().cornerRadius(12)
                                            Text(work.title).font(.subheadline).lineLimit(2)
                                                .foregroundStyle(.primary)
                                            if work.episodeCount > 0 {
                                                Text("全\(work.episodeCount)集")
                                                    .font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        .frame(width: 110, alignment: .leading)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding()
            }
        }
        .navigationTitle("详情")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadEpisodes(); await loadExtras() }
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

    // 作者其他作品 + 选季：作者名优先取详情，搜作者名取其作品（排除本剧）
    func loadExtras() async {
        guard let c = store.ensureClient() else { return }
        if let album = try? await c.seasons(series.id), album.seasons.count > 1 {
            seasonList = album.seasons.sorted { $0.index < $1.index }
        }
        var author = series.author
        if author.isEmpty, let detail = try? await c.getSeries(series.id) {
            author = detail.author
            if author.isEmpty {
                author = detail.rows.first { $0.kind == .authorName }?.text ?? ""
            }
        }
        authorName = author
        guard !author.isEmpty,
              let page = try? await c.search(author, options: SearchOptions(pageSize: 20, tab: "剧集"))
        else { return }
        var works = page.items.filter { $0.id != series.id }
        let sameAuthor = works.filter { $0.author == author }
        if !sameAuthor.isEmpty { works = sameAuthor }
        authorWorks = Array(works.prefix(12))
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
    @State var series: SeriesSummary
    @State var episodes: [Episode]
    @State var index: Int
    @State var loadingNextSeason = false
    @State var preparedSeason: (series: SeriesSummary, episodes: [Episode])?
    init(series: SeriesSummary, episodes: [Episode], index: Int, store: Store) {
        _series = State(initialValue: series)
        _episodes = State(initialValue: episodes)
        _index = State(initialValue: index)
        self.store = store
    }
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
                if v.translation.height < -80, index >= episodes.count - 1 {
                    Task { await playNextSeason() }
                } else if v.translation.height < -80, index < episodes.count - 1 {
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
        .task(id: "\(series.id)-\(index)") { await load() }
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
        for offset in 1...3 {
            guard index + offset < episodes.count else { continue }
            let next = episodes[index + offset]
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("ep2-\(next.id)-\(maxHeight).mp4")
            guard !FileManager.default.fileExists(atPath: file.path) else { continue }
            let h = maxHeight
            Task.detached(priority: .userInitiated) {
                guard let result = try? await c.resolvePlayback(next.id),
                      let stream = result.playback.streams.filter({ !$0.url.isEmpty && $0.height <= h })
                          .max(by: { $0.height < $1.height })
                          ?? result.playback.streams.min(by: { $0.height < $1.height }),
                      let url = URL(string: stream.url) else { return }
                guard let (data, _) = try? await URLSession.shared.data(from: url)
                else { return }
                if stream.protected {
                    guard let key = result.contentKey?.key,
                          let plain = CENCDecrypt.decrypt(data: data, keyHex: key)
                    else { return }
                    try? plain.write(to: file, options: .atomic)
                } else {
                    try? data.write(to: file, options: .atomic)
                }
            }
        }
    }

    // 最后一集播放期间提前备好下一季（分集+第1集缓存），播完无感切过去
    func prepareNextSeason() {
        guard preparedSeason == nil, index >= episodes.count - 1,
              let c = store.ensureClient() else { return }
        let currentId = series.id
        let author = series.author
        let h = maxHeight
        Task {
            guard let album = try? await c.seasons(currentId) else { return }
            let seasons = album.seasons.sorted { $0.index < $1.index }
            guard let pos = seasons.firstIndex(where: { $0.seriesId == currentId }),
                  let next = seasons.dropFirst(pos + 1).first(where: { $0.episodeCount > 0 })
            else { return }
            var all: [Episode] = []
            var cursor: String? = nil
            for _ in 0..<10 {
                guard let page = try? await c.listEpisodes(
                    next.seriesId, options: EpisodeOptions(cursor: cursor, pageSize: 100))
                else { break }
                all += page.items
                if !page.hasMore || page.cursor.isEmpty { break }
                cursor = page.cursor
            }
            let eps = all.sorted { $0.number < $1.number }
            guard let first = eps.first else { return }
            preparedSeason = (SeriesSummary(id: next.seriesId, title: next.title,
                                            coverUrl: next.coverUrl,
                                            episodeCount: next.episodeCount, author: author), eps)
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("ep2-\(first.id)-\(h).mp4")
            guard !FileManager.default.fileExists(atPath: file.path),
                  let result = try? await c.resolvePlayback(first.id),
                  let stream = result.playback.streams.filter({ !$0.url.isEmpty && $0.height <= h })
                      .max(by: { $0.height < $1.height })
                      ?? result.playback.streams.min(by: { $0.height < $1.height }),
                  let url = URL(string: stream.url),
                  let (data, _) = try? await URLSession.shared.data(from: url)
            else { return }
            if stream.protected {
                if let key = result.contentKey?.key,
                   let plain = CENCDecrypt.decrypt(data: data, keyHex: key) {
                    try? plain.write(to: file, options: .atomic)
                }
            } else { try? data.write(to: file, options: .atomic) }
        }
    }

    // 本季播完自动连播下一季第1集；没有下一季就停在结尾
    func playNextSeason() async {
        if let prepared = preparedSeason {
            preparedSeason = nil
            series = prepared.series
            episodes = prepared.episodes
            index = 0
            return
        }
        guard !loadingNextSeason, let c = store.ensureClient() else { return }
        loadingNextSeason = true
        defer { loadingNextSeason = false }
        guard let album = try? await c.seasons(series.id) else { return }
        let seasons = album.seasons.sorted { $0.index < $1.index }
        guard let pos = seasons.firstIndex(where: { $0.seriesId == series.id }),
              let next = seasons.dropFirst(pos + 1).first(where: { $0.episodeCount > 0 })
        else { notice = "已经是最后一季了"; return }
        var all: [Episode] = []
        var cursor: String? = nil
        for _ in 0..<10 {
            guard let page = try? await c.listEpisodes(
                next.seriesId, options: EpisodeOptions(cursor: cursor, pageSize: 100))
            else { break }
            all += page.items
            if !page.hasMore || page.cursor.isEmpty { break }
            cursor = page.cursor
        }
        let eps = all.sorted { $0.number < $1.number }
        guard !eps.isEmpty else { notice = "下一季暂无分集"; return }
        series = SeriesSummary(id: next.seriesId, title: next.title,
                               coverUrl: next.coverUrl,
                               episodeCount: next.episodeCount, author: series.author)
        episodes = eps
        index = 0
    }

    func load() async {
        errorText = ""
        guard episodes.indices.contains(index), let c = store.ensureClient() else { return }
        store.recordHistory(series, episode: episodes[index].number)
        let cached = FileManager.default.temporaryDirectory
            .appendingPathComponent("ep2-\(episodes[index].id)-\(maxHeight).mp4")
        let cachedSize = (try? FileManager.default.attributesOfItem(atPath: cached.path)[.size] as? NSNumber)??.intValue ?? 0
        if cachedSize > 100_000 {
            startPlayback(url: cached)
            return
        }
        if cachedSize > 0 { try? FileManager.default.removeItem(at: cached) }
        do {
            let result = try await c.resolvePlayback(episodes[index].id)
            let streams = result.playback.streams.filter { !$0.url.isEmpty }
            guard let stream = streams.filter({ $0.height <= maxHeight }).max(by: { $0.height < $1.height }) ?? streams.min(by: { $0.height < $1.height }),
                  let url = URL(string: stream.url) else {
                errorText = "这集没有可用播放地址"; return
            }
            // 整集下到本地再播，并留作缓存，后面连播直接命中
            loadingEpisode = true
            let (data, _) = try await URLSession.shared.data(from: url)
            if stream.protected {
                guard let key = result.contentKey?.key, !key.isEmpty,
                      let plain = CENCDecrypt.decrypt(data: data, keyHex: key) else {
                    errorText = "解密失败"; return
                }
                try plain.write(to: cached, options: .atomic)
            } else {
                try data.write(to: cached, options: .atomic)
            }
            errorText = ""
            startPlayback(url: cached)
        } catch { errorText = "播放失败：\(error.localizedDescription)" }
    }

    // 复用同一个播放器换集，无动画无黑屏，播完自动下一集/下一季
    func startPlayback(url: URL) {
        let item = AVPlayerItem(url: url)
        let p: AVPlayer
        if let existing = player {
            existing.replaceCurrentItem(with: item)
            p = existing
        } else {
            p = AVPlayer(playerItem: item)
            player = p
            p.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
                queue: .main) { [weak p] t in
                if let dur = p?.currentItem?.duration.seconds, dur.isFinite, dur > 0 {
                    progress = t.seconds / dur
                }
            }
        }
        loadingEpisode = false
        scheduleHide()
        p.play()
        p.rate = rate
        isPaused = false
        NotificationCenter.default.removeObserver(
            self, name: .AVPlayerItemDidPlayToEndTime, object: nil)
        NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item, queue: .main) { _ in
            if index < episodes.count - 1 { index += 1 }
            else { Task { await playNextSeason() } }
        }
        preloadNext()
        prepareNextSeason()
    }
}
