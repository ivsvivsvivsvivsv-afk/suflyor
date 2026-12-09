import SwiftUI
import AVFoundation
import Photos
import UIKit

// MARK: - Настройки камеры

struct CameraSettings: Equatable {
    var height: Int          // 2160 / 1080 / 720
    var fps: Int             // 24 / 30 / 60
    var hdr: Bool
    var stabilization: String // off / standard / cinematic / extended
    var mirrorFront: Bool
}

func resolutionLabel(_ h: Int) -> String {
    switch h {
    case 2160: return "4K"
    case 1080: return "HD 1080p"
    default: return "720p"
    }
}

// MARK: - Камера

final class CameraManager: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate {
    let session = AVCaptureSession()
    private let movieOutput = AVCaptureMovieFileOutput()
    private let queue = DispatchQueue(label: "suflyor.camera")
    private var hasAudio = false
    private var device: AVCaptureDevice?
    private var isFront = true
    private var settings = CameraSettings(height: 2160, fps: 30, hdr: false, stabilization: "standard", mirrorFront: false)
    private var baseZoom: CGFloat = 1
    private var pinchStart: CGFloat = 1

    @Published var isRecording = false
    /// Название текста суфлёра — попадает в имя файла при отправке на сервер
    var takeTitle = "Без названия"
    @Published var message: String?
    @Published var permissionDenied = false
    @Published var supportedFps: [Int: Set<Int>] = [:]
    @Published var hdrAvailable: [Int: Set<Int>] = [:]
    @Published var activeLabel = ""
    @Published var lenses: [CGFloat] = []
    @Published var zoom: CGFloat = 1
    @Published var hasTorch = false
    @Published var torchOn = false
    @Published var exposureBias: Float = 0
    @Published var biasRange: ClosedRange<Float> = -2...2
    @Published var locked = false

    // MARK: Запуск

    func start(front: Bool, settings: CameraSettings) {
        Task {
            let video = await AVCaptureDevice.requestAccess(for: .video)
            let audio = await AVCaptureDevice.requestAccess(for: .audio)
            guard video else {
                await MainActor.run { self.permissionDenied = true }
                return
            }
            queue.async {
                self.hasAudio = audio
                self.isFront = front
                self.settings = settings
                self.configure()
                if !self.session.isRunning { self.session.startRunning() }
            }
        }
    }

    func switchCamera(front: Bool) {
        queue.async {
            self.isFront = front
            self.configure()
        }
    }

    func update(settings: CameraSettings) {
        queue.async {
            guard settings != self.settings else { return }
            self.settings = settings
            self.configure()
        }
    }

    private func pickDevice() -> AVCaptureDevice? {
        if isFront {
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
        let types: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
        for t in types {
            if let d = AVCaptureDevice.default(t, for: .video, position: .back) { return d }
        }
        return nil
    }

    private func withLock(_ body: (AVCaptureDevice) -> Void) {
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        body(d)
        d.unlockForConfiguration()
    }

    private func configure() {
        session.beginConfiguration()
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        if session.canSetSessionPreset(.inputPriority) { session.sessionPreset = .inputPriority }
        for input in session.inputs { session.removeInput(input) }

        guard let dev = pickDevice(),
              let input = try? AVCaptureDeviceInput(device: dev),
              session.canAddInput(input) else {
            session.commitConfiguration()
            report("Не удалось включить камеру")
            return
        }
        session.addInput(input)
        device = dev

        if hasAudio,
           let mic = AVCaptureDevice.default(for: .audio),
           let micInput = try? AVCaptureDeviceInput(device: mic),
           session.canAddInput(micInput) {
            session.addInput(micInput)
        }
        if !session.outputs.contains(movieOutput), session.canAddOutput(movieOutput) {
            session.addOutput(movieOutput)
        }

        // Что умеет эта камера
        var fpsMap: [Int: Set<Int>] = [:]
        var hdrMap: [Int: Set<Int>] = [:]
        for h in [2160, 1080, 720] {
            for f in [24, 30, 60] {
                if !formats(dev, height: h, fps: f, hdr: false).isEmpty { fpsMap[h, default: []].insert(f) }
                if !formats(dev, height: h, fps: f, hdr: true).isEmpty { hdrMap[h, default: []].insert(f) }
            }
        }

        let applied = applyFormat(dev)
        if applied == nil, session.canSetSessionPreset(.high) { session.sessionPreset = .high }
        let lensList = configureLenses(dev)

        if let c = movieOutput.connection(with: .video) {
            if c.isVideoOrientationSupported { c.videoOrientation = .portrait }
            if c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = stabilizationMode(for: dev.activeFormat) }
            if c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = isFront && settings.mirrorFront
            }
        }
        session.commitConfiguration()

