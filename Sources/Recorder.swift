import SwiftUI
import UIKit
import Combine

// MARK: - Бегущий текст

struct HeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct PrompterView: View {
    let text: String
    let fontSize: Double
    let weight: Font.Weight
    let color: Color
    let offset: CGFloat
    @Binding var contentHeight: CGFloat

    var body: some View {
        GeometryReader { geo in
            Text(text)
                .font(.system(size: fontSize, weight: weight))
                .foregroundColor(color)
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
    @AppStorage("script") private var script = defaultScript
    @AppStorage("scriptTitle") private var scriptTitle = "Без названия"
    @AppStorage("fontSize") private var fontSize: Double = 30
    @AppStorage("fontWeight") private var fontWeight = TextWeight.semibold.rawValue
    @AppStorage("textColor") private var textColor = "FFFFFF"
    @AppStorage("bgOpacity") private var bgOpacity: Double = 0.45
    @AppStorage("speed") private var speed: Double = 40
    @AppStorage("useFront") private var useFront = true
    @AppStorage("countdown") private var countdownOn = true

    @Environment(\.dismiss) private var dismiss
    @StateObject private var camera = CameraManager()
    @State private var offset: CGFloat = 0
    @State private var contentHeight: CGFloat = 0
    @State private var scrolling = false
    @State private var countdown: Int?
    @State private var dragStart: CGFloat?
    @State private var showLibrary = false

    private let tick = Timer.publish(every: 1.0 / 60.0, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(session: camera.session).ignoresSafeArea()

            VStack(spacing: 0) {
                prompter
                    .frame(height: UIScreen.main.bounds.height * 0.40)
                    .background(Color.black.opacity(bgOpacity))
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
        .sheet(isPresented: $showLibrary) {
            LibraryView { title, text in
                scriptTitle = title
                script = text
                offset = 0
                scrolling = false
            }
        }
    }

    private var prompter: some View {
        PrompterView(text: script,
                     fontSize: fontSize,
                     weight: TextWeight.from(fontWeight).weight,
                     color: Color(hex: textColor),
                     offset: offset,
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
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                roundButton("folder.fill") { showLibrary = true }
                    .disabled(camera.isRecording)
                    .opacity(camera.isRecording ? 0.3 : 1)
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
