// Control TV — app de barra de menús para manejar la TV TCL (Google TV) por ADB
// con el teclado y el trackpad del Mac. El ícono aparece solo cuando la TV está encendida.
import AppKit

signal(SIGPIPE, SIG_IGN)

let ADB = "/opt/homebrew/bin/adb"
// Prefijos del serial ADB de la TV (nombre mDNS de depuración inalámbrica o IP:puerto).
// Se configuran fuera del código:  defaults write local.controltv tvMatch -array "adb-XXXX" "192.168.1.50:"
// Si no hay ninguno, se usa el primer dispositivo ADB conectado.
let TV_MATCH: [String] = UserDefaults.standard.stringArray(forKey: "tvMatch") ?? []
func isTV(_ serial: String) -> Bool { TV_MATCH.isEmpty || TV_MATCH.contains { serial.hasPrefix($0) } }

// MARK: - Utilidades

func log(_ s: String) {
    let line = "\(Date()) \(s)\n"
    let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/ControlTV.log")
    if let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// Ejecuta adb con un tiempo máximo y devuelve la salida estándar.
@discardableResult
func adb(_ args: [String], timeout: Double = 6) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: ADB)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    p.standardInput = FileHandle.nullDevice
    do { try p.run() } catch { return "" }
    let done = DispatchSemaphore(value: 0)
    var data = Data()
    DispatchQueue.global().async {
        data = out.fileHandleForReading.readDataToEndOfFile()
        done.signal()
    }
    if done.wait(timeout: .now() + timeout) == .timedOut {
        p.terminate()
        _ = done.wait(timeout: .now() + 2)
    }
    p.waitUntilExit()
    return String(data: data, encoding: .utf8) ?? ""
}

/// Ejecuta adb y devuelve (código de salida, salida estándar + errores).
func adbFull(_ args: [String], timeout: Double) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: ADB)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = out
    p.standardInput = FileHandle.nullDevice
    do { try p.run() } catch { return (-1, "No se pudo ejecutar adb: \(error.localizedDescription)") }
    let done = DispatchSemaphore(value: 0)
    var data = Data()
    DispatchQueue.global().async {
        data = out.fileHandleForReading.readDataToEndOfFile()
        done.signal()
    }
    if done.wait(timeout: .now() + timeout) == .timedOut {
        p.terminate()
        _ = done.wait(timeout: .now() + 2)
        p.waitUntilExit()
        return (-2, "Se demoró demasiado y se canceló.")
    }
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

// MARK: - Instalación de APK (normales, divididos, .apks, .xapk, .apkm)

let INSTALLABLE = ["apk", "apks", "xapk", "apkm"]
let SUBTITLES = ["srt"]
let SUB_PKG = "local.subtv"
let SUB_VERSION = 2   // versionCode de SubtitulosTV.apk incluido: si la TV tiene uno más viejo, se actualiza

final class Installer {
    struct Job {
        var title: String
        var apks: [URL]
        var obbs: [(URL, String)] = []     // archivo local, ruta en /sdcard
        var error: String? = nil
    }

