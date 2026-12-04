import SwiftUI
import Foundation

// MARK: - Папка идей: GitHub + локальное хранилище

struct RemoteFile: Identifiable, Decodable, Hashable {
    let name: String
    let path: String
    let sha: String
    let type: String
    var id: String { path }
    var title: String { Library.title(fromFileName: name) }
}

enum LibError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

@MainActor
final class Library: ObservableObject {
    struct Config {
        let owner: String
        let repo: String
        let folder: String
        let token: String?
    }

    enum RemoteState { case notDownloaded, downloaded, updated }

    @Published var localTitles: [String] = []
    @Published var remote: [RemoteFile] = []
    @Published var loading = false
    @Published var status: String?

    private let fm = FileManager.default

    private var dir: URL {
        let d = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("scripts", isDirectory: true)
        if !fm.fileExists(atPath: d.path) {
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
        return d
    }

    private var shas: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: "downloadedShas") as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "downloadedShas") }
    }

    nonisolated static func title(fromFileName name: String) -> String {
        for ext in [".txt", ".md"] where name.lowercased().hasSuffix(ext) {
            return String(name.dropLast(ext.count))
        }
        return name
    }

    private func fileURL(_ title: String) -> URL {
        let safe = title.replacingOccurrences(of: "/", with: " ").replacingOccurrences(of: ":", with: " ")
        return dir.appendingPathComponent(safe + ".txt")
    }

    // MARK: Локальные тексты

    func refreshLocal() {
        let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        func date(_ u: URL) -> Date {
            (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        localTitles = files
            .filter { $0.pathExtension == "txt" }
            .sorted { date($0) > date($1) }
            .map { $0.deletingPathExtension().lastPathComponent }
    }

    func read(_ title: String) -> String? {
        try? String(contentsOf: fileURL(title), encoding: .utf8)
    }

    func delete(_ title: String) {
        try? fm.removeItem(at: fileURL(title))
        var s = shas
        s[title] = nil
        shas = s
        refreshLocal()
    }

    func state(of file: RemoteFile) -> RemoteState {
        guard localTitles.contains(file.title) else { return .notDownloaded }
        return shas[file.title] == file.sha ? .downloaded : .updated
    }

    // MARK: GitHub

    private func request(_ path: String, raw: Bool, config: Config) throws -> URLRequest {
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))
        let encoded = path.split(separator: "/")
            .map { String($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }
            .joined(separator: "/")
        let owner = config.owner.trimmingCharacters(in: .whitespaces)
        let repo = config.repo.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: "https://api.github.com/repos/\(owner)/\(repo)/contents/\(encoded)") else {
            throw LibError.message("Неверный адрес репозитория в настройках")
        }
        var r = URLRequest(url: url)
        r.cachePolicy = .reloadIgnoringLocalCacheData
        r.timeoutInterval = 20
        r.setValue(raw ? "application/vnd.github.raw" : "application/vnd.github+json", forHTTPHeaderField: "Accept")
        r.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        if let t = config.token, !t.isEmpty {
            r.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
        }
        return r
    }

    private func load(_ req: URLRequest) async throws -> Data {
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 200: return data
        case 401: throw LibError.message("Ключ GitHub недействителен — замени его в настройках (шестерёнка)")
        case 403: throw LibError.message("GitHub отказал: у ключа нет доступа к репозиторию или исчерпан лимит запросов")
        case 404: throw LibError.message("Папка не найдена или нет доступа. Проверь ключ и репозиторий в настройках (шестерёнка)")
        default: throw LibError.message("Ошибка GitHub, код \(code)")
        }
    }

    private func describe(_ error: Error) -> String {
        if let e = error as? URLError,
           [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost].contains(e.code) {
            return "Нет интернета. Скачанные тексты доступны в разделе «На телефоне»"
        }
        return error.localizedDescription
    }

    func fetchRemote(_ config: Config) async {
        loading = true
        status = nil
        defer { loading = false }
        do {
            let data = try await load(try request(config.folder, raw: false, config: config))
            let items = try JSONDecoder().decode([RemoteFile].self, from: data)
            remote = items
                .filter { $0.type == "file" }
                .filter { $0.name.lowercased().hasSuffix(".txt") || $0.name.lowercased().hasSuffix(".md") }
                .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            if remote.isEmpty { status = "В папке на GitHub пока нет текстов" }
        } catch {
            status = describe(error)
        }
    }

    func download(_ files: [RemoteFile], config: Config) async {
        loading = true
        status = nil
        defer { loading = false }
        var ok = 0
        var lastError: String?
        for f in files {
            do {
                let data = try await load(try request(f.path, raw: true, config: config))
                let text = String(decoding: data, as: UTF8.self)
                try text.write(to: fileURL(f.title), atomically: true, encoding: .utf8)
                var s = shas
                s[f.title] = f.sha
                shas = s
                ok += 1
            } catch {
                lastError = describe(error)
            }
        }
        refreshLocal()
        if let e = lastError {
            status = "Скачано \(ok) из \(files.count). \(e)"
        } else {
            status = "Скачано на телефон: \(ok)"
        }
    }
}

