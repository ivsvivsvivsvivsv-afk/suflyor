import SwiftUI
import AVFoundation
import Photos
import UIKit
import Combine

// MARK: - App

@main
struct SuflyorApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

// MARK: - Экран с текстом и настройками

struct ContentView: View {
    @AppStorage("script") private var script = "Вставь сюда свой текст для рилс.\n\nНажми «Открыть камеру», потом красную кнопку — пойдёт отсчёт, запись и бегущий текст.\n\nТап по тексту — пауза. Двойной тап — в начало. Текст можно двигать пальцем."
    @AppStorage("fontSize") private var fontSize: Double = 30
    @AppStorage("speed") private var speed: Double = 40
    @AppStorage("useFront") private var useFront = true
    @AppStorage("countdown") private var countdownOn = true
    @State private var showRecorder = false
    @FocusState private var editing: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section("Текст") {
                    TextEditor(text: $script)
                        .frame(minHeight: 240)
                        .focused($editing)
                    Button("Вставить из буфера") {
                        if let s = UIPasteboard.general.string { script = s }
                    }
                    Button("Очистить", role: .destructive) { script = "" }
                }
                Section("Настройки") {
                    Picker("Камера", selection: $useFront) {
                        Text("Фронтальная").tag(true)
                        Text("Основная").tag(false)
                    }
                    .pickerStyle(.segmented)
                    VStack(alignment: .leading) {
                        Text("Размер шрифта: \(Int(fontSize))")
                        Slider(value: $fontSize, in: 18...60, step: 1)
                    }
                    VStack(alignment: .leading) {
                        Text("Скорость прокрутки: \(Int(speed))")
                        Slider(value: $speed, in: 5...150, step: 1)
                    }
                    Toggle("Отсчёт 3-2-1 перед записью", isOn: $countdownOn)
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
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Готово") { editing = false }
                }
            }
        }
        .fullScreenCover(isPresented: $showRecorder) {
            RecorderView(script: script,
                         fontSize: $fontSize,
                         speed: $speed,
                         useFront: $useFront,
                         countdownOn: countdownOn)
        }
    }
}

// MARK: - Камера

final class CameraManager: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate {
    let session = AVCaptureSession()
    private let movieOutput = AVCaptureMovieFileOutput()
    private let queue = DispatchQueue(label: "suflyor.camera")
    private var hasAudio = false

    @Published var isRecording = false
    @Published var message: String?
    @Published var permissionDenied = false

    func start(front: Bool) {
        Task {
            let video = await AVCaptureDevice.requestAccess(for: .video)
            let audio = await AVCaptureDevice.requestAccess(for: .audio)
            guard video else {
                await MainActor.run { self.permissionDenied = true }
                return
            }
            queue.async {
                self.hasAudio = audio
                self.configure(front: front)
                if !self.session.isRunning { self.session.startRunning() }
            }
        }
    }

    func switchCamera(front: Bool) {
        queue.async { self.configure(front: front) }
    }

    private func configure(front: Bool) {
        session.beginConfiguration()
        for input in session.inputs { session.removeInput(input) }

        let position: AVCaptureDevice.Position = front ? .front : .back
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            session.commitConfiguration()
            report("Не удалось включить камеру")
            return
        }
        session.addInput(input)

        if hasAudio,
           let mic = AVCaptureDevice.default(for: .audio),
           let micInput = try? AVCaptureDeviceInput(device: mic),
           session.canAddInput(micInput) {
            session.addInput(micInput)
        }

        if !session.outputs.contains(movieOutput), session.canAddOutput(movieOutput) {
            session.addOutput(movieOutput)
        }

        // Максимальное качество, которое поддерживает камера: 4K → 1080p → высокое
        let presets: [AVCaptureSession.Preset] = [.hd4K3840x2160, .hd1920x1080, .high]
        if let best = presets.first(where: { session.canSetSessionPreset($0) }) {
            session.sessionPreset = best
        }

        if let connection = movieOutput.connection(with: .video) {
            if connection.isVideoOrientationSupported { connection.videoOrientation = .portrait }
            if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .auto }
        }
        session.commitConfiguration()
    }

    func startRecording() {
        queue.async {
            guard !self.movieOutput.isRecording else { return }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("suflyor-\(Int(Date().timeIntervalSince1970)).mov")
            if let connection = self.movieOutput.connection(with: .video) {
                if connection.isVideoOrientationSupported { connection.videoOrientation = .portrait }
                if self.movieOutput.availableVideoCodecTypes.contains(.hevc) {
                    self.movieOutput.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: connection)
                }
            }
            self.movieOutput.startRecording(to: url, recordingDelegate: self)
            DispatchQueue.main.async { self.isRecording = true }
        }
    }

    func stopRecording() {
        queue.async {
            if self.movieOutput.isRecording { self.movieOutput.stopRecording() }
        }
    }

    func stopSession() {
        queue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput,
                    didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection],
                    error: Error?) {
        DispatchQueue.main.async { self.isRecording = false }
        guard FileManager.default.fileExists(atPath: outputFileURL.path) else {
            report("Запись не удалась")
            return
        }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                self.report("Нет доступа к «Фото» — разреши в Настройках")
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: outputFileURL)
            }) { ok, err in
                try? FileManager.default.removeItem(at: outputFileURL)
                self.report(ok ? "Видео сохранено в «Фото»" : "Ошибка сохранения: \(err?.localizedDescription ?? "")")
            }
        }
    }

    private func report(_ text: String) {
        DispatchQueue.main.async { self.message = text }
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}

// MARK: - Бегущий текст

struct HeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct PrompterView: View {
    let text: String
    let fontSize: Double
    let offset: CGFloat
    @Binding var contentHeight: CGFloat