    let serial: String
    /// (título, fracción 0…1 o nil = esperando a la TV, detalle)
    var onProgress: ((String, Double?, String) -> Void)?
    private let lock = NSLock()
    private var _cancelled = false
    private var current: Process?
    private var temps: [URL] = []
    private var lastUI = Date.distantPast

    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }

    init(serial: String) { self.serial = serial }

    func cancel() {
        lock.lock(); _cancelled = true; let p = current; lock.unlock()
        if let p = p, p.isRunning { p.terminate() }
    }

    /// Instala todo lo soltado. Devuelve (instaladas, errores).
    func run(_ files: [URL]) -> ([String], [String]) {
        defer { for t in temps { try? FileManager.default.removeItem(at: t) } }
        report("Preparando…", nil, "Revisando archivos")
        let abis = adb(["-s", serial, "shell", "getprop ro.product.cpu.abilist"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ",").map { $0.replacingOccurrences(of: "-", with: "_") }
        var ok: [String] = [], bad: [String] = []
        let jobs = makeJobs(files, abis: abis)
        for (i, var job) in jobs.enumerated() {
            if cancelled { bad.append("\(job.title): cancelado"); continue }
            if jobs.count > 1 { job.title += " (\(i + 1) de \(jobs.count))" }
            if let e = job.error { bad.append("\(job.title):\n\(e)"); continue }
            if let e = install(job) { bad.append("\(job.title):\n\(e)") } else { ok.append(job.title) }
        }
        return (ok, bad)
    }

    // Arma los trabajos: cada archivo comprimido es una app; varios .apk sueltos que
    // parecen partes de una misma app se instalan juntos.
    private func makeJobs(_ files: [URL], abis: [String]) -> [Job] {
        var jobs: [Job] = []
        let loose = files.filter { $0.pathExtension.lowercased() == "apk" }
        let names = loose.map { $0.lastPathComponent.lowercased() }
        let looksSplit = names.contains { $0 == "base.apk" || $0.hasPrefix("base-") || $0.hasPrefix("split_") || $0.contains("config.") }
        if loose.count > 1 && looksSplit {
            jobs.append(Job(title: "\(loose.count) partes de una app", apks: filterABI(loose, abis)))
        } else {
            jobs += loose.map { Job(title: $0.lastPathComponent, apks: [$0]) }
        }
        for f in files where f.pathExtension.lowercased() != "apk" {
            jobs.append(unpack(f, abis: abis))
        }
        return jobs
    }

    private func unpack(_ f: URL, abis: [String]) -> Job {
        var job = Job(title: f.lastPathComponent, apks: [])
        report("Preparando…", nil, "Descomprimiendo \(f.lastPathComponent)")
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ControlTV-\(UUID().uuidString)", isDirectory: true)
        temps.append(dir)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        p.arguments = ["-qq", "-o", f.path, "-d", dir.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit() } catch {}
        let root = dir.resolvingSymlinksInPath().standardizedFileURL.path
        func inside(_ u: URL) -> Bool { u.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root + "/") }

        // .xapk: manifest.json dice qué partes y qué datos OBB lleva.
        if let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
           let m = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let n = m["name"] as? String, !n.isEmpty { job.title = "\(n) (\(f.lastPathComponent))" }
            for s in m["split_apks"] as? [[String: Any]] ?? [] {
                if let file = s["file"] as? String {
                    let u = dir.appendingPathComponent(file)
                    if inside(u), FileManager.default.fileExists(atPath: u.path) { job.apks.append(u) }
                }
            }
            for e in m["expansions"] as? [[String: Any]] ?? [] {
                guard let file = e["file"] as? String, let dest = e["install_path"] as? String else { continue }
                let u = dir.appendingPathComponent(file)
                let safe = dest.range(of: #"^Android/obb/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil
                if safe, inside(u), FileManager.default.fileExists(atPath: u.path) { job.obbs.append((u, "/sdcard/" + dest)) }
            }
        }
        if job.apks.isEmpty {
            // .apks / .apkm / .xapk sin lista: todos los .apk que traiga.
            var all: [URL] = []
            if let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) {
                for case let u as URL in en where u.pathExtension.lowercased() == "apk" && inside(u) { all.append(u) }
            }
            // bundletool trae "splits/" y a veces "standalones/": se usan las partes.
            let splits = all.filter { $0.pathComponents.contains("splits") }
            job.apks = splits.isEmpty ? all : splits
            if job.obbs.isEmpty, let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) {
                for case let u as URL in en where u.pathExtension.lowercased() == "obb" && inside(u) {
                    // Solo .../obb/<paquete>/<archivo>.obb
                    let c = u.pathComponents
                    if c.count >= 3, c[c.count - 3].lowercased() == "obb" {
                        let pkg = c[c.count - 2], name = c[c.count - 1]
                        if pkg.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil,
                           name.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil {
                            job.obbs.append((u, "/sdcard/Android/obb/\(pkg)/\(name)"))
                        }
                    }
                }
            }
        }
        job.apks = filterABI(job.apks.sorted { $0.lastPathComponent < $1.lastPathComponent }, abis)
        if job.apks.isEmpty { job.error = "No se encontraron APK dentro del archivo (¿está dañado o protegido?)." }
        return job
    }

    /// Deja solo las partes del procesador de la TV (las de otros procesadores sobran).
    private func filterABI(_ apks: [URL], _ abis: [String]) -> [URL] {
        let known = ["arm64_v8a", "armeabi_v7a", "x86_64", "x86", "armeabi", "mips64", "mips"]
        func abi(_ u: URL) -> String? {
            let n = u.deletingPathExtension().lastPathComponent.lowercased().replacingOccurrences(of: "-", with: "_")
            if n == "base" || n == "base_master" { return nil }
            return known.first { n.hasSuffix("." + $0) || n.hasSuffix("_" + $0) }
        }
        let tagged = apks.filter { abi($0) != nil }
        guard !tagged.isEmpty else { return apks }
        let best = abis.first { a in tagged.contains { abi($0) == a } }
        return apks.filter { abi($0) == nil || abi($0) == best }
    }

    private func report(_ t: String, _ f: Double?, _ d: String, force: Bool = true) {
        if !force && Date().timeIntervalSince(lastUI) < 0.1 { return }
        lastUI = Date()
        onProgress?(t, f, d)
    }

    /// Devuelve nil si salió bien, o el motivo del error.
    private func install(_ job: Job) -> String? {
        let fm = FileManager.default
        func size(_ u: URL) -> Int64 { (try? fm.attributesOfItem(atPath: u.path)[.size] as? Int64) ?? 0 }
        let files = job.apks.map { ($0, size($0)) } + job.obbs.map { ($0.0, size($0.0)) }
        let total = max(files.reduce(0) { $0 + $1.1 }, 1)
        let fmt = ByteCountFormatter(); fmt.countStyle = .file
        var sent: Int64 = 0
        let start = Date()

        func send(_ file: URL, _ bytes: Int64, cmd: String, part: String) -> String? {
            let (code, out) = stream(file, cmd: cmd) { n in
                sent += Int64(n)
                let secs = max(Date().timeIntervalSince(start), 0.5)
                let rate = Double(sent) / secs
                let left = rate > 0 ? Int(Double(total - sent) / rate) : 0
                let eta = left > 60 ? "\(left / 60) min \(left % 60) s" : "\(left) s"
                self.report("Enviando a la TV… \(Int(Double(sent) / Double(total) * 100)) %",
                            Double(sent) / Double(total),
                            "\(fmt.string(fromByteCount: sent)) de \(fmt.string(fromByteCount: total)) · \(fmt.string(fromByteCount: Int64(rate)))/s · quedan \(eta)\(part)",
                            force: false)
            }
            if cancelled { return "Cancelado." }
            return code == 0 && out.contains("Success") ? nil : out.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        report("Preparando…", nil, job.title)
        let created = adbFull(["-s", serial, "shell", "cmd package install-create -r -t -S \(job.apks.reduce(Int64(0)) { $0 + size($1) })"], timeout: 30).1
        guard let r = created.range(of: #"\[(\d+)\]"#, options: .regularExpression) else {
            return Installer.explain(created.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let session = created[r].dropFirst().dropLast()
        func abandon() { adb(["-s", serial, "shell", "cmd package install-abandon \(session)"], timeout: 10) }

        for (i, (u, n)) in job.apks.map({ ($0, size($0)) }).enumerated() {
            let part = job.apks.count > 1 ? " · parte \(i + 1) de \(job.apks.count)" : ""
            if let e = send(u, n, cmd: "cmd package install-write -S \(n) \(session) part\(i).apk -", part: part) {
                abandon(); return Installer.explain(e)
            }
        }
        report("Instalando en la TV…", nil, "La TV está revisando e instalando la app. Puede tardar un poco.")
        let (_, out) = adbFull(["-s", serial, "shell", "cmd package install-commit \(session)"], timeout: 600)
        if cancelled { abandon(); return "Cancelado." }
        guard out.contains("Success") else { abandon(); return Installer.explain(out.trimmingCharacters(in: .whitespacesAndNewlines)) }

        for (i, (u, dest)) in job.obbs.enumerated() {
            let dir = (dest as NSString).deletingLastPathComponent
            let part = " · datos extra \(i + 1) de \(job.obbs.count)"
            if let e = send(u, size(u), cmd: "mkdir -p '\(dir)' && cat > '\(dest)' && echo Success", part: part) {
                return "La app se instaló, pero no se pudieron copiar sus datos extra (OBB): \(e)"
            }
        }
        return nil
    }

    /// Manda un archivo por la entrada de `adb shell <cmd>` contando los bytes enviados.
    private func stream(_ file: URL, cmd: String, onBytes: (Int) -> Void) -> (Int32, String) {
        guard let fh = try? FileHandle(forReadingFrom: file) else { return (-1, "No se pudo leer \(file.lastPathComponent)") }
        defer { try? fh.close() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ADB)
        p.arguments = ["-s", serial, "shell", cmd]
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = outPipe
        do { try p.run() } catch { return (-1, "No se pudo ejecutar adb") }
        lock.lock(); current = p; lock.unlock()
        defer { lock.lock(); current = nil; lock.unlock() }
        if cancelled { p.terminate() }

        var outData = Data()
        let reading = DispatchGroup()
        reading.enter()
        DispatchQueue.global().async { outData = outPipe.fileHandleForReading.readDataToEndOfFile(); reading.leave() }

        // Vigilante: si la TV deja de recibir datos por 60 s, se corta.
        var lastMove = Date()
        let watchLock = NSLock()
        let watching = DispatchWorkItem {}
        func watch() {
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                guard !watching.isCancelled, p.isRunning else { return }
                watchLock.lock(); let idle = Date().timeIntervalSince(lastMove); watchLock.unlock()
                if idle > 60 { log("Envío detenido 60 s; se cancela"); p.terminate(); return }
                watch()
            }
        }
        watch()

        let w = inPipe.fileHandleForWriting
        while !cancelled {
            guard let chunk = try? fh.read(upToCount: 128 * 1024), !chunk.isEmpty else { break }
            do { try w.write(contentsOf: chunk) } catch { break }
            watchLock.lock(); lastMove = Date(); watchLock.unlock()
            onBytes(chunk.count)
        }
        try? w.close()
        watchLock.lock(); lastMove = Date(); watchLock.unlock()
        reading.wait()
        p.waitUntilExit()
        watching.cancel()
        return (p.terminationStatus, String(data: outData, encoding: .utf8) ?? "")
    }

    static func explain(_ r: String) -> String {
        let tips: [(String, String)] = [
            ("INSTALL_FAILED_UPDATE_INCOMPATIBLE", "Ya hay una versión firmada con otra clave. Desinstálala primero de la TV."),
            ("INSTALL_FAILED_VERSION_DOWNGRADE", "La TV ya tiene una versión más nueva de esta app."),
            ("INSTALL_FAILED_NO_MATCHING_ABIS", "El APK no es compatible con el procesador de la TV (32 bits, ARM)."),
            ("INSTALL_FAILED_OLDER_SDK", "El APK necesita una versión de Android más nueva que la de la TV."),
            ("INSTALL_FAILED_INSUFFICIENT_STORAGE", "La TV no tiene espacio suficiente."),
            ("INSTALL_PARSE_FAILED", "El archivo APK está dañado o incompleto."),
            ("INSTALL_FAILED_MISSING_SPLIT", "Faltan partes de la app. Arrastra todas las partes juntas."),
            ("INSTALL_FAILED_INVALID_APK", "Las partes no corresponden a la misma app o versión."),
            ("INSTALL_FAILED_MISSING_SHARED_LIBRARY", "La app necesita algo que esta TV no tiene (por ejemplo, servicios de un teléfono)."),
        ]
        for (k, v) in tips where r.contains(k) { return "\(v)\n(\(r))" }
        if r.contains("device") && (r.contains("not found") || r.contains("offline")) {
            return "Se perdió la conexión con la TV."
        }
        return r.isEmpty ? "Error desconocido (se cortó la conexión con la TV o se canceló)." : r
    }
}

// MARK: - Envío de teclas (un solo `adb shell` abierto, en orden)

final class TVSender {
    enum Item { case key(Int), text(String), raw(String) }
    private let q = DispatchQueue(label: "controltv.sender")
    private var proc: Process?
    private var stdin: FileHandle?
    private var serial: String?
    private var pending: [Item] = []
    private var scheduled = false

    func setSerial(_ s: String?) {
        q.async { if self.serial != s { self.closeShell(); self.serial = s } }
    }
    func stop() { q.async { self.closeShell() } }

    func key(_ code: Int) { enqueue(.key(code)) }
    func text(_ t: String) { enqueue(.text(t)) }
    /// Comando de shell tal cual (para la app de subtítulos).
    func raw(_ cmd: String) { enqueue(.raw(cmd)) }

    private func closeShell() {
        try? stdin?.close()
        if let p = proc, p.isRunning { p.terminate() }
        proc = nil; stdin = nil
    }

    private func shell() -> FileHandle? {
        if let p = proc, p.isRunning, let h = stdin { return h }
        guard let s = serial else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ADB)
        p.arguments = ["-s", s, "shell"]
        let inPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        proc = p
        stdin = inPipe.fileHandleForWriting
        return stdin
    }

    private func enqueue(_ i: Item) {
        q.async {
            self.pending.append(i)
            if !self.scheduled {
                self.scheduled = true
                // Junta lo que llegue en 40 ms en un solo comando (más rápido en la TV).
                self.q.asyncAfter(deadline: .now() + 0.04) { self.flush() }
            }
        }
    }

    private func flush() {
        scheduled = false
        var lines: [String] = []
        var keys: [Int] = []
        var txt = ""
        func endKeys() {
            if !keys.isEmpty {
                lines.append("input keyevent " + keys.map(String.init).joined(separator: " "))
                keys = []
            }
        }
        func endText() {
            if !txt.isEmpty {
                lines.append("input text '" + txt.replacingOccurrences(of: "'", with: "'\\''") + "'")
                txt = ""
            }
        }
        for i in pending {
            switch i {
            case .key(let k): endText(); keys.append(k)
            case .text(let t): endKeys(); txt += t
            case .raw(let c): endKeys(); endText(); lines.append(c)
            }
        }
        endKeys(); endText()
        pending = []
        guard !lines.isEmpty else { return }
        let data = (lines.joined(separator: "\n") + "\n").data(using: .utf8)!
        guard let h = shell() else { log("Sin conexión con la TV; no se envió: \(lines)"); return }
        do { try h.write(contentsOf: data) } catch {
            closeShell()
            if let h2 = shell() { try? h2.write(contentsOf: data) }
        }
    }
}

