import SwiftUI
import UIKit
import Combine

// MARK: - Бегущий текст

struct HeightsKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] = [:]
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue()) { $1 }
    }
}

struct PrompterView: View {
    let blocks: [ScriptBlock]
    let fontSize: Double
    let weight: Font.Weight
    let color: Color
    let offset: CGFloat
    @Binding var heights: [Int: CGFloat]
    @Binding var contentHeight: CGFloat

    var body: some View {
        GeometryReader { geo in
            VStack(alignment: .leading, spacing: 0) {
                ForEach(blocks) { b in
                    BlockView(block: b, fontSize: fontSize, weight: weight, color: color)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(GeometryReader { g in
                            Color.clear.preference(key: HeightsKey.self, value: [b.id: g.size.height])
                        })
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .frame(width: geo.size.width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .offset(y: -offset)
        }
        .clipped()
        .onPreferenceChange(HeightsKey.self) { h in
            heights = h
            contentHeight = h.values.reduce(0, +) + 12
        }
    }
}

// MARK: - Экран съёмки

struct RecorderView: View {
    @AppStorage("script") private var script = defaultScript
    @AppStorage("scriptTitle") private var scriptTitle = "Без названия"
    @AppStorage("fontSize") private var fontSize: Double = 30
    @AppStorage("fontWeight") private var fontWeight = TextWeight.semibold.rawValue
    @AppStorage("textColor") private var textColor = "FFFFFF"
    @AppStorage("bgOpacity") private var bgOpacity: Double = 0.45
    @AppStorage("speed") private var speed: Double = 40
    @AppStorage("useFront") private var useFront = true
    @AppStorage("countdown") private var countdownOn = true
    @AppStorage("camHeight") private var camHeight = 2160
    @AppStorage("camFps") private var camFps = 30
    @AppStorage("camHDR") private var camHDR = false
    @AppStorage("camStab") private var camStab = "standard"
    @AppStorage("camMirror") private var camMirror = false
    @AppStorage("monitorMode") private var monitorMode = true
    @AppStorage("remoteAction") private var remoteAction = "smart"
    @AppStorage("textFull") private var textFull = true
    @State private var lastRemotePress = Date.distantPast

    @ObservedObject private var shared = PrompterState.shared

    @State private var showCameraSettings = false
    @State private var focusPoint: CGPoint?
    @State private var focusToken = 0

    private var camSettings: CameraSettings {
        CameraSettings(height: camHeight, fps: camFps, hdr: camHDR, stabilization: camStab, mirrorFront: camMirror)
    }

    @Environment(\.dismiss) private var dismiss
    @StateObject private var camera = CameraManager()
    @State private var offset: CGFloat = 0
    @State private var contentHeight: CGFloat = 0
    @State private var blocks: [ScriptBlock] = []
    @State private var heights: [Int: CGFloat] = [:]
    @State private var scrolling = false
    @State private var countdown: Int?
    @State private var dragStart: CGFloat?
    @State private var showLibrary = false

    /// Текст уходит на внешний монитор, на телефоне остаётся только камера
    private var onMonitor: Bool { monitorMode && shared.externalSize != nil }

    private let tick = Timer.publish(every: 1.0 / 60.0, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(
                session: camera.session,
                onTap: { layerPoint, devicePoint, long in
                    camera.focus(at: devicePoint, lock: long)
                    focusPoint = layerPoint
                    focusToken += 1
                    let token = focusToken
                    if !long {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            if focusToken == token { focusPoint = nil }
                        }
                    }
                },
                onPinchBegan: { camera.pinchBegan() },
                onPinch: { camera.pinchChanged($0) }
            )
            .overlay {
                if let p = focusPoint {
                    ZStack {
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(Color.yellow, lineWidth: 1.5)
                            .frame(width: 80, height: 80)
                            .position(p)
                        if camera.locked {
                            Text("ФИКС. ЭКСПОЗИЦИЯ/ФОКУС")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(.black)
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(Color.yellow)
                                .cornerRadius(4)
                                .position(x: p.x, y: max(20, p.y - 58))
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
            .ignoresSafeArea()

            VStack(spacing: 0) {
                prompter
                    .frame(height: textFull ? nil : UIScreen.main.bounds.height * 0.40)
                    .frame(maxHeight: textFull ? .infinity : nil)
                    .background(Color.black.opacity(textFull ? max(bgOpacity, 0.85) : bgOpacity))
                    .overlay(alignment: .topTrailing) {
                        if !scrolling && countdown == nil {
                            Image(systemName: "pause.fill")
                                .foregroundColor(.white.opacity(0.7))
                                .padding(8)
                        }
                    }
                    // Текст остаётся «в раскладке» (телефон считает по нему строки), но не виден
                    .opacity(onMonitor ? 0 : 1)
                    .allowsHitTesting(!onMonitor)
                if !textFull || onMonitor { Spacer() }
                controls
            }

            if monitorMode {
                VStack {
                    Text(monitorBadge)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Color.black.opacity(0.55))
                        .clipShape(Capsule())
                    Spacer()
                }
                .padding(.top, 8)
                .allowsHitTesting(false)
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
        .background(RemoteKeys(onPress: remotePress, onRaw: { noteKey($0) }))
        .background(ExternalAccessoryHost(enabled: monitorMode))
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            camera.start(front: useFront, settings: camSettings)
            shared.recorderOpen = true
            syncShared()
        }
        .onChange(of: camSettings) { camera.update(settings: $0) }
        .onAppear { setBlocks(parseScript(script)) }
        .onChange(of: script) { setBlocks(parseScript($0)) }
        .sheet(isPresented: $showCameraSettings) {
            CameraSettingsSheet(camera: camera)
        }
        .onDisappear {
            shared.recorderOpen = false
            UIApplication.shared.isIdleTimerDisabled = false
            camera.stopRecording()
            camera.stopSession()
        }
        .onReceive(tick) { _ in
            syncShared()
            guard scrolling else { return }
            if offset < contentHeight {
                // Строки с пометками (не для чтения вслух) пролетают в 4 раза быстрее
                let factor: Double = isMarkerAtReadingLine() ? 4 : 1
                offset += CGFloat(speed * factor) / 60.0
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
        .sheet(isPresented: $showLibrary) {
            LibraryView { title, text in
                scriptTitle = title
                script = text
                offset = 0
                scrolling = false
            }
        }
    }

    private func setBlocks(_ new: [ScriptBlock]) {
        blocks = new
        shared.blocks = new
    }

    /// Передаём состояние на внешний монитор, только если что-то изменилось
    private func syncShared() {
        if shared.offset != offset { shared.offset = offset }
        if shared.fontSize != fontSize { shared.fontSize = fontSize }
        let w = TextWeight.from(fontWeight).weight
        if shared.weight != w { shared.weight = w }
        let c = Color(hex: textColor)
        if shared.color != c { shared.color = c }
    }

    private var monitorBadge: String {
        let size = shared.externalSize.map { "есть \(Int($0.width))×\(Int($0.height))" } ?? "не найден"
        return "Монитор: \(size) · iOS \(UIDevice.current.systemVersion) · пульт: \(shared.lastKey)"
    }

    private func noteKey(_ name: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        shared.lastKey = "\(name) \(f.string(from: Date()))"
    }

    /// Кнопка пульта. Режим «умный»: первое нажатие — старт записи и текста,
    /// дальше каждое нажатие — пауза/продолжение текста, два быстрых нажатия — стоп записи.
    private func remotePress() {
        let now = Date()
        let quickSecond = now.timeIntervalSince(lastRemotePress) < 0.8
        lastRemotePress = now
        switch remoteAction {
        case "record":
            toggleRecording()
        case "pause":
            togglePause()
        default:
            if countdown != nil { return }
            if !camera.isRecording {
                toggleRecording()
            } else if quickSecond {
                camera.stopRecording()
                scrolling = false
            } else {
                togglePause()
            }
        }
    }

    private func togglePause() {
        if offset >= contentHeight { offset = 0 }
        scrolling.toggle()
    }

    private func isMarkerAtReadingLine() -> Bool {
        let y = offset + 24
        var acc: CGFloat = 12
        for b in blocks {
            let h = heights[b.id] ?? 0
            if y < acc + h { return b.kind != .spoken && b.kind != .gap }
            acc += h
        }
        return false
    }

    private var prompter: some View {
        PrompterView(blocks: blocks,
                     fontSize: fontSize,
                     weight: TextWeight.from(fontWeight).weight,
                     color: Color(hex: textColor),
                     offset: offset,
                     heights: $heights,
                     contentHeight: $contentHeight)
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
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Button { showCameraSettings = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "slider.horizontal.3")
                        Text(camera.activeLabel.isEmpty ? "Камера" : camera.activeLabel)
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .background(Color.black.opacity(0.45))
                    .clipShape(Capsule())
                }
                .disabled(camera.isRecording)
                .opacity(camera.isRecording ? 0.4 : 1)

                Spacer()

                ForEach(camera.lenses, id: \.self) { lens in
                    let active = activeLens == lens
                    Button { camera.setZoom(lens) } label: {
                        Text(active ? zoomLabel(camera.zoom) : zoomLabel(lens, short: true))
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(active ? .yellow : .white)
                            .frame(width: active ? 42 : 34, height: active ? 42 : 34)
                            .background(Color.black.opacity(0.5))
                            .clipShape(Circle())
                    }
                }

                Spacer()

                if camera.hasTorch {
                    Button { camera.setTorch(!camera.torchOn) } label: {
                        Image(systemName: camera.torchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(camera.torchOn ? .yellow : .white)
                            .frame(width: 38, height: 38)
                            .background(Color.black.opacity(0.45))
                            .clipShape(Circle())
                    }
                }
            }

            HStack(spacing: 10) {
                Image(systemName: "sun.min.fill")
                Slider(value: Binding(
                    get: { camera.exposureBias },
                    set: { camera.exposureBias = $0; camera.setBias($0) }
                ), in: camera.biasRange)
                Image(systemName: "sun.max.fill")
                Button("0") {
                    camera.exposureBias = 0
                    camera.setBias(0)
                }
                .font(.system(size: 13, weight: .bold))
                .frame(width: 30, height: 30)
                .background(Color.black.opacity(0.45))
                .clipShape(Circle())
            }
            .foregroundColor(.white)

            HStack(spacing: 10) {
                roundButton("folder.fill") { showLibrary = true }
                    .disabled(camera.isRecording)
                    .opacity(camera.isRecording ? 0.3 : 1)
                if onMonitor {
                    roundButton(scrolling ? "pause.fill" : "play.fill") { togglePause() }
                    roundButton("backward.end.fill") { offset = 0; scrolling = false }
                }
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
                roundButton("textformat.size.larger") { fontSize = min(72, fontSize + 2) }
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

    private var activeLens: CGFloat? {
        camera.lenses.last(where: { $0 <= camera.zoom + 0.05 }) ?? camera.lenses.first
    }

    private func zoomLabel(_ value: CGFloat, short: Bool = false) -> String {
        let rounded = (value * 10).rounded() / 10
        let text = rounded == rounded.rounded() ? String(format: "%.0f", rounded) : String(format: "%.1f", rounded)
        return short ? text : text + "×"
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
        camera.takeTitle = scriptTitle
        camera.startRecording()
        scrolling = true
    }
}
