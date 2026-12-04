import SwiftUI

// MARK: - Пометки для монтажа в тексте
// Строка целиком в [скобках] — подсказка для завода, вслух не читается.
// *слово* внутри обычной строки — подчёркнутое слово, звёздочки не показываются.

enum BlockKind { case spoken, hint, screen, end, gap }

struct ScriptBlock: Identifiable {
    let id: Int
    let kind: BlockKind
    let text: String
}

func parseScript(_ script: String) -> [ScriptBlock] {
    var out: [ScriptBlock] = []
    let lines = script.components(separatedBy: "\n")
    for (i, raw) in lines.enumerated() {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty {
            out.append(ScriptBlock(id: i, kind: .gap, text: ""))
        } else if line.count >= 2 && line.hasPrefix("[") && line.hasSuffix("]") {
            let inner = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            let up = inner.uppercased()
            if up.hasPrefix("КОНЕЦ РИЛСА") {
                out.append(ScriptBlock(id: i, kind: .end, text: inner))
            } else if up.hasPrefix("ЭКРАН") {
                out.append(ScriptBlock(id: i, kind: .screen, text: inner))
            } else {
                out.append(ScriptBlock(id: i, kind: .hint, text: inner))
            }
        } else {
            out.append(ScriptBlock(id: i, kind: .spoken, text: line))
        }
    }
    return out
}

func spokenText(_ s: String) -> Text {
    let parts = s.components(separatedBy: "*")
    // нечётное число звёздочек — разметка сломана, просто убираем их
    if parts.count % 2 == 0 { return Text(s.replacingOccurrences(of: "*", with: "")) }
    var result = Text("")
    for (i, p) in parts.enumerated() where !p.isEmpty {
        result = result + (i % 2 == 1 ? Text(p).underline() : Text(p))
    }
    return result
}

struct BlockView: View {
    let block: ScriptBlock
    let fontSize: Double
    let weight: Font.Weight
    let color: Color

    var body: some View {
        switch block.kind {
        case .gap:
            Color.clear.frame(height: fontSize * 0.6)

        case .spoken:
            spokenText(block.text)
                .font(.system(size: fontSize, weight: weight))
                .foregroundColor(color)
                .lineSpacing(fontSize * 0.25)
                .shadow(color: .black, radius: 2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, fontSize * 0.25)

        case .hint:
            Text(block.text)
                .font(.system(size: fontSize * 0.5, weight: .medium))
                .foregroundColor(Color.gray.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, fontSize * 0.15)

        case .screen:
            HStack(spacing: 6) {
                Image(systemName: "record.circle")
                    .foregroundColor(.red)
                Text(block.text)
                    .foregroundColor(Color.white.opacity(0.9))
            }
            .font(.system(size: fontSize * 0.6, weight: .bold))
            .padding(.vertical, fontSize * 0.2)

        case .end:
            VStack(spacing: 6) {
                Rectangle().fill(Color.yellow).frame(height: 3)
                Text(block.text)
                    .font(.system(size: fontSize * 0.7, weight: .heavy))
                    .foregroundColor(.yellow)
                    .frame(maxWidth: .infinity)
                Rectangle().fill(Color.yellow).frame(height: 3)
            }
            .padding(.vertical, fontSize * 0.4)
        }
    }
}