        let label: String
        if case let (h, f, hdr)? = applied {
            label = "\(h == 2160 ? "4K" : (h == 1080 ? "HD" : "720p")) · \(f)" + (hdr ? " · HDR" : "")
        } else {
            label = "Авто"
        }
        let minB = max(-3, dev.minExposureTargetBias)
        let maxB = min(3, dev.maxExposureTargetBias)
        let torch = dev.hasTorch
        let front = isFront
        DispatchQueue.main.async {
            self.supportedFps = fpsMap
            self.hdrAvailable = hdrMap
            self.activeLabel = label
            self.lenses = front ? [] : lensList
            self.zoom = 1
            self.hasTorch = torch
            self.torchOn = false
            self.exposureBias = 0
            if minB < maxB { self.biasRange = minB...maxB }
            self.locked = false
        }
    }

    // MARK: Формат (разрешение, кадры, HDR)

    private func formats(_ device: AVCaptureDevice, height: Int, fps: Int, hdr: Bool) -> [AVCaptureDevice.Format] {
        device.formats.filter { f in
            let dim = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            guard Int(dim.height) == height, Int(dim.width) == height * 16 / 9 else { return false }
            guard f.videoSupportedFrameRateRanges.contains(where: {
                $0.minFrameRate <= Double(fps) && $0.maxFrameRate >= Double(fps)
            }) else { return false }
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            if hdr {
                return f.supportedColorSpaces.contains(.HLG_BT2020)
                    && sub == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            }
            return sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        }
        .sorted { a, b in (a.isVideoBinned ? 1 : 0) < (b.isVideoBinned ? 1 : 0) }
    }

    private func applyFormat(_ dev: AVCaptureDevice) -> (Int, Int, Bool)? {
        var candidates: [(Int, Int, Bool)] = []
        let heights = [settings.height] + [2160, 1080, 720].filter { $0 < settings.height }
        let rates = [settings.fps] + [60, 30, 24].filter { $0 < settings.fps }
        for h in heights {
            for f in rates {
                if settings.hdr { candidates.append((h, f, true)) }
                candidates.append((h, f, false))
            }
        }
        for (h, f, hdr) in candidates {
            guard let format = formats(dev, height: h, fps: f, hdr: hdr).first else { continue }
            guard (try? dev.lockForConfiguration()) != nil else { continue }
            dev.activeFormat = format
            let duration = CMTime(value: 1, timescale: CMTimeScale(f))
            dev.activeVideoMinFrameDuration = duration
            dev.activeVideoMaxFrameDuration = duration
            if hdr {
                dev.activeColorSpace = .HLG_BT2020
            } else if format.supportedColorSpaces.contains(.sRGB) {
                dev.activeColorSpace = .sRGB
            }
            dev.unlockForConfiguration()
            return (h, f, hdr)
        }
        return nil
    }

    private func stabilizationMode(for format: AVCaptureDevice.Format) -> AVCaptureVideoStabilizationMode {
        let wanted: AVCaptureVideoStabilizationMode
        switch settings.stabilization {
        case "off": wanted = .off
        case "cinematic": wanted = .cinematic
        case "extended": wanted = .cinematicExtended
        default: wanted = .standard
        }
        if wanted == .off || format.isVideoStabilizationModeSupported(wanted) { return wanted }
        if format.isVideoStabilizationModeSupported(.cinematic) { return .cinematic }
        return format.isVideoStabilizationModeSupported(.standard) ? .standard : .auto
    }

    // MARK: Объективы и зум

    private func configureLenses(_ dev: AVCaptureDevice) -> [CGFloat] {
        var list: [CGFloat] = [1]
        var base: CGFloat = 1
        if dev.isVirtualDevice {
            let switches = dev.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
            let hasUltraWide = dev.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera }
            if hasUltraWide {
                base = switches.first ?? 2
                list = [1 / base, 1] + switches.dropFirst().map { $0 / base }
            } else {
                list = [1] + switches
            }
        }
        let maxDisplay = min(dev.maxAvailableVideoZoomFactor, base * 10) / base
        if !list.contains(where: { abs($0 - 2) < 0.15 }) && maxDisplay >= 2 { list.append(2) }
        list.sort()
        baseZoom = base
        if (try? dev.lockForConfiguration()) != nil {
            dev.videoZoomFactor = max(dev.minAvailableVideoZoomFactor, min(base, dev.maxAvailableVideoZoomFactor))
            dev.unlockForConfiguration()
        }
        return list
    }

    func setZoom(_ display: CGFloat, animated: Bool = true) {
        let base = baseZoom
        queue.async {
            var result: CGFloat = 1
            self.withLock { d in
                let upper = min(d.maxAvailableVideoZoomFactor, base * 10)
                let factor = min(max(display * base, d.minAvailableVideoZoomFactor), upper)
                if animated {
                    d.ramp(toVideoZoomFactor: factor, withRate: 10)
                } else {
                    d.videoZoomFactor = factor
                }
                result = factor / base
            }
            DispatchQueue.main.async { self.zoom = result }
        }
    }

    func pinchBegan() { pinchStart = zoom }

    func pinchChanged(_ scale: CGFloat) {
        guard !isFront else { return }
        setZoom(pinchStart * scale, animated: false)
    }

    // MARK: Фокус, экспозиция, фонарик

    func focus(at point: CGPoint, lock: Bool) {
        queue.async {
            self.withLock { d in
                if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = point }
                let fm: AVCaptureDevice.FocusMode = lock ? .autoFocus : .continuousAutoFocus
                if d.isFocusModeSupported(fm) { d.focusMode = fm }
                if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = point }
                let em: AVCaptureDevice.ExposureMode = lock ? .autoExpose : .continuousAutoExposure
                if d.isExposureModeSupported(em) { d.exposureMode = em }
                d.setExposureTargetBias(0, completionHandler: nil)
            }
            DispatchQueue.main.async {
                self.exposureBias = 0
                self.locked = lock
            }
        }
    }

    func setBias(_ value: Float) {
        queue.async {
            self.withLock { d in
                let v = min(max(value, d.minExposureTargetBias), d.maxExposureTargetBias)
                d.setExposureTargetBias(v, completionHandler: nil)
            }
        }
    }

    func setTorch(_ on: Bool) {
        queue.async {
            var ok = false
            self.withLock { d in
                guard d.hasTorch, d.isTorchModeSupported(on ? .on : .off) else { return }
                d.torchMode = on ? .on : .off
                ok = true
            }
            if ok { DispatchQueue.main.async { self.torchOn = on } }
        }
    }

    // MARK: Запись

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
        // Копия для отправки на сервер — до того, как временный файл будет удалён
        let queued = Uploader.shared.enqueueRecording(file: outputFileURL, title: takeTitle)
        let suffix = queued ? " и поставлено на отправку" : ""
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                try? FileManager.default.removeItem(at: outputFileURL)
                self.report(queued ? "Нет доступа к «Фото». Видео поставлено на отправку" : "Нет доступа к «Фото» — разреши в Настройках")
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: outputFileURL)
            }) { ok, err in
                try? FileManager.default.removeItem(at: outputFileURL)
                self.report(ok ? "Видео сохранено в «Фото»\(suffix)" : "Ошибка сохранения: \(err?.localizedDescription ?? "")\(suffix)")
            }
        }
    }

    private func report(_ text: String) {
        DispatchQueue.main.async { self.message = text }
    }
}

