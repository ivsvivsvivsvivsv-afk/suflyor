import SwiftUI
import CryptoKit

// Служебная самопроверка отправки: запускается только с аргументом «-uploadSelfTest 1»
// (облачная сборка гоняет её против тестового приёмника на том же компьютере).
// Настоящие логин и пароль сюда не попадают.

struct UploadSelfTestView: View {
    @ObservedObject private var up = Uploader.shared
    @State private var log = "Самопроверка отправки…"

    var body: some View {
        ScrollView {
            Text(log)
                .font(.system(size: 12, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .task { await run() }
    }

    private func makeFile(_ name: String, mb: Int) -> (URL, String) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: url)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let h = try! FileHandle(forWritingTo: url)
        var hasher = SHA256()
        var block = Data(count: 1 << 20)
        var seed = UInt64(truncatingIfNeeded: name.hashValue) | 1
        for _ in 0..<mb {
            block.withUnsafeMutableBytes { raw in
                let p = raw.bindMemory(to: UInt64.self)
                for i in 0..<p.count { seed = seed &* 6364136223846793005 &+ 1442695040888963407; p[i] = seed }
            }
            h.write(block)
            hasher.update(data: block)
        }
        try? h.close()
        return (url, hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }

    private func run() async {
        let mb = max(UserDefaults.standard.integer(forKey: "uploadTestMB"), 5)
        Uploader.saveCredentials(login: "test", password: "test")
        let started = Date()
        log = "Готовлю файлы…"
        let (a, shaA) = makeFile("a.mov", mb: mb)
        let (b, shaB) = makeFile("b.mov", mb: 20)
        let (c, shaC) = makeFile("c.mov", mb: 40)
        let sizes: [String: Int64] = [
            "Тест отправки": Int64(mb) << 20, "drop-mid test": 20 << 20, "drop-after test": 40 << 20,
        ]
        let shas = ["Тест отправки": shaA, "drop-mid test": shaB, "drop-after test": shaC]

        Uploader.shared.enqueueRecording(file: a, title: "Тест отправки")
        Uploader.shared.enqueueRecording(file: a, title: "Тест отправки")   // то же видео ещё раз
        Uploader.shared.enqueueRecording(file: b, title: "drop-mid test")
        Uploader.shared.enqueueRecording(file: c, title: "drop-after test")

        try? await Task.sleep(nanoseconds: 1_500_000_000)
        let uploadStart = Date()
        while Date().timeIntervalSince(uploadStart) < 1200 {
            let lines = up.jobs.map { j in
                "\(j.state.rawValue) \(j.sent >> 20)/\(j.size >> 20) МБ попыток \(j.attempts) · \(j.serverName)"
            }
            log = "Идёт отправка…\n" + lines.joined(separator: "\n")
            if !up.jobs.isEmpty && up.pendingCount == 0 { break }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        let seconds = Date().timeIntervalSince(uploadStart)

        let result: [String: Any] = [
            "seconds": seconds,
            "totalSeconds": Date().timeIntervalSince(started),
            "shas": shas,
            "sizes": sizes.mapValues { Int($0) },
            "jobs": up.jobs.map { j in
                ["name": j.serverName, "size": j.size, "state": j.state.rawValue,
                 "note": j.note, "attempts": j.attempts]
            },
        ]
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            try? data.write(to: dir.appendingPathComponent("selftest.json"))
        }
        log = "ГОТОВО за \(Int(seconds)) с\n" + up.jobs.map { "\($0.state.rawValue): \($0.serverName)\n   \($0.note)" }.joined(separator: "\n")
    }
}
