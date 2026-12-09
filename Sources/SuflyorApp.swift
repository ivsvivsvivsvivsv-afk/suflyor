import SwiftUI
import UIKit
import Security

// MARK: - App

@main
struct SuflyorApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            if UserDefaults.standard.bool(forKey: "uploadSelfTest") {
                UploadSelfTestView()
            } else if let mode = UserDefaults.standard.string(forKey: "previewMode") {
                if mode == "monitor" { MonitorPreview() } else { PreviewScreen(mode: mode) }
            } else {
                ContentView()
            }
        }
    }
}

let defaultScript = "Вставь сюда свой текст для рилс или открой папку идей.\n\nНажми «Открыть камеру», потом красную кнопку — пойдёт отсчёт, запись и бегущий текст.\n\nТап по тексту — пауза. Двойной тап — в начало. Текст можно двигать пальцем."

// MARK: - Общие настройки

enum TextWeight: String, CaseIterable, Identifiable {
    case regular, medium, semibold, bold, heavy, black
    var id: String { rawValue }
    var title: String {
        switch self {
        case .regular: return "Обычный"
        case .medium: return "Средний"
        case .semibold: return "Полужирный"
        case .bold: return "Жирный"
        case .heavy: return "Очень жирный"
        case .black: return "Максимальный"
        }
    }
    var weight: Font.Weight {
        switch self {
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .heavy: return .heavy
        case .black: return .black
        }
    }
    static func from(_ raw: String) -> TextWeight { TextWeight(rawValue: raw) ?? .semibold }
}

let colorPresets = ["FFFFFF", "FFD60A", "30D158", "64D2FF", "FF9F0A", "FF375F"]

extension Color {
    init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        if s.count != 6 { s = "FFFFFF" }
        let v = UInt64(s, radix: 16) ?? 0xFFFFFF
        self.init(red: Double((v >> 16) & 0xFF) / 255,
                  green: Double((v >> 8) & 0xFF) / 255,
                  blue: Double(v & 0xFF) / 255)
    }

    var hexString: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a)
        func c(_ x: CGFloat) -> Int { Int((min(max(x, 0), 1) * 255).rounded()) }
        return String(format: "%02X%02X%02X", c(r), c(g), c(b))
    }
}