// MARK: - Detección de TV encendida / apagada

final class TVMonitor {
    var onChange: ((String?) -> Void)?
    private let q = DispatchQueue(label: "controltv.monitor")
    private var current: String?
    private var offCount = 0
    private var lastMdns = Date.distantPast

    func start() {
        q.async { adb(["start-server"], timeout: 15); self.tick() }
    }

    private func tick() {
        var serial = findSerial()
        if serial == nil, Date().timeIntervalSince(lastMdns) > 20 {
            lastMdns = Date()
            reconnectViaMdns()
            serial = findSerial()
        }
        var on = false
        if let s = serial {
            let out = adb(["-s", s, "shell", "dumpsys power | grep -m1 mWakefulness="], timeout: 5)
            on = out.contains("Awake")
        }
        if on, let s = serial {
            offCount = 0
            if current != s { current = s; onChange?(s) }
        } else {
            offCount += 1
            // Dos lecturas seguidas para no parpadear por un corte breve.
            if current != nil, offCount >= 2 { current = nil; onChange?(nil) }
        }
        q.asyncAfter(deadline: .now() + 3) { self.tick() }
    }

    private func findSerial() -> String? {
        for line in adb(["devices"], timeout: 5).split(separator: "\n") {
            let parts = line.split(separator: "\t")
            guard parts.count == 2, parts[1] == "device" else { continue }
            let s = String(parts[0])
            if isTV(s) { return s }
        }
        return nil
    }