// MARK: - Превью с жестами (тап — фокус, долгое нажатие — фиксация, щипок — зум)

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    var onTap: (CGPoint, CGPoint, Bool) -> Void = { _, _, _ in }
    var onPinchBegan: () -> Void = {}
    var onPinch: (CGFloat) -> Void = { _ in }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    final class Coordinator: NSObject {
        var parent: CameraPreview
        weak var view: PreviewView?
        init(_ parent: CameraPreview) { self.parent = parent }

        @objc func tap(_ g: UITapGestureRecognizer) {
            handle(g.location(in: view), long: false)
        }

        @objc func longPress(_ g: UILongPressGestureRecognizer) {
            if g.state == .began { handle(g.location(in: view), long: true) }
        }

        @objc func pinch(_ g: UIPinchGestureRecognizer) {
            switch g.state {
            case .began: parent.onPinchBegan()
            case .changed: parent.onPinch(g.scale)
            default: break
            }
        }

        private func handle(_ point: CGPoint, long: Bool) {
            guard let v = view else { return }
            let devicePoint = v.previewLayer.captureDevicePointConverted(fromLayerPoint: point)
            parent.onTap(point, devicePoint, long)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        context.coordinator.view = view
        view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap(_:))))
        let long = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.longPress(_:)))
        long.minimumPressDuration = 0.6
        view.addGestureRecognizer(long)
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pinch(_:))))
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        context.coordinator.parent = self
    }
}