enum Keychain {
    private static func base(_ service: String, _ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func get(service: String = "suflyor.github", account: String = "token") -> String? {
        var q = base(service, account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func set(_ value: String, service: String = "suflyor.github", account: String = "token") -> Bool {
        SecItemDelete(base(service, account) as CFDictionary)
        guard !value.isEmpty else { return true }
        var q = base(service, account)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
}

// MARK: - Главный экран

struct ContentView: View {
    @AppStorage("script") private var script = defaultScript
    @AppStorage("scriptTitle") private var scriptTitle = "Без названия"
    @AppStorage("fontSize") private var fontSize: Double = 30
    @AppStorage("fontWeight") private var fontWeight = TextWeight.semibold.rawValue
    @AppStorage("textColor") private var textColor = "FFFFFF"
    @AppStorage("bgOpacity") private var bgOpacity: Double = 0.45
    @AppStorage("speed") private var speed: Double = 40
    @AppStorage("useFront") private var useFront = true
    @AppStorage("countdown") private var countdownOn = true
    @AppStorage("monitorMode") private var monitorMode = true
    @AppStorage("monitorRotation") private var monitorRotation = 0
    @AppStorage("remoteAction") private var remoteAction = "smart"
    @AppStorage("textFull") private var textFull = true

    @ObservedObject private var uploader = Uploader.shared
    @State private var showUploads = false
    @State private var showPicker = false
    @State private var showRecorder = false
    @State private var showLibrary = false
    @State private var showGitHub = false
    @FocusState private var editing: Bool

    private var colorBinding: Binding<Color> {
        Binding(get: { Color(hex: textColor) }, set: { textColor = $0.hexString })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button { showLibrary = true } label: {
                        Label("Открыть папку идей", systemImage: "folder.fill")
                    }
                }

                Section {
                    TextEditor(text: $script)
                        .frame(minHeight: 200)
                        .focused($editing)
                    Button("Вставить из буфера") {
                        if let s = UIPasteboard.general.string {
                            script = s
                            scriptTitle = "Из буфера"
                        }
                    }
                    Button("Очистить", role: .destructive) {
                        script = ""
                        scriptTitle = "Без названия"
                    }
                } header: {
                    Text("Текст: \(scriptTitle)")
                }

                Section("Вид текста") {
                    Text("Так текст выглядит в кадре")
                        .font(.system(size: min(fontSize, 36), weight: TextWeight.from(fontWeight).weight))
                        .foregroundColor(Color(hex: textColor))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Color.black.opacity(max(bgOpacity, 0.7)))
                        .cornerRadius(10)
                        .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))

                    VStack(alignment: .leading) {
                        Text("Размер: \(Int(fontSize))")
                        Slider(value: $fontSize, in: 18...72, step: 1)
                    }

                    Picker("Жирность", selection: $fontWeight) {
                        ForEach(TextWeight.allCases) { w in
                            Text(w.title).tag(w.rawValue)
                        }
                    }

                    ColorPicker("Цвет текста", selection: colorBinding, supportsOpacity: false)

                    HStack(spacing: 12) {
                        ForEach(colorPresets, id: \.self) { hex in
                            Button { textColor = hex } label: {
                                Circle()
                                    .fill(Color(hex: hex))
                                    .frame(width: 30, height: 30)
                                    .overlay(Circle().stroke(textColor == hex ? Color.accentColor : Color.gray.opacity(0.5),
                                                             lineWidth: textColor == hex ? 3 : 1))
                            }
                            .buttonStyle(.borderless)
                        }
                    }

                    VStack(alignment: .leading) {
                        Text("Затемнение под текстом: \(Int(bgOpacity * 100))%")
                        Slider(value: $bgOpacity, in: 0...0.9, step: 0.05)
                    }
                }

                Section("Прокрутка и камера") {
                    VStack(alignment: .leading) {
                        Text("Скорость прокрутки: \(Int(speed))")
                        Slider(value: $speed, in: 5...150, step: 1)
                    }
                    Picker("Камера", selection: $useFront) {
                        Text("Фронтальная").tag(true)
                        Text("Основная").tag(false)
                    }
                    .pickerStyle(.segmented)
                    Toggle("Отсчёт 3-2-1 перед записью", isOn: $countdownOn)
                    Toggle("Текст на весь экран (до кнопок)", isOn: $textFull)
                }

                Section {
                    Toggle("Текст на внешнем мониторе", isOn: $monitorMode)
                        .onChange(of: monitorMode) { _ in ExternalDisplay.shared.refresh() }
                    Picker("Поворот текста на мониторе", selection: $monitorRotation) {
                        Text("Нет").tag(0)
                        Text("90°").tag(90)
                        Text("180°").tag(180)
                        Text("270°").tag(270)
                    }
                    Picker("Кнопка пульта", selection: $remoteAction) {
                        Text("Старт, потом пауза текста").tag("smart")
                        Text("Старт/стоп записи").tag("record")
                        Text("Только пауза текста").tag("pause")
                    }
                } header: {
                    Text("Внешний монитор и пульт")
                } footer: {
                    Text("Кнопка пульта (громкость) — «Старт, потом пауза»: первое нажатие запускает запись и текст, дальше каждое нажатие ставит текст на паузу и снимает, два быстрых нажатия останавливают запись. Если подключить монитор (AirPlay) до открытия камеры, текст пойдёт на монитор, а на айфоне останется камера.")
                }

                Section {
                    Button { showPicker = true } label: {
                        Label("Отправить видео из галереи", systemImage: "square.and.arrow.up")
                    }
                    Button { showUploads = true } label: {
                        HStack {
                            Label("Отправка на сервер", systemImage: "arrow.up.circle")
                            Spacer()
                            if uploader.pendingCount > 0 {
                                Text("в очереди: \(uploader.pendingCount)").foregroundColor(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Видео на сервер завода")
                }

                Section {
                    Button {
                        editing = false
                        showRecorder = true
                    } label: {
                        Text("Открыть камеру")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .navigationTitle("Суфлёр")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { showLibrary = true } label: { Image(systemName: "folder") }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showGitHub = true } label: { Image(systemName: "gearshape") }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Готово") { editing = false }
                }
            }
        }
        .sheet(isPresented: $showLibrary) {
            LibraryView { title, text in
                scriptTitle = title
                script = text
            }
        }
        .sheet(isPresented: $showGitHub) { GitHubSettingsView() }
        .sheet(isPresented: $showUploads) { UploadsView() }
        .sheet(isPresented: $showPicker) {
            VideoPicker {
                showPicker = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { showUploads = true }
            }
        }
        .fullScreenCover(isPresented: $showRecorder) { RecorderView() }
    }
}

// MARK: - Настройки GitHub

struct GitHubSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("ghOwner") private var owner = "ivsvivsvivsvivsv-afk"
    @AppStorage("ghRepo") private var repo = "suflyor-ideas"
    @AppStorage("ghFolder") private var folder = "ideas"
    @State private var token = Keychain.get() ?? ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("github_pat_…", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Вставить из буфера") {
                        if let s = UIPasteboard.general.string {
                            token = s.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    Text(token.isEmpty ? "Ключ не задан" : "Ключ задан")
                        .foregroundColor(token.isEmpty ? .orange : .green)
                } header: {
                    Text("Ключ доступа GitHub")
                } footer: {
                    Text("Нужен, чтобы читать приватную папку идей. Ключ только для чтения, хранится в защищённой связке ключей айфона.")
                }

                Section("Где лежат идеи") {
                    TextField("Владелец", text: $owner)
                    TextField("Репозиторий", text: $repo)
                    TextField("Папка", text: $folder)
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            }
            .navigationTitle("GitHub")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        Keychain.set(token.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                }
            }
        }
    }
}