// MARK: - Экран папки

struct LibraryView: View {
    let onOpen: (String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var lib = Library()
    @AppStorage("ghOwner") private var owner = "ivsvivsvivsvivsv-afk"
    @AppStorage("ghRepo") private var repo = "suflyor-ideas"
    @AppStorage("ghFolder") private var folder = "ideas"
    @State private var selected = Set<String>()
    @State private var showSettings = false

    private var config: Library.Config {
        Library.Config(owner: owner, repo: repo, folder: folder, token: Keychain.get())
    }

    private var allSelected: Bool {
        !lib.remote.isEmpty && selected.count == lib.remote.count
    }

    var body: some View {
        NavigationStack {
            List {
                if let s = lib.status {
                    Section {
                        Text(s).font(.footnote).foregroundColor(.secondary)
                    }
                }

                Section("На телефоне — работают без интернета") {
                    if lib.localTitles.isEmpty {
                        Text("Пока ничего не скачано").foregroundColor(.secondary)
                    }
                    ForEach(lib.localTitles, id: \.self) { title in
                        Button {
                            if let text = lib.read(title) {
                                onOpen(title, text)
                                dismiss()
                            }
                        } label: {
                            Label(title, systemImage: "doc.text.fill")
                                .foregroundColor(.primary)
                        }
                    }
                    .onDelete { offsets in
                        let titles = offsets.map { lib.localTitles[$0] }
                        titles.forEach { lib.delete($0) }
                    }
                }

                Section {
                    ForEach(lib.remote) { file in
                        Button { toggle(file) } label: {
                            HStack {
                                Image(systemName: selected.contains(file.id) ? "checkmark.circle.fill" : "circle")
                                    .foregroundColor(selected.contains(file.id) ? .accentColor : .secondary)
                                Text(file.title).foregroundColor(.primary)
                                Spacer()
                                badge(file)
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("На GitHub")
                        Spacer()
                        if !lib.remote.isEmpty {
                            Button(allSelected ? "Снять все" : "Выбрать все") {
                                selected = allSelected ? [] : Set(lib.remote.map(\.id))
                            }
                            .font(.caption)
                        }
                    }
                }
            }
            .refreshable { await lib.fetchRemote(config) }
            .overlay {
                if lib.loading {
                    ProgressView()
                        .padding(20)
                        .background(.ultraThinMaterial)
                        .cornerRadius(12)
                }
            }
            .navigationTitle("Папка идей")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button {
                        Task { await lib.fetchRemote(config) }
                    } label: {
                        Label("Обновить", systemImage: "arrow.clockwise")
                    }
                    .disabled(lib.loading)
                    Spacer()
                    Button {
                        let files = lib.remote.filter { selected.contains($0.id) }
                        Task {
                            await lib.download(files, config: config)
                            selected = []
                        }
                    } label: {
                        Label("Скачать (\(selected.count))", systemImage: "arrow.down.circle.fill")
                            .labelStyle(.titleAndIcon)
                    }
                    .disabled(selected.isEmpty || lib.loading)
                }
            }
            .sheet(isPresented: $showSettings, onDismiss: {
                Task { await lib.fetchRemote(config) }
            }) {
                GitHubSettingsView()
            }
            .task {
                lib.refreshLocal()
                await lib.fetchRemote(config)
            }
        }
    }

    private func toggle(_ file: RemoteFile) {
        if selected.contains(file.id) {
            selected.remove(file.id)
        } else {
            selected.insert(file.id)
        }
    }

    @ViewBuilder
    private func badge(_ file: RemoteFile) -> some View {
        switch lib.state(of: file) {
        case .downloaded:
            Image(systemName: "iphone").foregroundColor(.green)
        case .updated:
            Text("новая версия").font(.caption2).foregroundColor(.orange)
        case .notDownloaded:
            Image(systemName: "icloud.and.arrow.down").foregroundColor(.secondary)
        }
    }
}