    var body: some View {
        GeometryReader { geo in
            Text(text)
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundColor(.white)
                .lineSpacing(fontSize * 0.25)
                .shadow(color: .black, radius: 2)
                .frame(width: max(0, geo.size.width - 32), alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .background(GeometryReader { g in
                    Color.clear.preference(key: HeightKey.self, value: g.size.height)
                })
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .offset(y: -offset)
        }
        .clipped()
        .onPreferenceChange(HeightKey.self) { contentHeight = $0 }
    }
}

// MARK: - Экран съёмки

struct RecorderView: View {
    let script: String
    @Binding var fontSize: Double
    @Binding var speed: Double
    @Binding var useFront: Bool
    let countdownOn: Bool

    @Environment(\.dismiss) private var dismiss
    @StateObject private var camera = CameraManager()
    @State private var offset: CGFloat = 0
    @State private var contentHeight: CGFloat = 0
    @State private var scrolling = false
    @State private var countdown: Int?
    @State private var dragStart: CGFloat?

    private let tick = Timer.publish(every: 1.0 / 60.0, on: .main, in: .common).autoconnect()

    init(script: String, fontSize: Binding<Double>, speed: Binding<Double>, useFront: Binding<Bool>, countdownOn: Bool) {
        self.script = script
        self._fontSize = fontSize
        self._speed = speed
        self._useFront = useFront
        self.countdownOn = countdownOn
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(session: camera.session).ignoresSafeArea()

            VStack(spacing: 0) {
                prompter
                    .frame(height: UIScreen.main.bounds.height * 0.40)
                    .background(Color.black.opacity(0.45))
                    .overlay(alignment: .topTrailing) {
                        if !scrolling && countdown == nil {
                            Image(systemName: "pause.fill")
                                .foregroundColor(.white.opacity(0.7))
                                .padding(8)
                        }
                    }
                Spacer()
                controls
            }

            if let c = countdown {
                Text("\(c)")
                    .font(.system(size: 140, weight: .bold))
                    .foregroundColor(.white)
                    .shadow(radius: 12)
            }

            if let m = camera.message {
                Text(m)
                    .font(.headline)
                    .foregroundColor(.white)
                    .padding(.horizontal, 18).padding(.vertical, 12)
                    .background(Color.black.opacity(0.75))
                    .cornerRadius(14)
                    .transition(.opacity)
            }

            if camera.permissionDenied {
                VStack(spacing: 16) {
                    Text("Нет доступа к камере.\nОткрой Настройки → Суфлёр и включи Камеру и Микрофон.")
                        .multilineTextAlignment(.center)
                        .foregroundColor(.white)
                    Button("Закрыть") { dismiss() }
                        .buttonStyle(.borderedProminent)
                }
                .padding(24)
                .background(Color.black.opacity(0.85))
                .cornerRadius(16)
                .padding()
            }
        }
        .statusBarHidden()
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            camera.start(front: useFront)
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            camera.stopRecording()
            camera.stopSession()
        }
        .onReceive(tick) { _ in
            guard scrolling else { return }
            if offset < contentHeight {
                offset += CGFloat(speed) / 60.0
            } else {
                scrolling = false
            }
        }
        .onChange(of: camera.message) { value in
            guard value != nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                withAnimation { camera.message = nil }
            }
        }
    }

    private var prompter: some View {
        PrompterView(text: script, fontSize: fontSize, offset: offset, contentHeight: $contentHeight)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { offset = 0 }
            .onTapGesture { scrolling.toggle() }
            .gesture(
                DragGesture()
                    .onChanged { v in
                        if dragStart == nil { dragStart = offset }
                        offset = min(contentHeight, max(0, (dragStart ?? 0) - v.translation.height))
                    }
                    .onEnded { _ in dragStart = nil }
            )
    }

    private var controls: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "tortoise.fill")
                Slider(value: $speed, in: 5...150)
                Image(systemName: "hare.fill")
            }
            .foregroundColor(.white)

            HStack {
                roundButton("xmark") { dismiss() }
                    .disabled(camera.isRecording)
                    .opacity(camera.isRecording ? 0.3 : 1)
                Spacer()
                roundButton("textformat.size.smaller") { fontSize = max(18, fontSize - 2) }
                Spacer()
                recordButton
                Spacer()
                roundButton("textformat.size.larger") { fontSize = min(60, fontSize + 2) }
                Spacer()
                roundButton("arrow.triangle.2.circlepath.camera") {
                    useFront.toggle()
                    camera.switchCamera(front: useFront)
                }
                .disabled(camera.isRecording)
                .opacity(camera.isRecording ? 0.3 : 1)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 24)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom))
    }

    private func roundButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 48, height: 48)
                .background(Color.black.opacity(0.4))
                .clipShape(Circle())
        }
    }

    private var recordButton: some View {
        Button(action: toggleRecording) {
            ZStack {
                Circle().stroke(Color.white, lineWidth: 4).frame(width: 76, height: 76)
                RoundedRectangle(cornerRadius: camera.isRecording ? 6 : 31)
                    .fill(Color.red)
                    .frame(width: camera.isRecording ? 30 : 62, height: camera.isRecording ? 30 : 62)
                    .animation(.easeInOut(duration: 0.2), value: camera.isRecording)
            }
        }
    }

    private func toggleRecording() {
        if camera.isRecording {
            camera.stopRecording()
            scrolling = false
            return
        }
        guard countdown == nil else { return }
        if offset >= contentHeight { offset = 0 }
        if countdownOn { runCountdown(3) } else { begin() }
    }

    private func runCountdown(_ n: Int) {
        countdown = n
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            if n > 1 {
                runCountdown(n - 1)
            } else {
                countdown = nil
                begin()
            }
        }
    }

    private func begin() {
        camera.startRecording()
        scrolling = true
    }
}
