// Calzador automático: escucha la película con el micrófono del Mac y la reconoce con whisper.cpp
// pidiéndole el texto EN ESPAÑOL (si el audio está en otro idioma, whisper lo traduce).
// Luego busca esas frases dentro del .srt y calcula en qué segundo va la película.
import AppKit
import AVFoundation

let WHISPER = "/opt/homebrew/bin/whisper-cli"
let WHISPER_MODEL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/ControlTV/ggml-small-q5_1.bin").path
let LISTEN_SECONDS = 30.0

struct SrtCue { let a: Double; let b: Double; let text: String }
struct Heard { let from: Double; let to: Double; let text: String }

func parseSRT(_ raw: String) -> [SrtCue] {
    let s = raw.replacingOccurrences(of: "\u{FEFF}", with: "")
        .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    let re = try! NSRegularExpression(pattern:
        #"(\d+):(\d{1,2}):(\d{1,2})[,.](\d{1,3})\s*-->\s*(\d+):(\d{1,2}):(\d{1,2})[,.](\d{1,3})"#)
    let lines = s.components(separatedBy: "\n")
    var out: [SrtCue] = []
    var i = 0
    func t(_ l: NSString, _ m: NSTextCheckingResult, _ g: Int) -> Double {
        func n(_ k: Int) -> Double { Double(l.substring(with: m.range(at: k))) ?? 0 }
        var frac = l.substring(with: m.range(at: g + 3))
        while frac.count < 3 { frac += "0" }
        return n(g) * 3600 + n(g + 1) * 60 + n(g + 2) + (Double(frac) ?? 0) / 1000
    }
    while i < lines.count {
        let l = lines[i] as NSString
        guard let m = re.firstMatch(in: lines[i], range: NSRange(location: 0, length: l.length)) else { i += 1; continue }
        var text: [String] = []
        var j = i + 1
        while j < lines.count, !lines[j].trimmingCharacters(in: .whitespaces).isEmpty {
            if re.firstMatch(in: lines[j], range: NSRange(location: 0, length: (lines[j] as NSString).length)) != nil { break }
            text.append(lines[j]); j += 1
        }
        let a = t(l, m, 1), b = t(l, m, 5)
        let clean = text.joined(separator: " ").replacingOccurrences(of: #"<[^>]+>|\{[^}]*\}"#, with: "", options: .regularExpression)
        if b > a, !clean.trimmingCharacters(in: .whitespaces).isEmpty { out.append(SrtCue(a: a, b: b, text: clean)) }
        i = j
    }
    return out.sorted { $0.a < $1.a }
}

let STOP: Set<String> = ["que", "los", "las", "una", "uno", "unos", "unas", "por", "para", "con", "del", "esta", "este",
    "eso", "esa", "ese", "como", "pero", "mas", "muy", "sus", "porque", "cuando", "donde", "todo", "todos", "esto",
    "estas", "estos", "aqui", "ahi", "hay", "fue", "ser", "son", "era", "tiene", "tienes", "the", "and", "you", "that",
    "este", "algo", "nada", "bien", "solo", "sin", "sobre", "entre", "hasta", "desde", "nos", "les", "mis", "tus"]

/// Palabras con contenido: (clave = primeras 5 letras sin tildes, posición relativa 0…1 en el texto).
func keyWords(_ s: String) -> [(key: String, at: Double)] {
    let f = s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
    let len = Double(max(f.count, 1))
    var out: [(String, Double)] = []
    var cur = "", start = 0, i = 0
    func flush() {
        if cur.count >= 4, !STOP.contains(cur) { out.append((String(cur.prefix(5)), Double(start) / len)) }
        cur = ""
    }
    for ch in f {
        if ch.isLetter { if cur.isEmpty { start = i }; cur.append(ch) } else { flush() }
        i += 1
    }
    flush()
    return out
}

enum SyncResult {
    case ok(offset: Double, how: String)   // posición del .srt al inicio de la grabación (s)
    case fail(String)
}

func findOffset(cues: [SrtCue], heard: [Heard]) -> SyncResult {
    let segs = heard.filter { h in
        let t = h.text.trimmingCharacters(in: .whitespaces)
        return !t.isEmpty && !t.hasPrefix("[") && !t.hasPrefix("(") && !t.contains("♪") && !t.contains("*")
    }.map { (h: $0, k: keyWords($0.text)) }.filter { !$0.k.isEmpty }
    let totalWords = segs.reduce(0) { $0 + Set($1.k.map(\.key)).count }
    guard totalWords >= 3 else {
        return .fail("No se escuchó suficiente diálogo. Sube el volumen o acerca el Mac a la TV y prueba en una escena con conversación.")
    }
    let cueKeys = cues.map { Dictionary(keyWords($0.text).map { ($0.key, $0.at) }, uniquingKeysWith: { a, _ in a }) }
    let maxDur = cues.map { $0.b - $0.a }.max() ?? 10
    let tol = 3.0

    /// Para cada palabra oída, el subtítulo (cercano en el tiempo) que la contiene.
    func matches(_ O: Double) -> [(seg: Int, word: Int, cue: Int)] {
        var out: [(Int, Int, Int)] = []
        for (si, s) in segs.enumerated() {
            let x = O + s.h.from - tol, y = O + s.h.to + tol
            // Subtítulos que se cruzan con [x, y]
            var hi = cues.count
            var lo = 0
            while lo < hi { let m = (lo + hi) / 2; if cues[m].a < y { lo = m + 1 } else { hi = m } }
            var near: [Int] = []
            var k = lo - 1
            while k >= 0, cues[k].a >= x - maxDur { if cues[k].b > x { near.append(k) }; k -= 1 }
            var used = Set<String>()
            for (wi, w) in s.k.enumerated() where !used.contains(w.key) {
                if let c = near.first(where: { cueKeys[$0][w.key] != nil }) { out.append((si, wi, c)); used.insert(w.key) }
            }
        }
        return out
    }

    // 1) Búsqueda gruesa (cada 0,5 s en toda la película): dónde coinciden más palabras.
    let end = (cues.last?.b ?? 0)
    var scores: [(o: Double, s: Int)] = []
    var o = -10.0
    while o <= end { scores.append((o, matches(o).count)); o += 0.5 }
    let best = scores.map(\.s).max() ?? 0
    guard best >= max(3, Int(Double(totalWords) * 0.25)) else {
        return .fail("Lo que se escuchó no coincide con el .srt (\(best) de \(totalWords) palabras). ¿Es el .srt de esta película? Prueba en otra escena con diálogo.")
    }
    let tops = scores.filter { $0.s == best }.map(\.o)
    // Agrupa los mejores; si hay dos zonas lejanas igual de buenas, no es seguro.
    var groups: [[Double]] = []
    for t in tops { if let l = groups.last?.last, t - l <= 5 { groups[groups.count - 1].append(t) } else { groups.append([t]) } }
    if groups.count > 1, let f = groups.first?.first, let l = groups.last?.last, l - f > 30 {
        log("Calzador: zonas empatadas \(groups.map { "\($0.first!)–\($0.last!)" })")
        return .fail("Hay varias partes del .srt que calzan igual de bien. Prueba de nuevo en otra escena con más diálogo.")
    }
    let center = (tops.first! + tops.last!) / 2

    // 2) Ajuste fino: cada subtítulo reconocido debe empezar cuando empieza a hablarse
    //    (la primera frase oída dentro de su ventana, aunque esa frase no se haya reconocido bien).
    var est: [Double] = []
    for ci in Set(matches(center).map(\.cue)) {
        let c = cues[ci]
        let lowB = c.a - center - tol, highB = c.b - center
        if let first = segs.map(\.h).first(where: { $0.from >= lowB && $0.from < highB }) {
            est.append(c.a - first.from)
        }
    }
    est.sort()
    // Mediana baja: los .srt generados suelen arrancar algunos subtítulos tarde, casi nunca antes.
    var off = est.isEmpty ? center : est[(est.count - 1) / 2]
    off = min(max(off, tops.first! - tol), tops.last! + tol)
    log(String(format: "Calzador: %d/%d palabras, zona %.1f–%.1f, estimaciones %@ → %.1f",
               best, totalWords, tops.first!, tops.last!, est.map { String(format: "%.1f", $0) }.joined(separator: ","), off))
    return .ok(offset: off, how: "(\(best) palabras coincidieron)")
}

/// Graba `seconds` con el micrófono (para calzar desde fuera de la app).
/// Deja el audio en ~/Library/Application Support/ControlTV/escucha.wav y la hora de inicio en escucha.txt.
func recordForExternalSync(seconds: Double) {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/ControlTV")
    let wav = dir.appendingPathComponent("escucha.wav"), txt = dir.appendingPathComponent("escucha.txt")
    try? FileManager.default.removeItem(at: wav); try? FileManager.default.removeItem(at: txt)
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
    ]
    guard let rec = try? AVAudioRecorder(url: wav, settings: settings), rec.record() else {
        try? "error".write(to: txt, atomically: true, encoding: .utf8); return
    }
    let t0 = Date().timeIntervalSince1970
    Thread.sleep(forTimeInterval: seconds)
    rec.stop()
    try? String(format: "%.3f", t0).write(to: txt, atomically: true, encoding: .utf8)
    log("Grabación externa lista (\(Int(seconds)) s)")
}

final class AutoSync {
    let serial: String
    var status: (String) -> Void = { _ in }
    private var recorder: AVAudioRecorder?

    init(serial: String) { self.serial = serial }

    private func tvShell(_ cmd: String, timeout: Double = 10) -> String {
        adb(["-s", serial, "shell", cmd], timeout: timeout)
    }

    func run(sendSeek: (Int) -> Void) -> (ok: Bool, message: String) {
        guard FileManager.default.isExecutableFile(atPath: WHISPER),
              FileManager.default.fileExists(atPath: WHISPER_MODEL) else {
            return (false, "Falta el reconocedor de voz (whisper-cpp o el modelo).")
        }
        let sem = DispatchSemaphore(value: 0)
        var granted = false
        AVCaptureDevice.requestAccess(for: .audio) { g in granted = g; sem.signal() }
        sem.wait()
        guard granted else {
            return (false, "Control TV no tiene permiso de micrófono. Actívalo en Ajustes del Sistema → Privacidad y seguridad → Micrófono.")
        }
        let cues = parseSRT(tvShell("run-as \(SUB_PKG) cat files/sub.srt", timeout: 20))
        guard !cues.isEmpty else { return (false, "Primero arrastra un .srt a la ventana.") }

        // Si el servicio de la TV no estaba corriendo, vuelve a cargar el .srt.
        let st = tvShell("am startservice -n \(SUB_PKG)/.Sub -a \(SUB_PKG).STATE >/dev/null 2>&1; sleep 0.4; run-as \(SUB_PKG) cat files/state")
        let parts = st.split(separator: " ")
        var before: Double? = nil
        if parts.count >= 3, let p = Double(parts[0]), let n = Int(parts[1]), n > 0 { before = p / 1000 }
        else { tvShell("am startservice -n \(SUB_PKG)/.Sub -a \(SUB_PKG).LOAD --es file sub.srt >/dev/null 2>&1") }
        tvShell("am startservice -n \(SUB_PKG)/.Sub -a \(SUB_PKG).MSG --es t 'Escuchando_para_calzar…' >/dev/null 2>&1")

        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("controltv-escucha.wav")
        try? FileManager.default.removeItem(at: wav)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        guard let rec = try? AVAudioRecorder(url: wav, settings: settings), rec.record() else {
            return (false, "No se pudo usar el micrófono del Mac.")
        }
        recorder = rec
        let t0 = Date()
        var left = Int(LISTEN_SECONDS)
        while left > 0 {
            status("🎙 Escuchando la película… \(left) s")
            Thread.sleep(forTimeInterval: 1)
            left -= 1
        }
        rec.stop()
        recorder = nil

        status("Reconociendo lo que se habla…")
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("controltv-escucha").path
        try? FileManager.default.removeItem(atPath: base + ".json")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: WHISPER)
        // "-l es": si la película no está en español, whisper la traduce (y así se compara con el .srt).
        p.arguments = ["-m", WHISPER_MODEL, "-f", wav.path, "-l", "es", "-oj", "-of", base,
                       "-ml", "60", "-sow", "-np", "-t", "8"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return (false, "No se pudo ejecutar el reconocedor de voz.") }
        p.waitUntilExit()
        guard let data = FileManager.default.contents(atPath: base + ".json"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (false, "El reconocedor de voz no entregó resultado.")
        }
        var heard: [Heard] = []
        for seg in (json["transcription"] as? [[String: Any]]) ?? [] {
            guard let off = seg["offsets"] as? [String: Any],
                  let f = (off["from"] as? NSNumber)?.doubleValue, let t = (off["to"] as? NSNumber)?.doubleValue else { continue }
            heard.append(Heard(from: f / 1000, to: t / 1000, text: (seg["text"] as? String) ?? ""))
        }
        log("Calzador automático: " + heard.map { String(format: "[%.1f-%.1f]%@", $0.from, $0.to, $0.text) }.joined(separator: " "))

        switch findOffset(cues: cues, heard: heard) {
        case .fail(let msg):
            tvShell("am startservice -n \(SUB_PKG)/.Sub -a \(SUB_PKG).MSG --es t 'No_se_pudo_calzar' >/dev/null 2>&1")
            return (false, msg)
        case .ok(let o, let how):
            // La película siguió corriendo mientras se grababa y reconocía.
            let now = o + Date().timeIntervalSince(t0)
            sendSeek(Int(now * 1000))
            var msg = "✓ Calzado automático \(how)"
            if let b = before {
                let d = o - (b + 0)   // aprox.: posición previa al empezar a grabar
                msg += String(format: " · movido %@%.1f s", d >= 0 ? "+" : "−", abs(d)).replacingOccurrences(of: ".", with: ",")
            }
            log(msg)
            return (true, msg)
        }
    }
}
