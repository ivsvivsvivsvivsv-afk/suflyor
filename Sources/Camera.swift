import SwiftUI
import AVFoundation
import Photos
import UIKit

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

