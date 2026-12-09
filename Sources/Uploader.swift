import SwiftUI
import Foundation
import UserNotifications
import PhotosUI
import UniformTypeIdentifiers

// MARK: - Отправка видео на сервер завода (WebDAV, фоновая сессия)
//
// Один файл = один PUT на https://<сервер>/vhod/<имя>. Файл уходит целиком, без пересжатия.
// Отправка идёт через фоновую URLSession: продолжается при свёрнутом приложении и заблокированном экране.
// Логин и пароль лежат только в связке ключей айфона — ни в коде, ни в сборке, ни в журналах.

enum UploadState: String, Codable {
    case waiting, uploading, done, failed
}

struct UploadJob: Identifiable, Codable, Equatable {
    var id = UUID()
    var serverName: String
    var localFile: String
    var size: Int64
    var state: UploadState = .waiting
    var sent: Int64 = 0
    var attempts: Int = 0
    var note: String = ""
    var created = Date()
    var needsNewName = false
}

enum UploadNaming {
    private static let posix = Locale(identifier: "en_US_POSIX")

    static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = posix
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy-MM-dd_HHmmss"
        return f.string(from: date)
    }

    static func day(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = posix
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    /// Запрещённые в имени символы заменяем пробелом (как в правилах папки идей)
    static func sanitize(_ raw: String, fallback: String = "bez-nazvaniya") -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        var out = ""
        for u in raw.unicodeScalars { out.unicodeScalars.append(bad.contains(u) ? " " : u) }
        let parts = out.split(whereSeparator: { $0 == " " }).map(String.init)
        var s = parts.joined(separator: " ")
        if s.count > 100 { s = String(s.prefix(100)).trimmingCharacters(in: .whitespaces) }
        return s.isEmpty ? fallback : s
    }

    /// ГГГГ-ММ-ДД_ЧЧММСС__<название текста>__<номер дубля>.mov
    static func recording(title: String, take: Int, date: Date) -> String {
        "\(stamp(date))__\(sanitize(title))__\(String(format: "%02d", take)).mov"
    }

    /// ГГГГ-ММ-ДД_ЧЧММСС__galereya__<исходное имя>
    static func gallery(original: String, date: Date) -> String {
        "\(stamp(date))__galereya__\(sanitize(original, fallback: "video.mov"))"
    }
}

final class Uploader: NSObject, ObservableObject, URLSessionDelegate, URLSessionTaskDelegate {
    static let shared = Uploader()

    @Published private(set) var jobs: [UploadJob] = []
    @Published var blocker: String?
    var backgroundCompletion: (() -> Void)?

    private let fm = FileManager.default
    private let dir: URL
    private var session: URLSession!
    private var rescheduling = Set<UUID>()
    /// Файлы, для которых задачу уже создали в этом запуске (чтобы не запустить второй раз)
    private var startedHere = Set<UUID>()
    private var lastProgress: [UUID: Date] = [:]
    private var batchDone: Int { get { UserDefaults.standard.integer(forKey: "uploadBatchDone") } set { UserDefaults.standard.set(newValue, forKey: "uploadBatchDone") } }
    private var batchFailed: Int { get { UserDefaults.standard.integer(forKey: "uploadBatchFailed") } set { UserDefaults.standard.set(newValue, forKey: "uploadBatchFailed") } }

    // MARK: Настройки

    static let defaultBase = "https://igor-zavod.duckdns.org/vhod/"

    var baseURL: String {
        var b = (UserDefaults.standard.string(forKey: "uploadBase") ?? Uploader.defaultBase)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if b.isEmpty { b = Uploader.defaultBase }
        return b.hasSuffix("/") ? b : b + "/"
    }

    var wifiOnly: Bool { UserDefaults.standard.bool(forKey: "uploadWifiOnly") }
    var autoSend: Bool { UserDefaults.standard.object(forKey: "uploadAuto") as? Bool ?? true }

    private var backoffScale: Double {
        let v = UserDefaults.standard.double(forKey: "uploadBackoffScale")
        return v > 0 ? v : 1
    }

    static func credentials() -> (login: String, password: String)? {
        // Только для облачной самопроверки (запуск с «-uploadSelfTest 1» против тестового приёмника)
        if UserDefaults.standard.bool(forKey: "uploadSelfTest") { return ("test", "test") }
        guard let l = Keychain.get(service: "suflyor.upload", account: "login"), !l.isEmpty,
              let p = Keychain.get(service: "suflyor.upload", account: "password"), !p.isEmpty else { return nil }
        return (l, p)
    }

