import SwiftUI
import UIKit
import AVKit
import AVFoundation
import UserNotifications

// MARK: - Общее состояние бегущего текста (телефон → внешний монитор)

@MainActor
final class PrompterState: ObservableObject {
    static let shared = PrompterState()

    @Published var blocks: [ScriptBlock] = []
    @Published var offset: CGFloat = 0
    @Published var fontSize: Double = 30
    @Published var weight: Font.Weight = .semibold
    @Published var color: Color = .white
    @Published var recorderOpen = false
    /// Размер внешнего экрана; nil — внешнего экрана нет
    @Published var externalSize: CGSize?
    /// Последнее нажатие кнопки пульта — для проверки на месте
    @Published var lastKey = "—"
}

// MARK: - Внешний экран (AirPlay / кабель)

@MainActor
final class ExternalDisplay {
    static let shared = ExternalDisplay()

    private var scene: UIWindowScene?
    private var window: UIWindow?

    private var wantsContent: Bool {
        UserDefaults.standard.object(forKey: "monitorMode") as? Bool ?? true
    }

    func connect(_ scene: UIWindowScene) {
        self.scene = scene
        PrompterState.shared.externalSize = scene.screen.bounds.size
        refresh()
    }

    func disconnect(_ scene: UIScene) {
        guard self.scene === scene else { return }
        window?.isHidden = true
        window = nil
        self.scene = nil
        PrompterState.shared.externalSize = nil
    }

    /// Вызывается при смене переключателя «Текст на внешнем мониторе»
    func refresh() {
        guard let scene else { return }
        if wantsContent {
            if window == nil {
                let w = UIWindow(windowScene: scene)
                let host = UIHostingController(rootView: ExternalPrompterView())
                host.view.backgroundColor = .black
                w.rootViewController = host
                w.isHidden = false
                window = w
            }
        } else {
            window?.isHidden = true
            window = nil
        }
    }
}

@objc(ExternalSceneDelegate)
final class ExternalSceneDelegate: UIResponder, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let ws = scene as? UIWindowScene else { return }
        ExternalDisplay.shared.connect(ws)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        ExternalDisplay.shared.disconnect(scene)
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        _ = Uploader.shared          // фоновая сессия должна подняться при любом запуске
        return true
    }

    /// Система будит приложение, когда фоновая отправка закончилась
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        Uploader.shared.backgroundCompletion = completionHandler
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let role = connectingSceneSession.role
        let config = UISceneConfiguration(name: nil, sessionRole: role)
        if role.rawValue.contains("ExternalDisplay") {
            config.delegateClass = ExternalSceneDelegate.self
        }
        return config
    }
}

// iOS 27 и новее: внешний экран подключается только после регистрации «аксессуара сцены».
// На iOS 16–26 сцена приходит сама (см. AppDelegate выше).
struct ExternalAccessoryHost: UIViewControllerRepresentable {
    var enabled: Bool

    final class Controller: UIViewController {
        #if compiler(>=6.4)
        private var registration: AnyObject?

        func setEnabled(_ on: Bool) {
            if #available(iOS 27.0, *) {
                (registration as? UISceneAccessoryRegistration)?.isEnabled = on
            }
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            if #available(iOS 27.0, *) {
                let configuration = UISceneConfiguration()
                configuration.delegateClass = ExternalSceneDelegate.self
                let accessory = UISceneAccessory.externalNonInteractive(sceneConfiguration: configuration)
                registration = registerSceneAccessory(accessory)
            }
        }
        #else
        func setEnabled(_ on: Bool) {}
        #endif
    }

    func makeUIViewController(context: Context) -> Controller {
        let c = Controller()
        c.view.isUserInteractionEnabled = false
        return c
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.setEnabled(enabled)
    }
}

// MARK: - Что показывается на внешнем мониторе

struct ExternalPrompterView: View {
    @ObservedObject private var s = PrompterState.shared
    @AppStorage("monitorRotation") private var rotation = 0

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                if s.recorderOpen {
                    let swap = rotation == 90 || rotation == 270
                    let w = swap ? geo.size.height : geo.size.width
                    let h = swap ? geo.size.width : geo.size.height
                    // Текст рисуется в ширине экрана телефона и масштабируется,
                    // поэтому строки и пометки совпадают с тем, что считает телефон.
                    let virtualW = max(UIScreen.main.bounds.width, 1)
                    let scale = w / virtualW
                    PrompterView(blocks: s.blocks,
                                 fontSize: s.fontSize,
                                 weight: s.weight,
                                 color: s.color,
                                 offset: s.offset,
                                 heights: .constant([:]),
                                 contentHeight: .constant(0))
                        .frame(width: virtualW, height: h / scale)
                        .scaleEffect(scale, anchor: .center)
                        .frame(width: w, height: h)
                        .rotationEffect(.degrees(Double(rotation)))
                } else {
                    Text("Суфлёр\nоткрой камеру на айфоне")
                        .font(.system(size: 22, weight: .semibold))
                        .multilineTextAlignment(.center)
                        .foregroundColor(.white.opacity(0.6))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
        .background(Color.black)
    }
}

// MARK: - Кнопки пульта (громкость, Action, Camera Control, AirPods)

struct RemoteKeys: UIViewRepresentable {
    /// Любая кнопка пульта (у пульта кнопка одна) — одно действие
    var onPress: () -> Void
    /// Сырые события кнопки — для строки проверки на экране
    var onRaw: (String) -> Void

    final class Coordinator {
        var press: () -> Void = {}
        var raw: (String) -> Void = { _ in }
        var interaction: AnyObject?
        var volumeObserver: NSKeyValueObservation?
        var lastVolume: Float = AVAudioSession.sharedInstance().outputVolume
        var lastFire = Date.distantPast

        /// Не даём одному нажатию сработать дважды (событие кнопки + изменение громкости)
        func fire() {
            let now = Date()
            guard now.timeIntervalSince(lastFire) > 0.15 else { return }
            lastFire = now
            DispatchQueue.main.async { self.press() }
        }

        func note(_ text: String) {
            DispatchQueue.main.async { self.raw(text) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let c = context.coordinator
        c.press = onPress
        c.raw = onRaw

        if #available(iOS 17.2, *) {
            let handler: (AVCaptureEvent) -> Void = { [weak c] event in
                switch event.phase {
                case .began:
                    c?.note("нажата")
                    c?.fire()
                case .ended:
                    c?.note("отпущена")
                default:
                    c?.note("отмена")
                }
            }
            let interaction = AVCaptureEventInteraction(primary: handler, secondary: handler)
            view.addInteraction(interaction)
            c.interaction = interaction
        }

        // Запасной путь: пульт, который меняет громкость телефона
        c.volumeObserver = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak c] _, change in
            guard let c, let new = change.newValue else { return }
            c.lastVolume = new
            c.note("громкость")
            c.fire()
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.press = onPress
        context.coordinator.raw = onRaw
    }
}