    /// Si la TV cambió de puerto tras encenderse, la busca por mDNS y reconecta.
    private func reconnectViaMdns() {
        for line in adb(["mdns", "services"], timeout: 5).split(separator: "\n") {
            let cols = line.split(whereSeparator: { $0 == "\t" || $0 == " " }).map(String.init)
            guard cols.count >= 3, cols[1].contains("_adb-tls-connect"),
                  isTV(cols[0]) else { continue }
            adb(["connect", cols[2]], timeout: 8)
        }
    }
}

// MARK: - Vista de control (recibe trackpad y clics)

final class ControlView: NSView {
    weak var app: AppDelegate?
    private let header = NSTextField(labelWithString: "")
    private let action = NSTextField(labelWithString: " ")
    private let help = NSTextField(wrappingLabelWithString: "")
    private var accX: CGFloat = 0
    private var accY: CGFloat = 0
    private var clearWork: DispatchWorkItem?
    private var dropping = false { didSet { needsDisplay = true } }
    // Progreso de instalación
    private let progTitle = NSTextField(labelWithString: "")
    private let progBar = NSProgressIndicator()
    private let progDetail = NSTextField(labelWithString: "")
    private let progCancel = NSButton(title: "Cancelar", target: nil, action: nil)
    private var progBox: NSStackView!
    // Subtítulos
    private let subHelp = NSTextField(wrappingLabelWithString: "")
    private var subBar: NSStackView!
    private var subBox: NSStackView!
    func setSubsVisible(_ on: Bool) { subBox.isHidden = !on }