    @discardableResult
    static func saveCredentials(login: String, password: String) -> Bool {
        let a = Keychain.set(login, service: "suflyor.upload", account: "login")
        let b = Keychain.set(password, service: "suflyor.upload", account: "password")
        shared.pump()
        return a && b
    }

    // MARK: Запуск

    override init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        dir = base.appendingPathComponent("uploads", isDirectory: true)
        super.init()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var d = dir
        try? d.setResourceValues(values)
        load()

        let cfg = URLSessionConfiguration.background(withIdentifier: "com.igor.suflyor.upload")
        cfg.sessionSendsLaunchEvents = true
        cfg.isDiscretionary = false
        cfg.waitsForConnectivity = true
        cfg.timeoutIntervalForResource = 7 * 24 * 3600
        cfg.httpMaximumConnectionsPerHost = 2
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: OperationQueue.main)
        reconcile()
    }

    /// После перезапуска приложения: незаконченные отправки подхватываются
    func reconcile() {
        // Берём только те файлы, что были «в пути» до запуска: новые, поставленные
        // уже в этом запуске, трогать нельзя (иначе они уйдут дважды)
        let before = Set(jobs.filter { $0.state == .uploading }.map { $0.id })
        session.getAllTasks { [weak self] tasks in
            let live = Set(tasks.compactMap { $0.taskDescription })
            DispatchQueue.main.async {
                guard let self else { return }
                for i in self.jobs.indices where self.jobs[i].state == .uploading {
                    let id = self.jobs[i].id
                    if before.contains(id), !self.startedHere.contains(id), !live.contains(id.uuidString) {
                        self.jobs[i].state = .waiting
                    }
                }
                self.save()
                self.pump()
            }
        }
    }

    // MARK: Постановка в очередь

    /// Видео, снятое в «Суфлёре». Вызывается с любого потока, файл копируется сразу
    /// (до того, как камера удалит временный файл). Возвращает true, если поставлено в очередь.
    @discardableResult
    func enqueueRecording(file: URL, title: String) -> Bool {
        guard autoSend else { return false }
        guard let copy = copyIn(file) else { return false }
        DispatchQueue.main.async {
            let date = Date()
            let t = UploadNaming.sanitize(title)
            let name = UploadNaming.recording(title: t, take: self.nextTake(title: t, date: date), date: date)
            self.add(copy: copy, name: name)
        }
        return true
    }

    /// Видео из галереи. Вызывается из обработчика выбора (файл живёт только внутри него)
    func enqueueGallery(file: URL) {
        guard let copy = copyIn(file) else {
            DispatchQueue.main.async { self.blocker = "Не удалось скопировать видео «\(file.lastPathComponent)»" }
            return
        }
        let original = file.lastPathComponent
        DispatchQueue.main.async {
            self.add(copy: copy, name: UploadNaming.gallery(original: original, date: Date()))
        }
    }

    private func copyIn(_ src: URL) -> (name: String, size: Int64)? {
        let ext = src.pathExtension.isEmpty ? "mov" : src.pathExtension
        let local = UUID().uuidString + "." + ext
        let dst = dir.appendingPathComponent(local)
        do {
            try fm.copyItem(at: src, to: dst)   // на одном томе APFS это мгновенный клон
            let size = (try fm.attributesOfItem(atPath: dst.path)[.size] as? NSNumber)?.int64Value ?? 0
            return (local, size)
        } catch {
            return nil
        }
    }

    private func nextTake(title: String, date: Date) -> Int {
        let key = "\(UploadNaming.day(date))|\(title)"
        var counts = UserDefaults.standard.dictionary(forKey: "takeCounts") as? [String: Int] ?? [:]
        // хранить только сегодняшние счётчики
        counts = counts.filter { $0.key.hasPrefix(UploadNaming.day(date)) }
        let n = (counts[key] ?? 0) + 1
        counts[key] = n
        UserDefaults.standard.set(counts, forKey: "takeCounts")
        return n
    }

    private func uniqueName(_ name: String) -> String {
        var candidate = name
        var n = 2
        while jobs.contains(where: { $0.serverName == candidate }) {
            candidate = Uploader.withSuffix(name, "-\(n)")
            n += 1
        }
        return candidate
    }

    static func withSuffix(_ name: String, _ suffix: String) -> String {
        let ns = name as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        return ext.isEmpty ? stem + suffix : stem + suffix + "." + ext
    }

    private func add(copy: (name: String, size: Int64), name: String) {
        let job = UploadJob(serverName: uniqueName(name), localFile: copy.name, size: copy.size)
        jobs.append(job)
        save()
        if !UserDefaults.standard.bool(forKey: "uploadSelfTest") {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        pump()
    }

    // MARK: Запуск отправки

    private func makeURL(for name: String) -> URL? {
        let enc = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        return URL(string: baseURL + enc)
    }

    private static func basic(_ c: (login: String, password: String)) -> String {
        "Basic " + Data("\(c.login):\(c.password)".utf8).base64EncodedString()
    }

    private func backoff(_ attempts: Int) -> TimeInterval {
        min(15 * pow(2, Double(max(attempts - 1, 0))), 300) * backoffScale
    }

    /// Запускает ожидающие файлы (не больше двух одновременно)
    func pump() {
        guard let creds = Uploader.credentials() else {
            blocker = jobs.contains(where: { $0.state == .waiting }) ? "Введи логин и пароль сервера (шестерёнка), и отправка начнётся сама." : nil
            return
        }
        blocker = nil
        var active = jobs.filter { $0.state == .uploading }.count
        for i in jobs.indices where jobs[i].state == .waiting && active < 2 {
            if start(i, creds: creds) { active += 1 }
        }
        finishBatchIfNeeded()
    }

    private func start(_ i: Int, creds: (login: String, password: String)) -> Bool {
        let job = jobs[i]
        let file = dir.appendingPathComponent(job.localFile)
        guard fm.fileExists(atPath: file.path) else {
            fail(i, "Файл пропал с телефона. Отправь видео из галереи ещё раз.")
            return false
        }
        guard let url = makeURL(for: job.serverName) else {
            fail(i, "Не получился адрес сервера. Проверь адрес в настройках отправки.")
            return false
        }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue(Uploader.basic(creds), forHTTPHeaderField: "Authorization")
        req.setValue("video/quicktime", forHTTPHeaderField: "Content-Type")
        let cellular = !wifiOnly
        req.allowsCellularAccess = cellular
        req.allowsExpensiveNetworkAccess = cellular
        req.allowsConstrainedNetworkAccess = cellular
        let task = session.uploadTask(with: req, fromFile: file)
        task.taskDescription = job.id.uuidString
        if job.attempts > 0 {
            task.earliestBeginDate = Date().addingTimeInterval(backoff(job.attempts))
        }
        startedHere.insert(job.id)
        jobs[i].state = .uploading
        jobs[i].sent = 0
        jobs[i].note = job.attempts > 0 ? "Повтор после обрыва…" : ""
        save()
        task.resume()
        return true
    }

    /// Переключили «только по Wi-Fi»: перезапускаем идущие отправки с новыми правилами
    func networkPolicyChanged() {
        session.getAllTasks { [weak self] tasks in
            DispatchQueue.main.async {
                guard let self else { return }
                for t in tasks {
                    if let d = t.taskDescription, let id = UUID(uuidString: d) {
                        self.rescheduling.insert(id)
                        t.cancel()
                    }
                }
            }
        }
    }

    // MARK: Действия пользователя

    func retry(_ id: UUID) {
        guard let i = index(id) else { return }
        if jobs[i].needsNewName {
            jobs[i].serverName = uniqueName(Uploader.withSuffix(jobs[i].serverName, "-2"))
            jobs[i].needsNewName = false
        }
        jobs[i].state = .waiting
        jobs[i].attempts = 0
        jobs[i].note = ""
        save()
        pump()
    }

    func remove(_ id: UUID) {
        guard let i = index(id) else { return }
        let job = jobs[i]
        session.getAllTasks { tasks in
            tasks.filter { $0.taskDescription == id.uuidString }.forEach { $0.cancel() }
        }
        try? fm.removeItem(at: dir.appendingPathComponent(job.localFile))
        jobs.remove(at: i)
        save()
        pump()
    }

    func clearFinished() {
        for j in jobs where j.state == .done {
            try? fm.removeItem(at: dir.appendingPathComponent(j.localFile))
        }
        jobs.removeAll { $0.state == .done }
        save()
    }

    // MARK: Ответы URLSession

    private func index(_ id: UUID) -> Int? { jobs.firstIndex(where: { $0.id == id }) }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard let d = task.taskDescription, let id = UUID(uuidString: d), let i = index(id) else { return }
        let now = Date()
        if let last = lastProgress[id], now.timeIntervalSince(last) < 0.3, totalBytesSent < totalBytesExpectedToSend { return }
        lastProgress[id] = now
        jobs[i].sent = totalBytesSent
        if jobs[i].note.hasPrefix("Повтор") { jobs[i].note = "" }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let d = task.taskDescription, let id = UUID(uuidString: d) else { return }
        lastProgress[id] = nil
        guard let i = index(id) else { return }   // файл убрали из списка
        if jobs[i].state == .done { return }      // запоздалый ответ по уже принятому файлу

        let code = (task.response as? HTTPURLResponse)?.statusCode

        if let error = error as NSError? {
            if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled {
                if rescheduling.remove(id) != nil {
                    jobs[i].state = .waiting
                    save()
                    pump()
                }
                return
            }
            // Обрыв сети и подобное: ждём и пробуем снова, файл целиком, под тем же именем
            jobs[i].attempts += 1
            if jobs[i].attempts > 200 {
                fail(i, "Сервер долго не отвечает. Проверь интернет и нажми «Повторить».")
            } else {
                jobs[i].state = .waiting
                jobs[i].note = "Нет связи, повторю через \(Int(backoff(jobs[i].attempts))) с"
                save()
                pump()
            }
            return
        }

        switch code ?? 0 {
        case 200, 201, 204:
            verify(id, existing: false)
        case 412:
            // Файл с таким именем уже есть на сервере — сверяем размер
            verify(id, existing: true)
        case 401, 403:
            fail(i, "Сервер не принял логин или пароль. Открой шестерёнку и введи их заново.")
        case 507:
            fail(i, "На сервере кончилось место. Сообщи заводу.")
        case 500...599:
            jobs[i].attempts += 1
            if jobs[i].attempts >= 6 {
                fail(i, "Сервер отвечает ошибкой \(code ?? 0). Подожди и нажми «Повторить»; если не пройдёт — скажи заводу.")
            } else {
                jobs[i].state = .waiting
                jobs[i].note = "Сервер ответил \(code ?? 0), повторю"
                save()
                pump()
            }
        default:
            fail(i, "Сервер ответил \(code ?? 0). Скажи заводу этот номер.")
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }

    // MARK: Проверка размера на сервере (PROPFIND)

    private func verify(_ id: UUID, existing: Bool) {
        guard let i = index(id) else { return }
        let size = jobs[i].size
        remoteSize(of: jobs[i].serverName) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, let i = self.index(id) else { return }
                switch result {
                case .some(let remote) where remote == size:
                    self.complete(i, note: existing ? "Уже была на сервере, размер совпал" : "Размер на сервере совпал")
                case .some(let remote):
                    self.jobs[i].needsNewName = true
                    self.fail(i, "Размер на сервере (\(Uploader.mb(remote))) не равен размеру на телефоне (\(Uploader.mb(size))). Нажми «Повторить» — отправится под новым именем.")
                case .none:
                    if existing {
                        self.jobs[i].needsNewName = true
                        self.fail(i, "Файл с таким именем уже есть на сервере, размер проверить не удалось. Нажми «Повторить» — отправится под новым именем.")
                    } else {
                        self.complete(i, note: "Отправлено, размер на сервере не проверен")
                    }
                }
            }
        }
    }

    private func complete(_ i: Int, note: String) {
        jobs[i].state = .done
        jobs[i].sent = jobs[i].size
        jobs[i].note = note
        batchDone += 1
        try? fm.removeItem(at: dir.appendingPathComponent(jobs[i].localFile))
        save()
        pump()
    }

    private func fail(_ i: Int, _ text: String) {
        jobs[i].state = .failed
        jobs[i].note = text
        batchFailed += 1
        save()
        finishBatchIfNeeded()
        pump()
    }

    func remoteSize(of name: String, completion: @escaping (Int64?) -> Void) {
        guard let creds = Uploader.credentials(), let url = makeURL(for: name) else { completion(nil); return }
        propfind(url: url, creds: creds) { _, size in completion(size) }
    }

    /// Проверка связи из настроек: 207 — всё хорошо, 401 — неверный пароль
    func checkConnection(completion: @escaping (String) -> Void) {
        guard let creds = Uploader.credentials(), let url = URL(string: baseURL) else {
            completion("Сначала введи логин и пароль")
            return
        }
        propfind(url: url, creds: creds) { status, _ in
            DispatchQueue.main.async {
                switch status {
                case 200, 207: completion("Связь есть, логин и пароль подходят")
                case 401, 403: completion("Сервер не принял логин или пароль")
                case 0: completion("Сервер недоступен. Проверь интернет и адрес")
                default: completion("Сервер ответил \(status)")
                }
            }
        }
    }

    private func propfind(url: URL, creds: (login: String, password: String), done: @escaping (Int, Int64?) -> Void) {
        var req = URLRequest(url: url)
        req.httpMethod = "PROPFIND"
        req.timeoutInterval = 30
        req.setValue("0", forHTTPHeaderField: "Depth")
        req.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        req.setValue(Uploader.basic(creds), forHTTPHeaderField: "Authorization")
        req.httpBody = Data("<?xml version=\"1.0\"?><propfind xmlns=\"DAV:\"><prop><getcontentlength/></prop></propfind>".utf8)
        URLSession(configuration: .ephemeral).dataTask(with: req) { data, resp, _ in
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            var size: Int64?
            if let data, let text = String(data: data, encoding: .utf8),
               let re = try? NSRegularExpression(pattern: "getcontentlength[^>]*>\\s*(\\d+)", options: [.caseInsensitive]),
               let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) {
                size = Int64(text[r])
            }
            done(status, status == 207 || status == 200 ? size : nil)
        }.resume()
    }

    // MARK: Сводка и уведомление

    var pendingCount: Int { jobs.filter { $0.state == .waiting || $0.state == .uploading }.count }
    var totalBytes: Int64 { jobs.reduce(0) { $0 + $1.size } }
    var remainingBytes: Int64 { jobs.filter { $0.state != .done }.reduce(0) { $0 + max($1.size - $1.sent, 0) } }

    static func mb(_ bytes: Int64) -> String {
        let v = Double(bytes) / 1_048_576
        return v >= 1000 ? String(format: "%.2f ГБ", v / 1024) : String(format: "%.0f МБ", v)
    }

    private func finishBatchIfNeeded() {
        guard pendingCount == 0, batchDone + batchFailed > 0 else { return }
        let done = batchDone, failed = batchFailed
        batchDone = 0
        batchFailed = 0
        if UserDefaults.standard.bool(forKey: "uploadSelfTest") { return }
        let content = UNMutableNotificationContent()
        content.title = "Суфлёр"
        if failed == 0 {
            content.body = "Отправлено \(Uploader.videosWord(done)) на сервер"
        } else {
            content.body = "Отправлено \(Uploader.videosWord(done)), с ошибкой — \(failed). Открой «Отправку» в Суфлёре"
        }
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    static func videosWord(_ n: Int) -> String { "\(n) видео" }   // «видео» не склоняется

    // MARK: Хранилище списка

    private var storeURL: URL { dir.appendingPathComponent("jobs.json") }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let list = try? JSONDecoder().decode([UploadJob].self, from: data) else { return }
        jobs = list
    }

    private func save() {
        if let data = try? JSONEncoder().encode(jobs) {
            try? data.write(to: storeURL, options: .atomic)
        }
    }
}