// MARK: - Панель настроек камеры

struct CameraSettingsSheet: View {
    @ObservedObject var camera: CameraManager
    @Environment(\.dismiss) private var dismiss
    @AppStorage("camHeight") private var height = 2160
    @AppStorage("camFps") private var fps = 30
    @AppStorage("camHDR") private var hdr = false
    @AppStorage("camStab") private var stab = "standard"
    @AppStorage("camMirror") private var mirror = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach([2160, 1080, 720], id: \.self) { h in
                        Button { height = h } label: {
                            HStack {
                                Text(resolutionLabel(h)).foregroundColor(.primary)
                                Spacer()
                                if height == h { Image(systemName: "checkmark") }
                            }
                        }
                        .disabled(camera.supportedFps[h] == nil)
                    }
                } header: {
                    Text("Разрешение")
                } footer: {
                    Text("Серые пункты эта камера не поддерживает.")
                }

                Section("Кадров в секунду") {
                    ForEach([24, 30, 60], id: \.self) { f in
                        Button { fps = f } label: {
                            HStack {
                                Text("\(f) кадров/с").foregroundColor(.primary)
                                Spacer()
                                if fps == f { Image(systemName: "checkmark") }
                            }
                        }
                        .disabled(!(camera.supportedFps[height]?.contains(f) ?? false))
                    }
                }

                Section {
                    Toggle("HDR-видео", isOn: $hdr)
                        .disabled(!(camera.hdrAvailable[height]?.contains(fps) ?? false))
                    Picker("Стабилизация", selection: $stab) {
                        Text("Выкл").tag("off")
                        Text("Стандарт").tag("standard")
                        Text("Кино").tag("cinematic")
                        Text("Кино+ (сильная)").tag("extended")
                    }
                    Toggle("Отзеркаливать фронтальную в записи", isOn: $mirror)
                } footer: {
                    Text("Сейчас пишется: \(camera.activeLabel). Если выбранное недоступно, суфлёр сам берёт ближайшее лучшее.")
                }
            }
            .navigationTitle("Камера")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
