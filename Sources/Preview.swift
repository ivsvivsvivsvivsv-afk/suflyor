import SwiftUI

// Служебный экран: приложение запускается с аргументом «-previewMode marked|plain»,
// облачная сборка делает с него скриншот. В обычной работе не используется.

let previewMarked = """
[ХУК: Платный суфлёр? Я собрал свой]
Я начал снимать очень много Reels, и мне понадобился суфлёр.

[ЭКРАН 1]
Я полез в App Store. Бесплатные суфлёры — полное *говнище*, а платные просят подписку.

[ЭКРАН 2 ПОЛОВИНА]
[КАМЕРА]
С помощью *Claude Code* я собрал свой собственный суфлёр за один вечер.
[КОНЕЦ РИЛСА]
"""

let previewPlain = """
Привет! Это обычный текст без пометок.

Он выглядит так же, как и раньше: крупные строки, пустая строка между абзацами, звёздочки * в таком тексте тоже не нужны.

Ещё один абзац, чтобы было видно прокрутку.
"""

struct PreviewScreen: View {
    let mode: String
    @State private var heights: [Int: CGFloat] = [:]
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(colors: [Color(hex: "3A4A5A"), Color(hex: "1B232B")],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            PrompterView(blocks: parseScript(mode == "marked" ? previewMarked : previewPlain),
                         fontSize: 30,
                         weight: .semibold,
                         color: .white,
                         offset: CGFloat(UserDefaults.standard.double(forKey: "previewOffset")),
                         heights: $heights,
                         contentHeight: $contentHeight)
                .frame(height: UIScreen.main.bounds.height * 0.62)
                .background(Color.black.opacity(0.45))
                .padding(.top, 50)
        }
    }
}


/// Что видит внешний монитор: проверка масштаба и поворота
struct MonitorPreview: View {
    var body: some View {
        let ud = UserDefaults.standard
        let w = CGFloat(ud.double(forKey: "previewMonitorW"))
        let h = CGFloat(ud.double(forKey: "previewMonitorH"))
        ExternalPrompterView()
            .frame(width: w > 0 ? w : 270, height: h > 0 ? h : 480)
            .border(Color.gray)
            .onAppear {
                let s = PrompterState.shared
                s.blocks = parseScript(previewMarked)
                s.fontSize = 30
                s.weight = .semibold
                s.color = .white
                s.offset = 0
                s.recorderOpen = true
            }
    }
}