// MARK: - Выбор видео из галереи

struct VideoPicker: UIViewControllerRepresentable {
    var onFinish: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .videos
        config.selectionLimit = 0
        config.preferredAssetRepresentationMode = .current   // без пересжатия
        let vc = PHPickerViewController(configuration: config)
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ vc: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onFinish: () -> Void
        init(onFinish: @escaping () -> Void) { self.onFinish = onFinish }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            for r in results {
                let provider = r.itemProvider
                guard let type = provider.registeredTypeIdentifiers.first(where: {
                    UTType($0)?.conforms(to: .movie) == true
                }) else { continue }
                provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                    if let url { Uploader.shared.enqueueGallery(file: url) }
                }
            }
            onFinish()
        }
    }
}

// MARK: - Экран «Отправка»

struct UploadsView: View {
    @ObservedObject private var up = Uploader.shared
    @AppStorage("uploadWifiOnly") private var wifiOnly = false
    @AppStorage("uploadAuto") private var auto = true
    @Environment(\.dismiss) private var dismiss
    @State private var showPicker = false
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let b = up.blocker {
                        Text(b).foregroundColor(.orange)
                    }
                    HStack {
                        Text("Всего файлов: \(up.jobs.count)")
                        Spacer()
                        Text(Uploader.mb(up.totalBytes))
                    }
                    HStack {
                        Text("Осталось отправить")
                        Spacer()
                        Text(Uploader.mb(up.remainingBytes))
                    }
                    Toggle("Только по Wi-Fi", isOn: $wifiOnly)
                        .onChange(of: wifiOnly) { _ in up.networkPolicyChanged() }
                    Toggle("Отправлять снятое сразу", isOn: $auto)
                    Button { showPicker = true } label: {
                        Label("Отправить видео из галереи", systemImage: "square.and.arrow.up")
                    }
                }

                Section("Файлы") {
                    if up.jobs.isEmpty {
                        Text("Пока пусто. Снятые в Суфлёре видео попадут сюда сами.")
                            .foregroundColor(.secondary)
                    }
                    ForEach(up.jobs.reversed()) { job in
                        row(job)
                            .swipeActions {
                                Button(role: .destructive) { up.remove(job.id) } label: { Label("Убрать", systemImage: "trash") }
                            }
                    }
                }

                if up.jobs.contains(where: { $0.state == .done }) {
                    Section {
                        Button("Убрать отправленные из списка") { up.clearFinished() }
                    }
                }
            }
            .navigationTitle("Отправка")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
            }
            .sheet(isPresented: $showPicker) { VideoPicker { showPicker = false } }
            .sheet(isPresented: $showSettings) { UploadSettingsView() }
        }
    }

    @ViewBuilder
    private func row(_ job: UploadJob) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(job.serverName)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(2)
                .truncationMode(.middle)
            switch job.state {
            case .waiting:
                Text(job.note.isEmpty ? "Ждёт очереди · \(Uploader.mb(job.size))" : job.note)
                    .font(.footnote).foregroundColor(.secondary)
            case .uploading:
                ProgressView(value: Double(job.sent), total: Double(max(job.size, 1)))
                let pct = Int(Double(job.sent) / Double(max(job.size, 1)) * 100)
                Text("Идёт, \(pct)% · \(Uploader.mb(job.sent)) из \(Uploader.mb(job.size))")
                    .font(.footnote).foregroundColor(.blue)
            case .done:
                Text("Отправлено · \(job.note)")
                    .font(.footnote).foregroundColor(.green)
            case .failed:
                Text("Ошибка: \(job.note)")
                    .font(.footnote).foregroundColor(.red)
                Button("Повторить") { up.retry(job.id) }
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 2)
    }
}