    init(frame: NSRect, app: AppDelegate) {
        self.app = app
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
        progTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        progTitle.alignment = .center
        progBar.style = .bar
        progBar.minValue = 0
        progBar.maxValue = 1
        progBar.controlSize = .regular
        progBar.translatesAutoresizingMaskIntoConstraints = false
        progBar.widthAnchor.constraint(equalToConstant: 400).isActive = true
        progDetail.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        progDetail.textColor = .secondaryLabelColor
        progDetail.alignment = .center
        progDetail.lineBreakMode = .byTruncatingMiddle
        progDetail.widthAnchor.constraint(lessThanOrEqualToConstant: 480).isActive = true
        progCancel.bezelStyle = .rounded
        progCancel.controlSize = .small
        progCancel.target = app
        progCancel.action = #selector(AppDelegate.cancelInstall)
        progBox = NSStackView(views: [progTitle, progBar, progDetail, progCancel])
        progBox.orientation = .vertical
        progBox.spacing = 8
        progBox.isHidden = true
        header.font = .systemFont(ofSize: 17, weight: .semibold)
        header.alignment = .center
        action.font = .systemFont(ofSize: 30, weight: .medium)
        action.alignment = .center
        help.font = .systemFont(ofSize: 11.5)
        help.textColor = .secondaryLabelColor
        help.alignment = .center
        help.stringValue = """
        Teclado: escribe normal · flechas = moverse · Enter = OK · Esc = Atrás (mantener = Inicio) · ⌫ = Borrar
        Trackpad: desliza con 2 dedos = moverse · clic = OK · clic con 2 dedos = Atrás
        ⌘H Inicio · ⌘P Reproducir/Pausa · ⌘↑ ⌘↓ Volumen · ⌘M Silenciar · ⌘V Pegar · ⌘W Cerrar
        Arrastra aquí un .apk, .apks, .xapk o .apkm (o varias partes juntas) para instalarlo en la TV
        Arrastra un .srt para ponerle subtítulos a lo que se está viendo
        """
        subHelp.font = .systemFont(ofSize: 11.5)
        subHelp.textColor = .secondaryLabelColor
        subHelp.alignment = .center
        subHelp.stringValue = """
        Subtítulos: ⌘K calzador (muestra la próxima frase) · ⌘Enter ¡ahora la dicen! · ⌥↑ ⌥↓ otra frase
        ⌘← ⌘→ mover 0,5 s · ⌥⌘← ⌥⌘→ mover 5 s · al pausar el video se pausan solos ·⌘T ir a un tiempo · ⌘⌫ quitar
        ⌘L calzar automático (escucha 30 s con el micrófono del Mac)
        """
        func b(_ t: String, _ sel: Selector, _ tip: String) -> NSButton {
            let x = NSButton(title: t, target: app, action: sel)
            x.bezelStyle = .rounded; x.controlSize = .small; x.toolTip = tip
            return x
        }
        subBar = NSStackView(views: [
            b("−5", #selector(AppDelegate.subBack5), "Atrasar subtítulos 5 s (⌥⌘←)"),
            b("−0,5", #selector(AppDelegate.subBack), "Atrasar subtítulos medio segundo (⌘←)"),
            b("Calzar", #selector(AppDelegate.subCalzar), "Muestra en la TV la próxima frase (⌘K)"),
            b("¡Ahora!", #selector(AppDelegate.subMark), "Esa frase se está diciendo ahora (⌘Enter)"),
            b("+0,5", #selector(AppDelegate.subFwd), "Adelantar subtítulos medio segundo (⌘→)"),
            b("+5", #selector(AppDelegate.subFwd5), "Adelantar subtítulos 5 s (⌥⌘→)"),
            b("⏯", #selector(AppDelegate.subToggle), "Pausar / seguir solo los subtítulos"),
            b("Ir a…", #selector(AppDelegate.subSeekAsk), "Saltar a un minuto del .srt (⌘T)"),
            b("Quitar", #selector(AppDelegate.subStop), "Quitar los subtítulos (⌘⌫)"),
            b("🎙 Auto", #selector(AppDelegate.subAuto), "Calzar solo: escucha la película 30 s con el micrófono del Mac (⌘L)"),
        ])
        subBar.orientation = .horizontal
        subBar.spacing = 4
        let subBox = NSStackView(views: [subBar, subHelp])
        subBox.orientation = .vertical
        subBox.spacing = 6
        subBox.isHidden = true
        self.subBox = subBox
        let stack = NSStackView(views: [header, action, progBox, subBox, help])
        stack.orientation = .vertical
        stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -20),
        ])
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    func refresh() {
        let active = window?.isKeyWindow ?? false
        header.stringValue = active ? "Controlando la TV" : "Haz clic aquí para controlar la TV"
        header.textColor = active ? .controlAccentColor : .secondaryLabelColor
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let active = window?.isKeyWindow ?? false
        (active ? NSColor.controlAccentColor.withAlphaComponent(0.08) : NSColor.windowBackgroundColor).setFill()
        bounds.fill()
        if dropping {
            NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
            bounds.fill()
            let r = NSBezierPath(roundedRect: bounds.insetBy(dx: 8, dy: 8), xRadius: 12, yRadius: 12)
            r.lineWidth = 3
            r.setLineDash([10, 6], count: 2, phase: 0)
            NSColor.controlAccentColor.setStroke()
            r.stroke()
        }
    }

    /// Muestra un texto grande; `hold` = segundos visibles (nil = hasta el próximo mensaje).
    func show(_ text: String, hold: Double? = 1.2) {
        action.stringValue = text
        clearWork?.cancel()
        guard let hold = hold else { return }
        let w = DispatchWorkItem { [weak self] in self?.action.stringValue = " " }
        clearWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + hold, execute: w)
    }

    /// fraction nil = barra animada (esperando a la TV).
    func setProgress(_ title: String, _ fraction: Double?, _ detail: String) {
        progBox.isHidden = false
        progCancel.isEnabled = true
        progTitle.stringValue = title
        progDetail.stringValue = detail
        if let f = fraction {
            if progBar.isIndeterminate { progBar.stopAnimation(nil); progBar.isIndeterminate = false }
            progBar.doubleValue = f
        } else if !progBar.isIndeterminate {
            progBar.isIndeterminate = true
            progBar.startAnimation(nil)
        }
    }
    func cancelling() { progCancel.isEnabled = false; progTitle.stringValue = "Cancelando…" }
    func hideProgress() {
        progBar.stopAnimation(nil)
        progBox.isHidden = true
    }

    // Arrastrar y soltar APK
    private func apks(_ info: NSDraggingInfo) -> [URL] {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                    options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { INSTALLABLE.contains($0.pathExtension.lowercased()) }
    }
    private func srts(_ info: NSDraggingInfo) -> [URL] {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                    options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { SUBTITLES.contains($0.pathExtension.lowercased()) }
    }
    override func draggingEntered(_ info: NSDraggingInfo) -> NSDragOperation {
        dropping = !apks(info).isEmpty || !srts(info).isEmpty
        return dropping ? .copy : []
    }
    override func draggingUpdated(_ info: NSDraggingInfo) -> NSDragOperation { dropping ? .copy : [] }
    override func draggingExited(_ info: NSDraggingInfo?) { dropping = false }
    override func performDragOperation(_ info: NSDraggingInfo) -> Bool {
        dropping = false
        if let s = srts(info).first { app?.loadSubs(s); return true }
        let files = apks(info)
        guard !files.isEmpty else { return false }
        app?.installAPKs(files)
        return true
    }

    override func mouseDown(with e: NSEvent) { app?.press(23, "OK") }
    override func rightMouseDown(with e: NSEvent) { app?.press(4, "Atrás") }

    override func scrollWheel(with e: NSEvent) {
        if !e.momentumPhase.isEmpty { return }          // ignora la inercia
        if e.phase == .began { accX = 0; accY = 0 }
        let scale: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 12
        let inv = e.isDirectionInvertedFromDevice
        // Convierte a "dirección del dedo": positivo = arriba / derecha.
        var fy = (inv ? -e.scrollingDeltaY : e.scrollingDeltaY) * scale
        var fx = (inv ? e.scrollingDeltaX : -e.scrollingDeltaX) * scale
        if UserDefaults.standard.bool(forKey: "invertSwipe") { fx = -fx; fy = -fy }
        accX += fx; accY += fy
        let step: CGFloat = 45
        if abs(accY) >= step && abs(accY) >= abs(accX) {
            let up = accY > 0
            app?.press(up ? 19 : 20, up ? "↑" : "↓")
            accY += up ? -step : step; accX = 0
        } else if abs(accX) >= step {
            let right = accX > 0
            app?.press(right ? 22 : 21, right ? "→" : "←")
            accX += right ? -step : step; accY = 0
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    var item: NSStatusItem!
    let sender = TVSender()
    let monitor = TVMonitor()
    var window: NSWindow?
    var controlView: ControlView?
    var keyMonitor: Any?
    var escHomeSent = false
    var serial: String?
    var installer: Installer?
    let installQ = DispatchQueue(label: "controltv.install")
    var invertItem: NSMenuItem!
    var autoOpenItem: NSMenuItem!
    let defaults = UserDefaults.standard

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let img = NSImage(systemSymbolName: "tv", accessibilityDescription: "Control TV")
        img?.isTemplate = true
        item.button?.image = img
        item.button?.toolTip = "Control TV"
        item.menu = buildMenu()
        item.isVisible = false

        monitor.onChange = { [weak self] s in DispatchQueue.main.async { self?.tvChanged(s) } }
        monitor.start()

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self = self, let w = self.window, w.isKeyWindow else { return e }
            return self.handleKey(e) ? nil : e
        }
        // Orden externa para grabar con el micrófono (la usa Claude para calzar subtítulos).
        DistributedNotificationCenter.default().addObserver(forName: .init("local.controltv.escuchar"),
                                                            object: nil, queue: .main) { [weak self] n in
            let secs = Double((n.object as? String) ?? "") ?? 30
            self?.controlView?.show("🎙 Escuchando \(Int(secs)) s para calzar…", hold: secs)
            self?.subsQ.async { recordForExternalSync(seconds: secs) }
        }
        log("Control TV iniciado")
    }

    func tvChanged(_ s: String?) {
        serial = s
        sender.setSerial(s)
        if let s = s {
            log("TV encendida (\(s))")
            item.isVisible = true
            if defaults.bool(forKey: "autoOpen") { openControl() }
        } else {
            log("TV apagada")
            // La app de la TV también se cierra sola al apagarse la pantalla; esto es por si acaso.
            if subsOn { subCmd("STOP"); subsOn = false; controlView?.setSubsVisible(false) }
            item.isVisible = false
            window?.close()
            sender.stop()
        }
    }

    // Menú
    func buildMenu() -> NSMenu {
        let m = NSMenu()
        m.delegate = self
        m.addItem(withTitle: "Abrir control", action: #selector(openControl), keyEquivalent: "").target = self
        m.addItem(.separator())
        for (title, code) in [("Inicio", 3), ("Atrás", 4), ("Reproducir / Pausa", 85),
                              ("Subir volumen", 24), ("Bajar volumen", 25), ("Silenciar", 164)] {
            let it = m.addItem(withTitle: title, action: #selector(sendTag(_:)), keyEquivalent: "")
            it.target = self; it.tag = code
        }
        m.addItem(.separator())
        invertItem = m.addItem(withTitle: "Invertir dirección del deslizamiento", action: #selector(toggleInvert), keyEquivalent: "")
        invertItem.target = self
        autoOpenItem = m.addItem(withTitle: "Abrir el control al encender la TV", action: #selector(toggleAutoOpen), keyEquivalent: "")
        autoOpenItem.target = self
        m.addItem(.separator())
        let power = m.addItem(withTitle: "Apagar TV", action: #selector(sendTag(_:)), keyEquivalent: "")
        power.target = self; power.tag = 26
        m.addItem(withTitle: "Salir de Control TV", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        return m
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        invertItem.state = defaults.bool(forKey: "invertSwipe") ? .on : .off
        autoOpenItem.state = defaults.bool(forKey: "autoOpen") ? .on : .off
    }

    @objc func sendTag(_ sender: NSMenuItem) { press(sender.tag, sender.title) }
    @objc func toggleInvert() { defaults.set(!defaults.bool(forKey: "invertSwipe"), forKey: "invertSwipe") }
    @objc func toggleAutoOpen() { defaults.set(!defaults.bool(forKey: "autoOpen"), forKey: "autoOpen") }

    @objc func openControl() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 400),
                             styleMask: [.titled, .closable, .miniaturizable],
                             backing: .buffered, defer: false)
            w.title = "Control TV"
            w.isReleasedWhenClosed = false
            w.level = .floating
            w.delegate = self
            let v = ControlView(frame: w.contentView!.bounds, app: self)
            v.autoresizingMask = [.width, .height]
            w.contentView = v
            w.center()
            window = w
            controlView = v
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(controlView)
        controlView?.refresh()
    }

    func windowDidBecomeKey(_ n: Notification) { controlView?.refresh() }
    func windowDidResignKey(_ n: Notification) { controlView?.refresh() }

    /// Instala (o actualiza) lo soltado en la ventana, mostrando el avance.
    func installAPKs(_ files: [URL]) {
        guard let s = serial else {
            controlView?.show("La TV no está conectada", hold: 3)
            return
        }
        guard installer == nil else {
            NSSound.beep()
            controlView?.show("Espera a que termine la instalación", hold: 2.5)
            return
        }
        let inst = Installer(serial: s)
        inst.onProgress = { [weak self] t, f, d in
            DispatchQueue.main.async { if self?.installer === inst { self?.controlView?.setProgress(t, f, d) } }
        }
        installer = inst
        controlView?.setProgress("Preparando…", nil, files.map(\.lastPathComponent).joined(separator: ", "))
        item.button?.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: "Instalando")
        log("Instalando: \(files.map(\.path))")
        installQ.async {
            let (ok, bad) = inst.run(files)
            log("Instalación terminada. OK: \(ok) · Errores: \(bad)")
            DispatchQueue.main.async {
                self.installer = nil
                self.controlView?.hideProgress()
                let img = NSImage(systemSymbolName: "tv", accessibilityDescription: "Control TV")
                img?.isTemplate = true
                self.item.button?.image = img
                if bad.isEmpty {
                    self.controlView?.show(ok.count > 1 ? "✓ \(ok.count) apps instaladas" : "✓ Instalada en la TV", hold: 5)
                    NSSound(named: "Glass")?.play()
                } else if inst.cancelled {
                    self.controlView?.show("Instalación cancelada", hold: 4)
                } else {
                    self.controlView?.show(ok.isEmpty ? "✗ No se pudo instalar" : "Algunas no se instalaron", hold: 5)
                    let a = NSAlert()
                    a.alertStyle = .warning
                    a.messageText = "No se pudo instalar en la TV"
                    a.informativeText = (ok.isEmpty ? "" : "Instaladas: \(ok.joined(separator: ", "))\n\n") + bad.joined(separator: "\n\n")
                    if let w = self.window, w.isVisible { a.beginSheetModal(for: w) } else { a.runModal() }
                }
            }
        }
    }

    @objc func cancelInstall() {
        controlView?.cancelling()
        installer?.cancel()
    }

    func press(_ code: Int, _ label: String) {
        sender.key(code)
        controlView?.show(label)
    }

    // MARK: Subtítulos (app "Subtítulos TV" que dibuja el .srt encima de cualquier app)

    var subsOn = false
    let subsQ = DispatchQueue(label: "controltv.subs")

    /// Lee el .srt (UTF-8 o Windows-1252), lo pasa a la TV y lo empieza desde 0:00.
    func loadSubs(_ url: URL) {
        guard let s = serial else { controlView?.show("La TV no está conectada", hold: 3); return }
        controlView?.show("Cargando subtítulos…", hold: nil)
        subsQ.async {
            let err = self.pushSubs(url, serial: s)
            DispatchQueue.main.async {
                if let err = err {
                    log("Subtítulos: \(err)")
                    self.controlView?.show("✗ \(err)", hold: 6)
                    return
                }
                self.subsOn = true
                self.controlView?.setSubsVisible(true)
                self.controlView?.show("Subtítulos ▶ — usa Calzar para sincronizar", hold: 4)
            }
        }
    }

    private func pushSubs(_ url: URL, serial s: String) -> String? {
        guard let data = try? Data(contentsOf: url) else { return "No se pudo leer el archivo" }
        guard let text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .windowsCP1252)
                ?? String(data: data, encoding: .isoLatin1) else { return "El .srt tiene un formato de texto desconocido" }
        // App de la TV: instalarla si falta y darle permiso para dibujar encima.
        let ver = adb(["-s", s, "shell", "dumpsys package \(SUB_PKG) | grep -m1 versionCode="], timeout: 8)
        let installed = Int(ver.components(separatedBy: "versionCode=").dropFirst().first?
            .prefix(while: { $0.isNumber }) ?? "") ?? 0
        if installed < SUB_VERSION {
            guard let apk = Bundle.main.path(forResource: "SubtitulosTV", ofType: "apk") else {
                return "Falta SubtitulosTV.apk dentro de Control TV"
            }
            let (code, out) = adbFull(["-s", s, "install", "-r", apk], timeout: 60)
            if code != 0 || !out.contains("Success") { return "No se pudo instalar Subtítulos TV en la TV" }
        }
        // Permiso para dibujar encima + lista blanca de batería (si no, la TV no deja arrancar el servicio).
        // GET_USAGE_STATS: para saber qué app está al frente y ocultar los subtítulos en otras apps.
        adb(["-s", s, "shell", "appops set \(SUB_PKG) SYSTEM_ALERT_WINDOW allow; appops set \(SUB_PKG) GET_USAGE_STATS allow; cmd deviceidle whitelist +\(SUB_PKG)"], timeout: 8)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("controltv-sub.srt")
        do { try text.data(using: .utf8)!.write(to: tmp) } catch { return "No se pudo preparar el archivo" }
        let (code, out) = adbFull(["-s", s, "push", tmp.path, "/data/local/tmp/subtv.srt"], timeout: 30)
        if code != 0 { log("push srt: \(out)"); return "No se pudo copiar el .srt a la TV" }
        // La app solo puede leer su carpeta privada: se copia ahí con run-as (la app es depurable).
        let cp = adb(["-s", s, "shell", "run-as \(SUB_PKG) mkdir -p files && run-as \(SUB_PKG) cp /data/local/tmp/subtv.srt files/sub.srt && echo OK; rm -f /data/local/tmp/subtv.srt"], timeout: 10)
        if !cp.contains("OK") { log("run-as cp: \(cp)"); return "La app de subtítulos no pudo recibir el .srt" }
        subCmd("LOAD", "--es file sub.srt")
        return nil
    }

    func subCmd(_ action: String, _ extras: String = "") {
        sender.raw("am startservice -n \(SUB_PKG)/.Sub -a \(SUB_PKG).\(action) \(extras) >/dev/null 2>&1")
    }

    private func needSubs() -> Bool {
        if !subsOn { controlView?.show("Primero arrastra un .srt aquí", hold: 2.5) }
        return subsOn
    }
    func subShift(_ ms: Int) {
        guard needSubs() else { return }
        subCmd("SHIFT", "--el ms \(ms)")
        let s = String(format: "%g", Double(abs(ms)) / 1000).replacingOccurrences(of: ".", with: ",")
        controlView?.show(ms > 0 ? "Subtítulos +\(s) s" : "Subtítulos −\(s) s")
    }
    @objc func subBack() { subShift(-500) }
    @objc func subFwd() { subShift(500) }
    @objc func subBack5() { subShift(-5000) }
    @objc func subFwd5() { subShift(5000) }
    @objc func subCalzar() { if needSubs() { subCmd("CALZAR"); controlView?.show("Calzador: mira la TV") } }
    @objc func subMark() { if needSubs() { subCmd("MARK"); controlView?.show("✓ Calzado") } }
    func subPick(_ d: Int) { if needSubs() { subCmd("PICK", "--ei d \(d)"); controlView?.show(d < 0 ? "Frase anterior" : "Frase siguiente") } }
    @objc func subToggle() { if needSubs() { subCmd("TOGGLE"); controlView?.show("⏯ Subtítulos") } }
    var autoSync: AutoSync?
    /// Calzar solo: escucha con el micrófono, reconoce y salta el .srt al punto correcto.
    @objc func subAuto() {
        guard let s = serial else { controlView?.show("La TV no está conectada", hold: 3); return }
        guard autoSync == nil else { controlView?.show("Ya estoy escuchando…", hold: 2); return }
        let a = AutoSync(serial: s)
        autoSync = a
        a.status = { [weak self] t in DispatchQueue.main.async { self?.controlView?.show(t, hold: nil) } }
        subsQ.async {
            let r = a.run { ms in
                self.subCmd("SEEK", "--el ms \(ms)")
                self.subCmd("PLAY")
                self.subCmd("MSG", "--es t 'Calzado_automático_✓'")
            }
            DispatchQueue.main.async {
                self.autoSync = nil
                if r.ok { self.subsOn = true; self.controlView?.setSubsVisible(true); NSSound(named: "Glass")?.play() }
                self.controlView?.show(r.ok ? "✓ Calzado" : "✗ No se pudo calzar", hold: 5)
                if !r.ok {
                    let al = NSAlert(); al.messageText = "Calzador automático"; al.informativeText = r.message
                    if let w = self.window, w.isVisible { al.beginSheetModal(for: w) } else { al.runModal() }
                } else { log(r.message) }
            }
        }
    }

    @objc func subStop() {
        guard subsOn else { return }
        subCmd("STOP")
        subsOn = false
        controlView?.setSubsVisible(false)
        controlView?.show("Subtítulos quitados")
    }
    @objc func subSeekAsk() {
        guard needSubs() else { return }
        let a = NSAlert()
        a.messageText = "Ir a un tiempo de los subtítulos"
        a.informativeText = "Escribe minutos:segundos (ej. 12:30) u horas:minutos:segundos (1:05:00)."
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 160, height: 24))
        f.placeholderString = "12:30"
        a.accessoryView = f
        a.addButton(withTitle: "Ir")
        a.addButton(withTitle: "Cancelar")
        a.window.initialFirstResponder = f
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let parts = f.stringValue.split(separator: ":").map { Double($0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")) }
        guard !parts.isEmpty, parts.count <= 3, !parts.contains(where: { $0 == nil }) else {
            controlView?.show("Tiempo no válido", hold: 2); return
        }
        let secs = parts.reduce(0.0) { $0 * 60 + $1! }
        subCmd("SEEK", "--el ms \(Int(secs * 1000))")
        controlView?.show("Subtítulos → \(f.stringValue)")
    }

    // Teclado → TV
    func handleKey(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // ⌥↑ / ⌥↓ = elegir otra frase en el calzador de subtítulos.
        if mods.contains(.option), !mods.contains(.command), e.keyCode == 126 || e.keyCode == 125 {
            subPick(e.keyCode == 126 ? -1 : 1); return true
        }
        if mods.contains(.command) {
            switch e.keyCode {
            case 126: press(24, "Volumen +"); return true
            case 125: press(25, "Volumen −"); return true
            case 123: subShift(mods.contains(.option) ? -5000 : -500); return true
            case 124: subShift(mods.contains(.option) ? 5000 : 500); return true
            case 36, 76: subMark(); return true
            case 51: subStop(); return true
            default: break
            }
            switch (e.charactersIgnoringModifiers ?? "").lowercased() {
            case "w", "q": window?.close()
            case "h": press(3, "Inicio")
            case "k": subCalzar()
            case "t": subSeekAsk()
            case "l": subAuto()
            case "p":
                press(85, "Reproducir / Pausa")   // los subtítulos se pausan solos al callarse el video
            case "m": press(164, "Silenciar")
            case "v": if let s = NSPasteboard.general.string(forType: .string) { typeText(s) }
            default: break
            }
            return true
        }
        switch e.keyCode {
        case 123: press(21, "←")
        case 124: press(22, "→")
        case 125: press(20, "↓")
        case 126: press(19, "↑")
        case 36, 76: press(66, "OK")
        case 53:
            // Esc = Atrás. Mantenerlo apretado = Inicio (para salir de apps como Netflix).
            if !e.isARepeat { escHomeSent = false; press(4, "Atrás") }
            else if !escHomeSent { escHomeSent = true; press(3, "Inicio") }
        case 51: press(67, "Borrar")
        case 117: press(112, "Suprimir")
        case 48: press(61, "Tab")
        case 115: press(3, "Inicio")
        case 116: press(92, "Página arriba")
        case 121: press(93, "Página abajo")
        default:
            if let c = e.characters, !c.isEmpty { typeText(c) }
        }
        return true
    }

    func typeText(_ s: String) {
        var shown = ""
        var folded = false
        for ch in s {
            var c = ch
            if !(c.isASCII) {
                if let u = c.unicodeScalars.first?.value, u >= 0xF700 { continue }   // teclas F, etc.
                // ADB no puede escribir tildes ni ñ: se mandan sin tilde (á→a, ñ→n).
                let f = String(c).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                guard f.count == 1, let fc = f.first, fc.isASCII else { NSSound.beep(); continue }
                c = ch.isUppercase ? Character(f.uppercased()) : fc
                folded = true
            }
            switch c {
            case " ": sender.text("%s")
            case "@": sender.key(77)                      // en esta TV "@" por texto sale mal
            case "\n", "\r": sender.key(66)
            default:
                guard let a = c.asciiValue, a >= 0x21, a <= 0x7e else { continue }
                sender.text(String(c))
            }
            shown.append(c)
        }
        if !shown.isEmpty {
            controlView?.show(folded ? "\(shown.suffix(20)) (sin tilde)" : String(shown.suffix(20)))
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