struct UploadSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("uploadBase") private var base = Uploader.defaultBase
    @State private var login = Keychain.get(service: "suflyor.upload", account: "login") ?? ""
    @State private var password = Keychain.get(service: "suflyor.upload", account: "password") ?? ""
    @State private var checkResult: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Логин", text: $login)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Пароль", text: $password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Вставить «логин:пароль» из буфера") {
                        if let s = UIPasteboard.general.string,
                           let colon = s.firstIndex(of: ":") {
                            login = String(s[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
                            password = String(s[s.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    Text(login.isEmpty || password.isEmpty ? "Логин и пароль не заданы" : "Логин и пароль заданы")
                        .foregroundColor(login.isEmpty || password.isEmpty ? .orange : .green)
                } header: {
                    Text("Логин и пароль сервера")
                } footer: {
                    Text("Хранятся только в защищённой связке ключей этого айфона. В программе и в сборке их нет.")
                }

                Section("Адрес приёмника") {
                    TextField("https://…/vhod/", text: $base)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }

                Section {
                    Button("Сохранить и проверить связь") {
                        guard save() else {
                            checkResult = "Не удалось сохранить в связке ключей айфона"
                            return
                        }
                        checkResult = "Проверяю…"
                        Uploader.shared.checkConnection { checkResult = $0 }
                    }
                    if let r = checkResult { Text(r) }
                }
            }
            .navigationTitle("Сервер")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") { _ = save(); dismiss() }
                }
            }
        }
    }

    @discardableResult
    private func save() -> Bool {
        Uploader.saveCredentials(login: login.trimmingCharacters(in: .whitespacesAndNewlines),
                                 password: password.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
