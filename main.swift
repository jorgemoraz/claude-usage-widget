// Uso de Claude — widgets flotantes para macOS
// Suscripciones (Claude y ChatGPT: % de la sesión de 5 h y de la semana, con su reinicio)
// y APIs de pago (OpenAI y Soniox: saldo y gasto del mes), con un personaje por servicio que se agobia según el uso.

import AppKit
import SwiftUI
import Security
import WebKit
import Carbon

// MARK: - Modelo de datos

struct UsageRow: Identifiable, Equatable {
    let id: String
    let label: String
    let percent: Double
    let resetsAt: Date?
    let window: TimeInterval
}

enum UsageError: LocalizedError, Equatable {
    case noCredentials, unauthorized, http(Int), badData, noOrg, needLogin

    var errorDescription: String? {
        switch self {
        case .noCredentials: return "No encuentro credenciales. Inicia sesión en Claude Code o añade tu sessionKey (clic derecho)."
        case .unauthorized: return "Sesión caducada. Abre Claude Code para renovarla o actualiza la sessionKey."
        case .http(let code): return "El servidor respondió con un error \(code)."
        case .badData: return "Respuesta inesperada del servidor."
        case .noOrg: return "No encuentro tu organización en claude.ai."
        case .needLogin: return "Inicia sesión en Claude: clic derecho › Iniciar sesión en claude.ai…"
        }
    }
}

// MARK: - Llavero (sessionKey propia del widget)

enum KeychainStore {
    static let service = "info.jorgemora.claudeusage"
    static let account = "sessionKey"

    private static var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func read() -> String? {
        var q = baseQuery
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data,
              let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty else { return nil }
        return s
    }

    static func save(_ value: String) {
        delete()
        var q = baseQuery
        q[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }

    static func delete() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}

// MARK: - Credenciales de Claude Code

enum ClaudeCodeCredentials {
    static func accessToken() -> String? {
        if let raw = run("/usr/bin/security", ["find-generic-password", "-s", "Claude Code-credentials", "-w"]),
           let token = extract(raw) {
            return token
        }
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/.credentials.json")
        if let data = try? Data(contentsOf: file),
           let s = String(data: data, encoding: .utf8),
           let token = extract(s) {
            return token
        }
        return nil
    }

    private static func extract(_ s: String) -> String? {
        guard let data = s.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let oauth = obj["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String,
              !token.isEmpty else { return nil }
        return token
    }

    private static func run(_ path: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - API

enum UsageAPI {
    static let browserUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    static let windows: [(key: String, label: String, span: TimeInterval)] = [
        ("five_hour", "Sesión (5 h)", 5 * 3600),
        ("seven_day", "Semana · todos los modelos", 7 * 86400),
        ("seven_day_opus", "Semana · Opus", 7 * 86400),
        ("seven_day_sonnet", "Semana · Sonnet", 7 * 86400),
    ]

    static func get(_ url: URL, headers: [String: String], completion: @escaping (Result<Data, Error>) -> Void) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.httpShouldHandleCookies = false
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        URLSession.shared.dataTask(with: req) { data, resp, err in
            if let err = err { return completion(.failure(err)) }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 || code == 403 { return completion(.failure(UsageError.unauthorized)) }
            guard (200..<300).contains(code), let data = data else { return completion(.failure(UsageError.http(code))) }
            completion(.success(data))
        }.resume()
    }

    static func viaClaudeCode(_ completion: @escaping (Result<[UsageRow], Error>) -> Void) {
        guard let token = ClaudeCodeCredentials.accessToken() else {
            return completion(.failure(UsageError.noCredentials))
        }
        let headers = ["Authorization": "Bearer \(token)",
                       "anthropic-beta": "oauth-2025-04-20",
                       "Accept": "application/json"]
        get(URL(string: "https://api.anthropic.com/api/oauth/usage")!, headers: headers) { r in
            completion(r.flatMap { d in Result { try parse(d) } })
        }
    }

    static func viaWeb(key: String, _ completion: @escaping (Result<[UsageRow], Error>) -> Void) {
        let headers = ["Cookie": "sessionKey=\(key)",
                       "User-Agent": browserUA,
                       "Accept": "application/json"]

        let fetchUsage: (String) -> Void = { org in
            get(URL(string: "https://claude.ai/api/organizations/\(org)/usage")!, headers: headers) { r in
                if case .failure(let e) = r, (e as? UsageError) == .unauthorized {
                    UserDefaults.standard.removeObject(forKey: "orgId")
                }
                completion(r.flatMap { d in Result { try parse(d) } })
            }
        }

        if let org = UserDefaults.standard.string(forKey: "orgId") {
            return fetchUsage(org)
        }

        get(URL(string: "https://claude.ai/api/organizations")!, headers: headers) { r in
            switch r {
            case .failure(let e):
                completion(.failure(e))
            case .success(let d):
                guard let orgs = (try? JSONSerialization.jsonObject(with: d)) as? [[String: Any]] else {
                    return completion(.failure(UsageError.noOrg))
                }
                let pick = orgs.first { ($0["capabilities"] as? [String])?.contains("chat") == true } ?? orgs.first
                guard let id = pick?["uuid"] as? String else { return completion(.failure(UsageError.noOrg)) }
                UserDefaults.standard.set(id, forKey: "orgId")
                fetchUsage(id)
            }
        }
    }

    static func parse(_ data: Data) throws -> [UsageRow] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageError.badData
        }
        let rows = windows.compactMap { w -> UsageRow? in
            guard let d = obj[w.key] as? [String: Any],
                  let u = (d["utilization"] as? NSNumber)?.doubleValue else { return nil }
            // Las ventanas por modelo solo se muestran si tienen consumo
            if w.key != "five_hour" && w.key != "seven_day" && u <= 0 { return nil }
            return UsageRow(id: w.key, label: w.label, percent: u,
                            resetsAt: parseDate(d["resets_at"] as? String), window: w.span)
        }
        if rows.isEmpty { throw UsageError.badData }
        return rows
    }

    static func parseDate(_ s: String?) -> Date? {
        guard let s = s else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        let stripped = s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return f.date(from: stripped)
    }
}

// MARK: - Actualización automática desde GitHub

enum Updater {
    static let repo = "jorgemoraz/claude-usage-widget"

    static var support: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ClaudeUsage")
    }

    static func read(_ name: String) -> String? {
        (try? String(contentsOf: support.appendingPathComponent(name), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var installed: String? { read("version") }

    static func latest(_ completion: @escaping (String?) -> Void) {
        // Solo cuentan los cambios del widget de Mac (no los de la app de Android)
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/commits?path=main.swift&per_page=1")!,
                             cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("ClaudeUsageWidget", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            guard (resp as? HTTPURLResponse)?.statusCode == 200, let data = data,
                  let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]],
                  let sha = list.first?["sha"] as? String, sha.count == 40 else { return completion(nil) }
            completion(sha)
        }.resume()
    }

    /// Lanza el instalador en su propia sesión para que sobreviva al reinicio del widget.
    static func install(_ sha: String) -> Bool {
        let log = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ClaudeUsage-update.log").path
        let cmd = "curl -fsSL https://raw.githubusercontent.com/\(repo)/\(sha)/instalar.sh | /bin/bash -s -- --auto \(sha) >> '\(log)' 2>&1"
        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        posix_spawnattr_setflags(&attr, Int16(0x0400)) // POSIX_SPAWN_SETSID
        defer { posix_spawnattr_destroy(&attr) }
        let parts: [String] = ["/bin/bash", "-c", cmd]
        var args: [UnsafeMutablePointer<CChar>?] = parts.map { strdup($0) }
        args.append(nil)
        defer { args.forEach { free($0) } }
        var pid: pid_t = 0
        return posix_spawn(&pid, "/bin/bash", nil, &attr, args, environ) == 0
    }
}

// MARK: - Sesión de claude.ai dentro de la app

/// Navegador interno e invisible con su propia sesión de claude.ai. El usuario inicia sesión
/// una vez en una ventanita y las consultas de uso se hacen desde esa misma sesión,
/// como lo haría la web, sin copiar cookies ni tener Claude Code.
final class WebSession: NSObject, WKNavigationDelegate {
    static let shared = WebSession()
    static let safariUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    private var web: WKWebView?
    private var ready = false
    private var waiters: [() -> Void] = []
    private var loginWindow: NSWindow?
    private var loginWeb: WKWebView?
    private var pollTimer: Timer?
    var onLogin: (() -> Void)?

    private func makeWeb() -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        let w = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 680), configuration: cfg)
        w.customUserAgent = WebSession.safariUA
        return w
    }

    private func whenReady(_ f: @escaping () -> Void) {
        if ready { return f() }
        waiters.append(f)
        guard web == nil else { return }
        let w = makeWeb()
        w.navigationDelegate = self
        web = w
        w.load(URLRequest(url: URL(string: "https://claude.ai/")!))
    }

    private func flush() {
        let w = waiters
        waiters = []
        w.forEach { $0() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === web else { return }
        ready = true
        flush()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(webView) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(webView) }

    private func failed(_ webView: WKWebView) {
        guard webView === web else { return }
        web = nil
        ready = false
        flush()
    }

    func fetchUsage(_ completion: @escaping (Result<[UsageRow], Error>) -> Void) {
        DispatchQueue.main.async {
            self.whenReady {
                guard let w = self.web else { return completion(.failure(UsageError.http(0))) }
                let js = """
                const o = await fetch('/api/organizations', {credentials: 'include'});
                if (o.status !== 200) return {status: o.status, body: ''};
                const orgs = await o.json();
                const org = orgs.find(x => (x.capabilities || []).includes('chat')) || orgs[0];
                if (!org) return {status: 404, body: ''};
                const r = await fetch('/api/organizations/' + org.uuid + '/usage', {credentials: 'include'});
                return {status: r.status, body: await r.text()};
                """
                w.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { result in
                    switch result {
                    case .failure(let e):
                        completion(.failure(e))
                    case .success(let v):
                        guard let d = v as? [String: Any], let status = (d["status"] as? NSNumber)?.intValue else {
                            return completion(.failure(UsageError.badData))
                        }
                        if status == 401 || status == 403 { return completion(.failure(UsageError.needLogin)) }
                        guard status == 200, let body = (d["body"] as? String)?.data(using: .utf8) else {
                            return completion(.failure(UsageError.http(status)))
                        }
                        completion(Result { try UsageAPI.parse(body) })
                    }
                }
            }
        }
    }

    private func hasSession(_ done: @escaping (Bool) -> Void) {
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
            done(cookies.contains { $0.name == "sessionKey" && $0.domain.hasSuffix("claude.ai") })
        }
    }

    /// Ventana para iniciar sesión en claude.ai. Se cierra sola en cuanto hay sesión.
    func showLogin() {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            if let w = self.loginWindow, w.isVisible { return w.makeKeyAndOrderFront(nil) }
            let web = self.makeWeb()
            web.load(URLRequest(url: URL(string: "https://claude.ai/login")!))
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 680),
                               styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            win.title = "Inicia sesión en Claude · Uso de Claude"
            win.contentView = web
            win.isReleasedWhenClosed = false
            win.level = .floating
            win.center()
            self.loginWindow = win
            self.loginWeb = web
            win.makeKeyAndOrderFront(nil)
            self.pollTimer?.invalidate()
            self.pollTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
                guard let self = self else { return t.invalidate() }
                guard self.loginWindow?.isVisible == true else {
                    t.invalidate(); self.loginWeb = nil; return
                }
                self.hasSession { ok in
                    DispatchQueue.main.async {
                        guard ok, let path = self.loginWeb?.url?.path,
                              !path.hasPrefix("/login"), !path.contains("magic-link") else { return }
                        t.invalidate()
                        self.loginWindow?.close()
                        self.loginWindow = nil
                        self.loginWeb = nil
                        self.web = nil
                        self.ready = false
                        self.onLogin?()
                    }
                }
            }
        }
    }
}

// MARK: - ChatGPT (límites de Codex)

/// Lee los límites de uso del plan de ChatGPT a través de la sesión de Codex del Mac.
/// Es un endpoint interno de OpenAI (el que usa el /status de Codex): puede cambiar sin aviso.
enum CodexAPI {
    static var authFile: URL {
        let env = ProcessInfo.processInfo.environment["CODEX_HOME"]
        let base = env.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        return base.appendingPathComponent("auth.json")
    }

    static var available: Bool { FileManager.default.fileExists(atPath: authFile.path) }

    enum CodexError: LocalizedError {
        case noLogin, expired, http(Int), badData
        var errorDescription: String? {
            switch self {
            case .noLogin: return "Inicia sesión en Codex con tu cuenta de ChatGPT para ver este uso."
            case .expired: return "Sesión de Codex caducada: abre Codex un momento para renovarla."
            case .http(let c): return "ChatGPT respondió con un error \(c)."
            case .badData: return "Respuesta inesperada de ChatGPT."
            }
        }
    }

    static func credentials() -> (token: String, account: String?)? {
        guard let data = try? Data(contentsOf: authFile),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tokens = obj["tokens"] as? [String: Any],
              let token = tokens["access_token"] as? String, !token.isEmpty else { return nil }
        return (token, tokens["account_id"] as? String)
    }

    /// Intenta la API y, si falla, lee los límites que Codex apunta en sus registros locales.
    static func fetch(_ completion: @escaping (Result<[UsageRow], Error>) -> Void) {
        fetchAPI { r in
            if case .success = r { return completion(r) }
            if let rows = CodexLog.latest() { return completion(.success(rows)) }
            completion(r)
        }
    }

    static func fetchAPI(_ completion: @escaping (Result<[UsageRow], Error>) -> Void) {
        guard let c = credentials() else { return completion(.failure(CodexError.noLogin)) }
        var req = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/wham/usage")!,
                             cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.httpShouldHandleCookies = false
        req.setValue("Bearer \(c.token)", forHTTPHeaderField: "Authorization")
        if let a = c.account { req.setValue(a, forHTTPHeaderField: "chatgpt-account-id") }
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("codex_cli_rs", forHTTPHeaderField: "originator")
        req.setValue("codex_cli_rs", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, resp, err in
            if let err = err { return completion(.failure(err)) }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 { return completion(.failure(CodexError.expired)) }
            guard (200..<300).contains(code), let data = data else { return completion(.failure(CodexError.http(code))) }
            completion(Result { try parse(data) })
        }.resume()
    }

    static func parse(_ data: Data) throws -> [UsageRow] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rl = obj["rate_limit"] as? [String: Any] else { throw CodexError.badData }
        var rows: [UsageRow] = []
        for key in ["primary_window", "secondary_window"] {
            guard let w = rl[key] as? [String: Any],
                  let used = (w["used_percent"] as? NSNumber)?.doubleValue else { continue }
            let span = (w["limit_window_seconds"] as? NSNumber)?.doubleValue ?? (key == "primary_window" ? 18000 : 604800)
            var reset: Date?
            if let at = (w["reset_at"] as? NSNumber)?.doubleValue {
                reset = Date(timeIntervalSince1970: at)
            } else if let after = (w["reset_after_seconds"] as? NSNumber)?.doubleValue {
                reset = Date().addingTimeInterval(after)
            }
            let label: String
            if span >= 6 * 86400 { label = "Semana" }
            else if abs(span - 18000) < 60 { label = "Sesión (5 h)" }
            else { label = "Ventana de \(Int((span / 3600).rounded())) h" }
            rows.append(UsageRow(id: "gpt_" + key, label: label, percent: used, resetsAt: reset, window: span))
        }
        if rows.isEmpty { throw CodexError.badData }
        return rows
    }
}

/// Codex guarda en cada sesión (~/.codex/sessions/…/rollout-*.jsonl) los límites del plan
/// que le devuelve OpenAI. Se lee solo el último registro de límites, nada de las conversaciones.
enum CodexLog {
    static var sessionsDir: URL { CodexAPI.authFile.deletingLastPathComponent().appendingPathComponent("sessions") }

    static func newestFile() -> URL? {
        let fm = FileManager.default
        guard let en = fm.enumerator(at: sessionsDir, includingPropertiesForKeys: [.contentModificationDateKey],
                                     options: [.skipsHiddenFiles]) else { return nil }
        var best: (URL, Date)?
        for case let u as URL in en where u.lastPathComponent.hasPrefix("rollout-") && u.pathExtension == "jsonl" {
            let d = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if best == nil || d > best!.1 { best = (u, d) }
        }
        return best?.0
    }

    static func latest() -> [UsageRow]? {
        guard let file = newestFile(), let h = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let chunk: UInt64 = 512 * 1024
        try? h.seek(toOffset: size > chunk ? size - chunk : 0)
        guard let data = try? h.readToEnd(), let text = String(data: data, encoding: .utf8) else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for line in text.split(separator: "\n").reversed() where line.contains("\"rate_limits\"") {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let payload = obj["payload"] as? [String: Any],
                  let rl = payload["rate_limits"] as? [String: Any] else { continue }
            let stamp = (obj["timestamp"] as? String).flatMap { iso.date(from: $0) } ?? Date()
            var rows: [UsageRow] = []
            for key in ["primary", "secondary"] {
                guard let w = rl[key] as? [String: Any],
                      var used = (w["used_percent"] as? NSNumber)?.doubleValue else { continue }
                let span = ((w["window_minutes"] as? NSNumber)?.doubleValue ?? (key == "primary" ? 300 : 10080)) * 60
                var reset: Date?
                if let at = (w["resets_at"] as? NSNumber)?.doubleValue { reset = Date(timeIntervalSince1970: at) }
                else if let s = (w["resets_in_seconds"] as? NSNumber)?.doubleValue { reset = stamp.addingTimeInterval(s) }
                if let r = reset, r < Date() { used = 0; reset = nil }   // la ventana ya se reinició
                let label = span >= 6 * 86400 ? "Semana" : (abs(span - 18000) < 120 ? "Sesión (5 h)" : "Ventana de \(Int((span / 3600).rounded())) h")
                rows.append(UsageRow(id: "gpt_" + key, label: label, percent: used, resetsAt: reset, window: span))
            }
            if !rows.isEmpty { return rows }
        }
        return nil
    }
}

// MARK: - Gastos del mes (cerebro de Moni)

/// Gastos y tokens del mes que calcula el cerebro de Moni en este Mac (http://127.0.0.1:8765/gastos).
/// Solo aparece si el cerebro está instalado: lee su token de ~/.config/companero/token. Nada sale del Mac.
struct MonthSpend: Equatable {
    struct Line: Equatable, Identifiable { let id: String; let name: String; let detail: String }
    var month = ""
    var spentEUR = 0.0          // gastado de verdad hasta hoy (APIs + cuotas prorrateadas + luz)
    var forecastEUR = 0.0       // previsto a fin de mes
    var tokens = 0.0, tokensApps = 0.0, tokensAPIs = 0.0
    var apiUSD = 0.0, budgetUSD: Double?
    var savedEUR = 0.0          // lo que costaría a precio de API lo que va con suscripción, menos las cuotas
    var apps: [Line] = []       // Claude Code, Codex, Hermes: tokens del mes
    var apis: [Line] = []       // OpenAI, Soniox…: gasto y tokens del mes
    var apiByName: [String: Double] = [:]   // gasto del mes en $ por API (nombre en minúsculas)

    func apiUSD(_ name: String) -> Double? {
        apiByName.first { $0.key.contains(name) }?.value
    }
}

enum MoniAPI {
    static let base = "http://127.0.0.1:8765"
    static var tokenFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/companero/token")
    }
    static var token: String? {
        (try? String(contentsOf: tokenFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static var available: Bool { token?.isEmpty == false }
    static var panelURL: URL? { token.flatMap { URL(string: base + "/panel?token=" + $0) } }

    enum MoniError: LocalizedError {
        case noToken, down, http(Int), badData
        var errorDescription: String? {
            switch self {
            case .noToken: return "No encuentro el cerebro de Moni en este Mac."
            case .down: return "El cerebro de Moni no responde."
            case .http(let c): return "El cerebro de Moni respondió con un error \(c)."
            case .badData: return "Respuesta inesperada del cerebro de Moni."
            }
        }
    }

    static func fetch(_ completion: @escaping (Result<MonthSpend, Error>) -> Void) {
        guard let t = token, !t.isEmpty else { return completion(.failure(MoniError.noToken)) }
        var req = URLRequest(url: URL(string: base + "/gastos")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
        req.httpShouldHandleCookies = false
        URLSession.shared.dataTask(with: req) { data, resp, err in
            if err != nil { return completion(.failure(MoniError.down)) }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code), let data = data else { return completion(.failure(MoniError.http(code))) }
            completion(Result { try parse(data) })
        }.resume()
    }

    static func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }

    static func parse(_ data: Data) throws -> MonthSpend {
        guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let t = o["totales"] as? [String: Any] else { throw MoniError.badData }
        var s = MonthSpend()
        s.month = o["mes"] as? String ?? ""
        s.spentEUR = num(t["real_eur_hasta_hoy"]); s.forecastEUR = num(t["real_eur_mes_previsto"])
        s.tokens = num(t["tokens"]); s.tokensApps = num(t["tokens_suscripciones"]); s.tokensAPIs = num(t["tokens_apis"])
        s.savedEUR = num(t["ahorro_suscripciones_eur"])
        let moni = o["moni"] as? [String: Any] ?? [:]
        s.apiUSD = num(moni["usd"]); s.budgetUSD = (moni["presupuesto_usd"] as? NSNumber)?.doubleValue
        for (key, name) in [("claude", "Claude Code"), ("codex", "Codex"), ("hermes", "Hermes")] {
            let a = o[key] as? [String: Any] ?? [:]
            s.apps.append(.init(id: key, name: name, detail: tokensText(num(a["tokens"]))))
        }
        for a in o["apis"] as? [[String: Any]] ?? [] {
            let usd = num(a["usd"]), tok = num(a["tokens"]), min = num(a["minutos"])
            if let n = a["nombre"] as? String { s.apiByName[n.lowercased()] = usd }
            guard usd > 0 || tok > 0 else { continue }
            var d = String(format: "%.2f $", usd)
            if tok > 0 { d += " · " + tokensText(tok) }
            if min >= 1 { d += " · \(Int(min.rounded())) min" }
            s.apis.append(.init(id: a["nombre"] as? String ?? UUID().uuidString, name: a["nombre"] as? String ?? "API", detail: d))
        }
        return s
    }
}

func tokensText(_ n: Double) -> String {
    if n >= 1e9 { return String(format: "%.1f mil M", n / 1e9) }
    if n >= 1e6 { return String(format: "%.0f M", n / 1e6) }
    if n >= 1e3 { return String(format: "%.0f mil", n / 1e3) }
    return "\(Int(n))"
}

func euros(_ v: Double) -> String {
    let f = NumberFormatter()
    f.locale = Locale(identifier: "es_ES"); f.numberStyle = .currency; f.currencyCode = "EUR"
    f.maximumFractionDigits = v >= 100 ? 0 : 2
    return f.string(from: NSNumber(value: v)) ?? String(format: "%.2f €", v)
}

// MARK: - APIs de pago: saldo y gasto

/// Claves guardadas en el Llavero de este Mac (cuenta = nombre del servicio)
enum Secret {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: KeychainStore.service,
         kSecAttrAccount as String: account]
    }

    /// Copia en un archivo privado (solo legible por este usuario). Va por delante del Llavero:
    /// al recompilarse la app, el Llavero puede negarse a sustituir una clave antigua sin avisar.
    private static func file(_ account: String) -> URL { Updater.support.appendingPathComponent(".\(account).clave") }

    static func read(_ account: String) -> String? {
        if let s = try? String(contentsOf: file(account), encoding: .utf8) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data,
              let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty else { return nil }
        return s
    }

    static func save(_ value: String, _ account: String) {
        SecItemDelete(query(account) as CFDictionary)
        let f = file(account)
        try? FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: f.path, contents: Data(value.trimmingCharacters(in: .whitespacesAndNewlines).utf8),
                                       attributes: [.posixPermissions: 0o600])
    }

    static func delete(_ account: String) {
        SecItemDelete(query(account) as CFDictionary)
        try? FileManager.default.removeItem(at: file(account))
    }

    /// Para los mensajes de error: solo el principio, nunca la clave entera
    static func hint(_ account: String) -> String {
        guard let k = read(account) else { return "ninguna" }
        return String(k.prefix(k.hasPrefix("snx_") ? 9 : k.hasPrefix("sk-ant-") ? 12 : 4)) + "…"
    }
}

/// Número que puede venir como número o como texto ("12.40")
func dnum(_ v: Any?) -> Double? {
    if let n = v as? NSNumber { return n.doubleValue }
    if let s = v as? String { return Double(s) }
    return nil
}

func dollars(_ v: Double) -> String {
    let f = NumberFormatter()
    f.locale = Locale(identifier: "es_ES")
    f.numberStyle = .currency
    f.currencyCode = "USD"
    f.currencySymbol = "$"
    f.minimumFractionDigits = v >= 100 ? 0 : 2
    f.maximumFractionDigits = v >= 100 ? 0 : 2
    return f.string(from: NSNumber(value: v)) ?? String(format: "%.2f $", v)
}

/// Saldo y gasto de una API de pago
struct Wallet: Equatable {
    var available: Double?      // saldo que queda
    var used: Double?           // gastado del saldo cargado (acumulado)
    var granted: Double?        // total cargado
    var month: Double?          // gastado este mes
    var budget: Double?         // tope del mes, si lo hay
    var today: Double?          // gastado hoy
    var source = ""

    /// 0–100: cuánto se ha consumido. Decide el humor del personaje.
    var level: Double? {
        if let g = granted, g > 0, let u = used { return min(100, max(0, 100 * u / g)) }
        if let a = available, let u = used, a + u > 0 { return min(100, max(0, 100 * u / (a + u))) }
        if let b = budget, b > 0, let m = month { return min(100, max(0, 100 * m / b)) }
        return nil
    }
}

enum APIError: LocalizedError {
    case noKey(String), needLogin(String), http(String, Int), badData(String), badKey, setup(String), message(String)
    var errorDescription: String? {
        switch self {
        case .noKey(let s): return "Falta la clave de \(s): clic derecho › Clave de la API de \(s)…"
        case .needLogin(let s): return "Inicia sesión en \(s) para ver el saldo: clic derecho › Iniciar sesión en \(s)…"
        case .http(let s, let c): return "\(s) respondió con un error \(c)."
        case .badData(let s): return "Respuesta inesperada de \(s)."
        case .badKey: return "Esa es una clave de proyecto. Soniox pide una de organización (snx_org_…): Settings › Organization API keys."
        case .setup(let s), .message(let s): return s
        }
    }
    /// Falta conectarlo (clave o sesión): no es un fallo, es que aún no se ha configurado
    var isSetup: Bool {
        switch self {
        case .noKey, .needLogin, .setup: return true
        default: return false
        }
    }
}

/// Soniox: saldo prepago y gasto del mes con la API oficial (clave guardada en el Llavero)
enum SonioxAPI {
    static let account = "soniox"
    static var key: String? { Secret.read(account) }

    static func get(_ path: String, _ key: String, _ done: @escaping (Result<[String: Any], Error>) -> Void) {
        var req = URLRequest(url: URL(string: "https://api.soniox.com/v1/" + path)!,
                             cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { data, resp, err in
            if let err = err { return done(.failure(err)) }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, let data = data,
                  let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return done(.failure(APIError.http("Soniox", code)))
            }
            done(.success(o))
        }.resume()
    }

    static func fetch(_ done: @escaping (Result<Wallet, Error>) -> Void) {
        guard let k = key else { return done(.failure(APIError.noKey("Soniox"))) }
        if k.hasPrefix("snx_proj_") { return done(.failure(APIError.badKey)) }
        get("organization/balance", k) { r1 in
            get("organization/usage/monthly", k) { r2 in
                var w = Wallet(source: "Soniox")
                if case .success(let b) = r1 {
                    w.available = dnum(b["available_balance_usd"])
                    w.used = dnum(b["used_balance_usd"])
                    if let a = w.available, let u = w.used { w.granted = a + u }
                }
                if case .success(let m) = r2 {
                    w.month = dnum(m["usage_usd"])
                    w.budget = dnum(m["monthly_budget_usd"])
                }
                if w.available == nil && w.month == nil {
                    if case .failure(APIError.http(_, 401)) = r1 {
                        return done(.failure(APIError.http("Soniox (clave \(Secret.hint(account)))", 401)))
                    }
                    if case .failure(let e) = r1 { return done(.failure(e)) }
                    return done(.failure(APIError.badData("Soniox")))
                }
                done(.success(w))
            }
        }
    }
}

/// API de Claude (Anthropic): gasto del mes y de hoy con la API oficial de administración (cost_report).
/// Pide una clave de administrador (sk-ant-admin…), que solo existe en cuentas de organización.
/// Anthropic no da el saldo de créditos por API.
enum AnthropicAPI {
    static let account = "anthropic"
    static var key: String? { Secret.read(account) }

    static func fetch(_ done: @escaping (Result<Wallet, Error>) -> Void) {
        guard let k = key else {
            return done(.failure(APIError.setup("Falta la clave de administrador de la API de Claude: clic derecho › Clave de la API de Claude…")))
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC") ?? .current
        let now = Date()
        let start = cal.date(from: cal.dateComponents([.year, .month], from: now)) ?? now
        let today = cal.startOfDay(for: now)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        var total = 0.0, todayTotal = 0.0, pages = 0

        func page(_ token: String?) {
            var comps = URLComponents(string: "https://api.anthropic.com/v1/organizations/cost_report")!
            comps.queryItems = [URLQueryItem(name: "starting_at", value: iso.string(from: start)),
                                URLQueryItem(name: "limit", value: "31")]
            if let t = token { comps.queryItems?.append(URLQueryItem(name: "page", value: t)) }
            guard let url = comps.url else { return done(.failure(APIError.badData("la API de Claude"))) }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
            req.setValue(k, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            URLSession.shared.dataTask(with: req) { data, resp, err in
                if let err = err { return done(.failure(err)) }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200, let data = data,
                      let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let buckets = o["data"] as? [[String: Any]] else {
                    if code == 401 || code == 403 {
                        return done(.failure(APIError.message("La API de Claude no acepta la clave (\(Secret.hint(account))): tiene que ser de administrador (sk-ant-admin…). Error \(code).")))
                    }
                    return done(.failure(code == 200 ? APIError.badData("la API de Claude") : APIError.http("La API de Claude", code)))
                }
                // Los importes vienen en céntimos, como texto
                for b in buckets {
                    var sum = 0.0
                    for r in b["results"] as? [[String: Any]] ?? [] { sum += (dnum(r["amount"]) ?? 0) / 100 }
                    total += sum
                    if let t = b["starting_at"] as? String, let d = iso.date(from: t), d >= today { todayTotal += sum }
                }
                pages += 1
                if (o["has_more"] as? Bool) == true, let next = o["next_page"] as? String, pages < 4 { return page(next) }
                done(.success(Wallet(month: total, today: todayTotal, source: "Anthropic")))
            }.resume()
        }
        page(nil)
    }
}

/// ElevenLabs: créditos del plan (usados, límite y reinicio) con su API oficial
struct ElevenCredits: Equatable {
    var used: Double
    var limit: Double
    var resetAt: Date?
    var window: TimeInterval
    var tier: String
    var percent: Double { limit > 0 ? min(100, max(0, 100 * used / limit)) : 0 }
}

enum ElevenAPI {
    static let account = "elevenlabs"
    static var key: String? { Secret.read(account) }

    static func fetch(_ done: @escaping (Result<ElevenCredits, Error>) -> Void) {
        guard let k = key else { return done(.failure(APIError.noKey("ElevenLabs"))) }
        var req = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/user/subscription")!,
                             cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue(k, forHTTPHeaderField: "xi-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { data, resp, err in
            if let err = err { return done(.failure(err)) }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, let data = data,
                  let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let used = dnum(o["character_count"]), let limit = dnum(o["character_limit"]) else {
                if code == 401 || code == 403 {
                    return done(.failure(APIError.http("ElevenLabs (la clave necesita permiso de lectura de «User»)", code)))
                }
                return done(.failure(code == 200 ? APIError.badData("ElevenLabs") : APIError.http("ElevenLabs", code)))
            }
            let reset = dnum(o["next_character_count_reset_unix"]).map { Date(timeIntervalSince1970: $0) }
            let period = (o["character_refresh_period"] as? String) ?? (o["billing_period"] as? String) ?? "monthly_period"
            let days: Double = period.hasPrefix("3_") ? 91 : period.hasPrefix("6_") ? 182 : period.hasPrefix("annual") ? 365 : 30
            done(.success(ElevenCredits(used: used, limit: limit, resetAt: reset, window: days * 86400,
                                        tier: (o["tier"] as? String) ?? "")))
        }.resume()
    }
}

/// OpenAI no da el saldo con una clave de API: se lee desde una sesión de platform.openai.com
/// iniciada dentro de la app (lo mismo que ve la página de facturación). Es una vía no oficial.
final class PlatformSession: NSObject, WKNavigationDelegate {
    static let shared = PlatformSession()

    private var web: WKWebView?
    private var ready = false
    private var waiters: [() -> Void] = []
    private var loginWindow: NSWindow?
    private var loginWeb: WKWebView?
    private var pollTimer: Timer?
    var onLogin: (() -> Void)?

    static let findToken = """
    const findTok = () => {
      let t = null;
      try { const o = JSON.parse(localStorage.getItem('oai-auth:onboard') || 'null'); if (o && o.accessToken) return o.accessToken; } catch (e) {}
      for (const st of [window.localStorage, window.sessionStorage]) {
        for (let i = 0; i < st.length; i++) {
          const v = st.getItem(st.key(i)) || '';
          if (v.indexOf('access_token') < 0) continue;
          try { const o = JSON.parse(v); const c = (o && o.body && o.body.access_token) || (o && o.access_token); if (c) t = c; } catch (e) {}
        }
      }
      return t;
    };
    let tok = findTok();
    if (!tok) {
      try { const s = await fetch('/api/auth/session', {credentials: 'include'}); if (s.status === 200) { const j = await s.json(); tok = j.accessToken || null; } } catch (e) {}
    }
    """

    static let walletJS = findToken + """
    if (!tok) return {status: 401, grants: '', usage: ''};
    let sess = null;
    try { const l = await fetch('https://api.openai.com/v1/dashboard/onboarding/login', {method: 'POST', headers: {'Authorization': 'Bearer ' + tok, 'Content-Type': 'application/json'}, body: '{}'}); if (l.status === 200) { const j = await l.json(); sess = j && j.user && j.user.session && j.user.session.sensitive_id; } } catch (e) {}
    const h = {'Authorization': 'Bearer ' + (sess || tok)};
    let gs = 0, gb = '';
    try { const g = await fetch('https://api.openai.com/v1/dashboard/billing/credit_grants', {headers: h}); gs = g.status; gb = await g.text(); } catch (e) { gs = -1; gb = String(e); }
    const d = new Date();
    const start = d.getUTCFullYear() + '-' + String(d.getUTCMonth() + 1).padStart(2, '0') + '-01';
    const end = new Date(Date.now() + 86400000).toISOString().slice(0, 10);
    let ub = '';
    try { const u = await fetch('https://api.openai.com/v1/dashboard/billing/usage?start_date=' + start + '&end_date=' + end, {headers: h}); if (u.status === 200) ub = await u.text(); } catch (e) {}
    return {status: gs, grants: gb, usage: ub};
    """

    private func makeWeb() -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        let w = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 720), configuration: cfg)
        w.customUserAgent = WebSession.safariUA
        return w
    }

    private func whenReady(_ f: @escaping () -> Void) {
        if ready { return f() }
        waiters.append(f)
        guard web == nil else { return }
        let w = makeWeb()
        w.navigationDelegate = self
        web = w
        w.load(URLRequest(url: URL(string: "https://platform.openai.com/")!))
    }

    private func flush() { let w = waiters; waiters = []; w.forEach { $0() } }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === web else { return }
        // La web monta la sesión con JavaScript: se le da un momento antes de consultar
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.ready = true; self.flush() }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(webView) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(webView) }
    private func failed(_ webView: WKWebView) {
        guard webView === web else { return }
        web = nil; ready = false; flush()
    }

    func fetchWallet(_ done: @escaping (Result<Wallet, Error>) -> Void) {
        DispatchQueue.main.async {
            self.whenReady {
                guard let w = self.web else { return done(.failure(APIError.http("OpenAI", 0))) }
                w.callAsyncJavaScript(PlatformSession.walletJS, arguments: [:], in: nil, in: .page) { result in
                    guard case .success(let v) = result, let d = v as? [String: Any] else {
                        return done(.failure(APIError.badData("OpenAI")))
                    }
                    let status = (d["status"] as? NSNumber)?.intValue ?? 0
                    var wallet = Wallet(source: "OpenAI")
                    if status == 200, let g = (d["grants"] as? String)?.data(using: .utf8),
                       let o = (try? JSONSerialization.jsonObject(with: g)) as? [String: Any] {
                        wallet.granted = dnum(o["total_granted"])
                        wallet.used = dnum(o["total_used"])
                        wallet.available = dnum(o["total_available"]) ?? dnum(o["total_paid_available"])
                    }
                    if let u = (d["usage"] as? String)?.data(using: .utf8),
                       let o = (try? JSONSerialization.jsonObject(with: u)) as? [String: Any],
                       let cents = dnum(o["total_usage"]) {
                        wallet.month = cents / 100
                    }
                    if wallet.available == nil && wallet.month == nil {
                        if status == 401 || status == 403 { return done(.failure(APIError.needLogin("OpenAI"))) }
                        return done(.failure(APIError.http("OpenAI", status)))
                    }
                    done(.success(wallet))
                }
            }
        }
    }

    /// Ventana para iniciar sesión en platform.openai.com. Se cierra sola al detectar la sesión.
    func showLogin() {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            if let w = self.loginWindow, w.isVisible { return w.makeKeyAndOrderFront(nil) }
            let web = self.makeWeb()
            web.load(URLRequest(url: URL(string: "https://platform.openai.com/login")!))
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 720),
                               styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            win.title = "Inicia sesión en OpenAI · Uso de Claude"
            win.contentView = web
            win.isReleasedWhenClosed = false
            win.level = .floating
            win.center()
            self.loginWindow = win
            self.loginWeb = web
            win.makeKeyAndOrderFront(nil)
            self.pollTimer?.invalidate()
            self.pollTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] t in
                guard let self = self, let lw = self.loginWeb, self.loginWindow?.isVisible == true else {
                    t.invalidate(); self?.loginWeb = nil; return
                }
                guard let path = lw.url?.path, !path.hasPrefix("/login"), !path.hasPrefix("/auth") else { return }
                lw.callAsyncJavaScript(PlatformSession.findToken + "\nreturn tok ? 1 : 0;", arguments: [:], in: nil, in: .page) { r in
                    guard case .success(let v) = r, (v as? NSNumber)?.intValue == 1 else { return }
                    t.invalidate()
                    self.loginWindow?.close()
                    self.loginWindow = nil
                    self.loginWeb = nil
                    self.web = nil
                    self.ready = false
                    self.onLogin?()
                }
            }
        }
    }
}


// MARK: - Estado

final class UsageModel: ObservableObject {
    @Published var rows: [UsageRow] = []
    @Published var error: String?
    @Published var loading = false
    @Published var lastUpdate: Date?
    @Published var source = ""
    @Published var celebrateUntil: Date = .distantPast
    @Published var gptRows: [UsageRow] = []
    @Published var gptError: String?
    @Published var showGPT: Bool = UserDefaults.standard.object(forKey: "showGPT") as? Bool ?? CodexAPI.available {
        didSet {
            UserDefaults.standard.set(showGPT, forKey: "showGPT")
            if showGPT { refreshGPT() }
            DispatchQueue.main.async { self.onChange?() }
        }
    }
    @Published var spend: MonthSpend?
    @Published var spendError: String?
    @Published var showSpend: Bool = UserDefaults.standard.object(forKey: "showSpend") as? Bool ?? MoniAPI.available {
        didSet {
            UserDefaults.standard.set(showSpend, forKey: "showSpend")
            if showSpend { refreshSpend() }
            DispatchQueue.main.async { self.onChange?() }
        }
    }
    @Published var updating = false
    let version = Updater.installed.map { String($0.prefix(7)) } ?? "local"
    @Published var openai: Wallet?
    @Published var openaiError: String?
    @Published var soniox: Wallet?
    @Published var sonioxError: String?
    @Published var eleven: ElevenCredits?
    @Published var elevenError: String?
    @Published var anthropic: Wallet?
    @Published var anthropicError: String?
    /// Servicios que aún no se han conectado (falta la clave o la sesión): el desplegable no les da tarjeta
    @Published var notSetUp: Set<Service> = []

    func mark(_ s: Service, _ e: Error?) {
        if let a = e as? APIError, a.isSetup { notSetUp.insert(s) } else { notSetUp.remove(s) }
    }

    var onChange: (() -> Void)?
    private var timer: Timer?
    private var updateTimer: Timer?

    func start() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in self?.refresh() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in self?.checkForUpdate() }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in self?.checkForUpdate() }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self?.refresh() }
        }
    }

    func checkForUpdate() {
        guard !updating, Updater.installed != nil else { return }
        Updater.latest { sha in
            DispatchQueue.main.async {
                guard let sha = sha, sha != Updater.installed, sha != Updater.read("failed") else { return }
                if Updater.install(sha) {
                    self.updating = true
                    // Si el instalador falla, se vuelve al estado normal al cabo de un rato
                    DispatchQueue.main.asyncAfter(deadline: .now() + 300) { self.updating = false }
                }
            }
        }
    }

    private var lastAPIFetch = Date.distantPast

    /// Saldo y gasto de las APIs de pago: cambian despacio, como mucho cada 10 minutos (o al tocar el widget)
    func refreshAPIs(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastAPIFetch) > 590 else { return }
        lastAPIFetch = Date()
        ElevenAPI.fetch { r in
            DispatchQueue.main.async {
                switch r {
                case .success(let c): self.eleven = c; self.elevenError = nil; self.mark(.elevenlabs, nil)
                case .failure(let e): self.elevenError = e.localizedDescription; self.mark(.elevenlabs, e)
                }
                self.onChange?()
            }
        }
        SonioxAPI.fetch { r in
            DispatchQueue.main.async {
                switch r {
                case .success(let w): self.soniox = w; self.sonioxError = nil; self.mark(.soniox, nil)
                case .failure(let e): self.sonioxError = e.localizedDescription; self.mark(.soniox, e)
                }
                self.onChange?()
            }
        }
        PlatformSession.shared.fetchWallet { r in
            DispatchQueue.main.async {
                switch r {
                case .success(let w): self.openai = w; self.openaiError = nil; self.mark(.openai, nil)
                case .failure(let e): self.openaiError = e.localizedDescription; self.mark(.openai, e)
                }
                self.onChange?()
            }
        }
        AnthropicAPI.fetch { r in
            DispatchQueue.main.async {
                switch r {
                case .success(let w): self.anthropic = w; self.anthropicError = nil; self.mark(.anthropic, nil)
                case .failure(let e): self.anthropicError = e.localizedDescription; self.mark(.anthropic, e)
                }
                self.onChange?()
            }
        }
    }

    func refreshGPT() {
        DispatchQueue.global(qos: .utility).async {
            CodexAPI.fetch { r in
                DispatchQueue.main.async {
                    switch r {
                    case .success(let rows): self.gptRows = rows; self.gptError = nil; self.notSetUp.remove(.chatgpt)
                    case .failure(let e):
                        self.gptError = e.localizedDescription
                        if case CodexAPI.CodexError.noLogin = e { self.notSetUp.insert(.chatgpt) } else { self.notSetUp.remove(.chatgpt) }
                    }
                    self.onChange?()
                }
            }
        }
    }

    private var lastSpendFetch = Date.distantPast

    /// Los gastos cambian despacio y calcularlos cuesta un poco al cerebro: como mucho cada 10 minutos.
    func refreshSpend(force: Bool = false) {
        guard showSpend, force || Date().timeIntervalSince(lastSpendFetch) > 590 else { return }
        lastSpendFetch = Date()
        MoniAPI.fetch { r in
            DispatchQueue.main.async {
                switch r {
                case .success(let s): self.spend = s; self.spendError = nil
                case .failure(let e): self.spendError = e.localizedDescription
                }
                self.onChange?()
            }
        }
    }

    func refresh() {
        refreshGPT()
        refreshSpend()
        refreshAPIs()
        guard !loading else { return }
        loading = true
        DispatchQueue.global(qos: .utility).async {
            // 1) Sesión de Claude Code, si la hay en este Mac
            UsageAPI.viaClaudeCode { r in
                if case .success = r { return self.finish(r, "Claude Code") }
                // 2) Sesión de claude.ai iniciada dentro de la propia app
                WebSession.shared.fetchUsage { r2 in
                    if case .success = r2 { return self.finish(r2, "claude.ai") }
                    // 3) sessionKey pegada a mano (opción avanzada)
                    if let key = KeychainStore.read() {
                        UsageAPI.viaWeb(key: key) { r3 in
                            if case .success = r3 { self.finish(r3, "claude.ai") } else { self.finish(r2, "claude.ai") }
                        }
                    } else {
                        self.finish(r2, "claude.ai")
                    }
                }
            }
        }
    }

    private var askedLogin = false

    private func finish(_ r: Result<[UsageRow], Error>, _ src: String) {
        DispatchQueue.main.async {
            self.loading = false
            switch r {
            case .success(let rows):
                // Si el uso de la sesión cae de golpe, es que se ha reiniciado: toca fiesta
                if let old = self.rows.first(where: { $0.id == "five_hour" })?.percent,
                   let new = rows.first(where: { $0.id == "five_hour" })?.percent,
                   old - new >= 15 {
                    self.celebrateUntil = Date().addingTimeInterval(6)
                }
                self.rows = rows
                self.error = nil
                self.lastUpdate = Date()
                self.source = src
            case .failure(let e):
                self.error = e.localizedDescription
                // Sin datos y sin sesión: abre la ventana de inicio de sesión (una vez por arranque)
                if self.rows.isEmpty, (e as? UsageError) == .needLogin, !self.askedLogin {
                    self.askedLogin = true
                    WebSession.shared.showLogin()
                }
            }
            self.onChange?()
        }
    }
}

// MARK: - Vistas

func usageColor(_ p: Double) -> Color {
    if p < 60 { return Color(red: 0.36, green: 0.80, blue: 0.50) }
    if p < 85 { return Color(red: 1.00, green: 0.68, blue: 0.26) }
    return Color(red: 1.00, green: 0.38, blue: 0.35)
}

func hourText(_ date: Date, now: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "es_ES")
    f.dateFormat = Calendar.current.isDate(date, inSameDayAs: now) ? "H.mm" : "EEE H.mm"
    return f.string(from: date)
}

func resetText(_ date: Date, now: Date) -> String {
    let s = Int(date.timeIntervalSince(now))
    if s <= 0 { return "Reiniciándose…" }
    let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
    let rel = d > 0 ? "\(d) d \(h) h" : (h > 0 ? "\(h) h \(m) min" : "\(max(m, 1)) min")
    return "Se reinicia en \(rel) · \(hourText(date, now: now))"
}

func agoText(_ date: Date, now: Date) -> String {
    let m = Int(now.timeIntervalSince(date)) / 60
    return m < 1 ? "ahora" : "hace \(m) min"
}

/// Fondo de cristal: Liquid Glass nativo en macOS 26 y, en versiones anteriores,
/// desenfoque con máscara redondeada real (para que las esquinas no se vean cuadradas).
struct GlassBackground: NSViewRepresentable {
    let radius: CGFloat

    func makeNSView(context: Context) -> NSView {
        if #available(macOS 26.0, *) {
            let g = NSGlassEffectView()
            g.cornerRadius = radius
            g.tintColor = NSColor.black.withAlphaComponent(0.28)
            return g
        }
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        v.maskImage = GlassBackground.mask(radius)
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if #available(macOS 26.0, *), let g = nsView as? NSGlassEffectView {
            g.cornerRadius = radius
        } else if let v = nsView as? NSVisualEffectView {
            v.maskImage = GlassBackground.mask(radius)
        }
    }

    static func mask(_ r: CGFloat) -> NSImage {
        let side = r * 2 + 1
        let img = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        img.resizingMode = .stretch
        return img
    }
}

// MARK: - Servicios

enum Service: String, CaseIterable, Codable, Identifiable {
    case claude, anthropic, chatgpt, openai, soniox, elevenlabs
    var id: String { rawValue }
    var title: String {
        switch self {
        case .claude: return "Claude"
        case .anthropic: return "API Claude"
        case .chatgpt: return "ChatGPT"
        case .openai: return "API OpenAI"
        case .soniox: return "API Soniox"
        case .elevenlabs: return "ElevenLabs"
        }
    }
    var short: String {
        switch self {
        case .claude: return "Claude"
        case .anthropic: return "API Cl."
        case .chatgpt: return "GPT"
        case .openai: return "OpenAI"
        case .soniox: return "Soniox"
        case .elevenlabs: return "11Labs"
        }
    }
    var sprite: String {
        switch self {
        case .claude, .anthropic: return "claude"
        case .chatgpt, .openai: return "chatgpt"
        case .soniox: return "soniox"
        case .elevenlabs: return "elevenlabs"
        }
    }
    var isAPI: Bool { self == .openai || self == .soniox || self == .anthropic }
    var nsColor: NSColor {
        switch self {
        case .claude, .anthropic: return NSColor(red: 0.96, green: 0.52, blue: 0.30, alpha: 1)
        case .chatgpt, .openai: return NSColor(red: 0.42, green: 0.86, blue: 0.72, alpha: 1)
        case .soniox: return NSColor(red: 0.33, green: 0.68, blue: 1.0, alpha: 1)
        case .elevenlabs: return NSColor(red: 0.66, green: 0.52, blue: 1.0, alpha: 1)
        }
    }
    var color: Color { Color(nsColor: nsColor) }
}

struct CardLine: Identifiable {
    let id: String
    let label: String
    let percent: Double?       // con barra si no es nil
    let value: String
    let reset: Date?
    let window: TimeInterval?
    var shortLabel: String? = nil
    var shortValue: String? = nil
}

/// Lo que se pinta de cada servicio, sea suscripción o API
struct Card {
    let service: Service
    var level: Double?         // 0–100, para el humor
    var headline = "–"         // número grande
    var short = "–"            // número para formatos pequeños
    var caption = ""
    var compact = ""           // una línea con lo esencial
    var lines: [CardLine] = []
    var error: String?
    var hasData = false
    var exhaustedUntil: Date?
}

func pctText(_ p: Double) -> String { "\(Int(p.rounded())) %" }

/// 12.340 · 1,2 M
func creditsText(_ v: Double) -> String {
    if v >= 1_000_000 { return String(format: "%.1f M", v / 1_000_000).replacingOccurrences(of: ".", with: ",") }
    let f = NumberFormatter(); f.locale = Locale(identifier: "es_ES"); f.numberStyle = .decimal; f.maximumFractionDigits = 0
    f.usesGroupingSeparator = true; f.groupingSize = 3
    return f.string(from: NSNumber(value: v.rounded())) ?? "\(Int(v))"
}

extension UsageModel {
    func card(_ s: Service) -> Card {
        switch s {
        case .claude: return subscriptionCard(s, rows, error)
        case .chatgpt: return subscriptionCard(s, gptRows, gptError)
        case .anthropic: return apiCard(s, anthropic ?? moniWallet("anthropic"), anthropicError)
        case .openai: return apiCard(s, openai ?? moniWallet("openai"), openaiError)
        case .soniox: return apiCard(s, soniox ?? moniWallet("soniox"), sonioxError)
        case .elevenlabs: return creditsCard(s, eleven, elevenError)
        }
    }

    /// ElevenLabs: créditos del plan, con su reinicio
    func creditsCard(_ s: Service, _ e: ElevenCredits?, _ error: String?) -> Card {
        var c = Card(service: s)
        c.error = error
        guard let e = e else { c.caption = "sin datos"; return c }
        c.hasData = true
        c.level = e.percent
        c.headline = pctText(e.percent)
        c.short = "\(Int(e.percent.rounded()))%"
        c.caption = "de los créditos" + (e.tier.isEmpty ? "" : " (\(e.tier))")
        let left = max(0, e.limit - e.used)
        c.compact = "créditos \(Int(e.percent.rounded()))% · quedan \(creditsText(left))"
        c.lines = [CardLine(id: "creditos", label: "Créditos usados", percent: e.percent,
                            value: "\(creditsText(e.used)) de \(creditsText(e.limit))", reset: e.resetAt, window: e.window,
                            shortLabel: "Créditos", shortValue: pctText(e.percent))]
        if e.percent >= 100 { c.exhaustedUntil = e.resetAt }
        return c
    }

    /// Si no hay saldo, al menos el gasto del mes que calcula el cerebro de Moni
    func moniWallet(_ name: String) -> Wallet? {
        guard let usd = spend?.apiUSD(name) else { return nil }
        return Wallet(month: usd, source: "Moni")
    }

    func subscriptionCard(_ s: Service, _ rows: [UsageRow], _ error: String?) -> Card {
        var c = Card(service: s)
        c.error = error
        guard !rows.isEmpty else { c.short = "–"; c.caption = "sin datos"; return c }
        c.hasData = true
        let session = rows.first { $0.window < 6 * 86400 }
        let week = rows.first { $0.window >= 6 * 86400 }
        c.level = rows.map(\.percent).max()
        let main = session ?? week!
        c.headline = pctText(main.percent)
        c.short = "\(Int(main.percent.rounded()))%"
        c.caption = session != nil ? "de la sesión (5 h)" : "de la semana"
        c.compact = "sem \(week.map { "\(Int($0.percent.rounded()))%" } ?? "–")  ·  5h \(session.map { "\(Int($0.percent.rounded()))%" } ?? "–")"
        c.lines = rows.map { CardLine(id: $0.id, label: $0.label, percent: $0.percent, value: pctText($0.percent),
                                      reset: $0.resetsAt, window: $0.window,
                                      shortLabel: $0.label.replacingOccurrences(of: " · todos los modelos", with: "")) }
        if let full = rows.first(where: { $0.percent >= 100 }) { c.exhaustedUntil = full.resetsAt }
        return c
    }

    func apiCard(_ s: Service, _ w: Wallet?, _ error: String?) -> Card {
        var c = Card(service: s)
        c.error = error
        guard let w = w else { c.caption = "sin datos"; return c }
        c.hasData = true
        c.level = w.level
        if let a = w.available {
            c.headline = dollars(a); c.short = dollars(a); c.caption = "de saldo"
        } else if let m = w.month {
            c.headline = dollars(m); c.short = dollars(m); c.caption = "gastado este mes"
        }
        var parts: [String] = []
        if let a = w.available { parts.append(dollars(a)) }
        if let m = w.month { parts.append("mes \(dollars(m))") }
        c.compact = parts.joined(separator: " · ")
        if let g = w.granted, g > 0, let u = w.used {
            c.lines.append(CardLine(id: "saldo", label: "Consumido del saldo", percent: min(100, 100 * u / g),
                                    value: "\(dollars(u)) de \(dollars(g))", reset: nil, window: nil,
                                    shortLabel: "Consumido", shortValue: pctText(min(100, 100 * u / g))))
        }
        if let m = w.month {
            if let b = w.budget, b > 0 {
                c.lines.append(CardLine(id: "mes", label: "Gastado este mes", percent: min(100, 100 * m / b),
                                        value: "\(dollars(m)) de \(dollars(b))", reset: nil, window: nil,
                                        shortLabel: "Mes", shortValue: dollars(m)))
            } else if w.available != nil {
                // Con el saldo en grande, el gasto del mes va en su línea (si no, ya es el titular)
                c.lines.append(CardLine(id: "mes", label: "Gastado este mes", percent: nil, value: dollars(m), reset: nil, window: nil,
                                        shortLabel: "Mes"))
            }
        }
        if let t = w.today {
            c.lines.append(CardLine(id: "hoy", label: "Gastado hoy", percent: nil, value: dollars(t), reset: nil, window: nil,
                                    shortLabel: "Hoy"))
        }
        if w.available == nil, w.source == "Moni" {
            c.lines.append(CardLine(id: "nota", label: "Saldo", percent: nil, value: "sin conectar", reset: nil, window: nil))
        }
        return c
    }
}

// MARK: Personajes (dibujos de Jorge, 4 estados × 3 fotogramas)

/// En las capturas de prueba no hay cristal real: se pinta un fondo oscuro
var renderingShots = false

enum Sprites {
    static var cache: [String: NSImage] = [:]

    static func image(_ who: String, row: Int, frame: Int) -> NSImage? {
        let name = "\(who)-\(row)-\(frame)"
        if let i = cache[name] { return i }
        let dirs = [Bundle.main.resourceURL?.appendingPathComponent("sprites"),
                    Updater.support.appendingPathComponent("sprites"),
                    ProcessInfo.processInfo.environment["WIDGET_SPRITES"].map { URL(fileURLWithPath: $0) }].compactMap { $0 }
        for d in dirs {
            if let i = NSImage(contentsOf: d.appendingPathComponent(name + ".png")) { cache[name] = i; return i }
        }
        return nil
    }

    /// 0 tranquilo · 1 preocupado · 2 sudando · 3 pánico
    static func row(_ level: Double?) -> Int {
        guard let l = level else { return 0 }
        if l >= 90 { return 3 }
        if l >= 75 { return 2 }
        if l >= 50 { return 1 }
        return 0
    }
}

func phrase(_ c: Card, _ now: Date) -> String {
    if !c.hasData { return c.service.isAPI ? "Sin datos de la API" : "Sin datos todavía" }
    if let r = c.exhaustedUntil { return "Fuera de combate · vuelve a las \(hourText(r, now: now))" }
    let row = Sprites.row(c.level)
    let list: [String]
    if c.service.isAPI, c.level == nil {
        // Solo se sabe el gasto, no el saldo: nada de presumir de cartera
        list = ["Llevo la cuenta", "Apuntando el gasto"]
    } else if c.service.isAPI {
        list = [["Cartera sana", "Hay saldo de sobra", "Gasta tranquilo"],
                ["Ojo con el gasto", "Gasta con cabeza"],
                ["Recarga pronto", "El saldo baja rápido"],
                ["¡Recarga ya!", "¡Me quedo sin saldo!"]][row]
    } else {
        list = [["A tope de energía", "Ritmo de crucero", "Pídeme lo que quieras"],
                ["Ojo, que baja", "Dosifícame un poco"],
                ["Esto se acaba", "Solo lo importante"],
                ["¡Últimas gotas!", "¡Que me apago!"]][row]
    }
    return list[Int(now.timeIntervalSinceReferenceDate / 90) % list.count]
}

struct SpriteView: View {
    let service: Service
    let level: Double?
    let size: CGFloat

    var body: some View {
        let row = Sprites.row(level)
        let interval = [0.55, 0.4, 0.26, 0.17][row]
        TimelineView(.periodic(from: Date(), by: interval)) { ctx in
            let f = Int(ctx.date.timeIntervalSinceReferenceDate / interval) % 3
            Group {
                if let img = Sprites.image(service.sprite, row: row, frame: f) {
                    Image(nsImage: img).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                } else {
                    Circle().fill(service.color)
                        .overlay(Text(String(service.short.prefix(1)))
                            .font(.system(size: size * 0.42, weight: .heavy, design: .rounded))
                            .foregroundColor(.black.opacity(0.7)))
                        .padding(size * 0.08)
                }
            }
            .frame(width: size, height: size)
        }
    }
}

// MARK: Formatos

enum WidgetLayout: String, CaseIterable, Identifiable, Codable {
    case libre, mini, compacto, normal, grande, horizontal, vertical
    var id: String { rawValue }
    var title: String {
        switch self {
        case .libre: return "Libre (estíralo desde la esquina)"
        case .mini: return "Mínima expresión"
        case .compacto: return "Pequeño"
        case .normal: return "Normal"
        case .grande: return "Grande"
        case .horizontal: return "Horizontal"
        case .vertical: return "Vertical"
        }
    }
}

/// Ajustes de cada widget: qué servicios muestra, formato, tamaño y si va siempre encima
struct PanelConfig: Codable, Equatable {
    var id = UUID().uuidString
    var services: [Service] = Service.allCases
    var layout: WidgetLayout = .normal
    var zoom: Double = 1
    var onTop = true
    /// Tarjetas una al lado de otra en vez de una debajo de otra
    var horizontal = false
    /// Tamaño de la ventana en el formato libre
    var width: Double = 520
    var height: Double = 330

    init(layout: WidgetLayout = .normal) { self.layout = layout }

    enum CodingKeys: String, CodingKey { case id, services, layout, zoom, onTop, horizontal, width, height }

    // Lee también los ajustes guardados por versiones anteriores (sin los campos nuevos)
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        services = (try? c.decodeIfPresent([Service].self, forKey: .services)) ?? Service.allCases
        layout = (try? c.decodeIfPresent(WidgetLayout.self, forKey: .layout)) ?? .normal
        zoom = try c.decodeIfPresent(Double.self, forKey: .zoom) ?? 1
        onTop = try c.decodeIfPresent(Bool.self, forKey: .onTop) ?? true
        horizontal = try c.decodeIfPresent(Bool.self, forKey: .horizontal) ?? false
        width = try c.decodeIfPresent(Double.self, forKey: .width) ?? 520
        height = try c.decodeIfPresent(Double.self, forKey: .height) ?? 330
    }
}

final class PanelSettings: ObservableObject {
    @Published var cfg: PanelConfig {
        didSet { onSave?(); DispatchQueue.main.async { self.onChange?() } }
    }
    var onSave: (() -> Void)?
    var onChange: (() -> Void)?
    init(_ c: PanelConfig) { cfg = c }

    static let zoomSteps: [Double] = [0.85, 1, 1.15, 1.3, 1.5, 1.75, 2]
    var canZoomIn: Bool { cfg.layout == .libre || cfg.zoom < (PanelSettings.zoomSteps.last ?? 2) - 0.001 }
    var canZoomOut: Bool { cfg.layout == .libre || cfg.zoom > (PanelSettings.zoomSteps.first ?? 1) + 0.001 }
    func zoomIn() {
        if cfg.layout == .libre { return resize(1.15) }
        if let n = PanelSettings.zoomSteps.first(where: { $0 > cfg.zoom + 0.001 }) { cfg.zoom = n }
    }
    func zoomOut() {
        if cfg.layout == .libre { return resize(1 / 1.15) }
        if let n = PanelSettings.zoomSteps.last(where: { $0 < cfg.zoom - 0.001 }) { cfg.zoom = n }
    }
    func resize(_ f: Double) {
        var c = cfg
        c.width = min(2400, max(160, c.width * f)); c.height = min(1600, max(70, c.height * f))
        cfg = c
    }

    /// Botón de horizontal / vertical
    func toggleOrientation() {
        var c = cfg
        switch c.layout {
        case .horizontal: c.layout = .vertical
        case .vertical: c.layout = .horizontal
        case .libre: (c.width, c.height) = (c.height, c.width)
        default: c.horizontal.toggle()
        }
        cfg = c
    }
    var isHorizontal: Bool {
        switch cfg.layout {
        case .horizontal, .mini: return !(cfg.layout == .mini && cfg.horizontal)
        case .vertical: return false
        case .libre: return cfg.width >= cfg.height
        default: return cfg.horizontal
        }
    }

    func toggle(_ s: Service) {
        if cfg.services.contains(s) {
            if cfg.services.count > 1 { cfg.services.removeAll { $0 == s } }
        } else {
            cfg.services = Service.allCases.filter { cfg.services.contains($0) || $0 == s }
        }
    }
}

// MARK: Barras y líneas

/// Barra tipo batería: lo que QUEDA. Debajo, una línea fina con el tiempo que queda hasta el reinicio,
/// en la misma escala, para comparar de un vistazo: si la barra de uso es más corta que la del tiempo, vas rápido.
struct UsageBar: View {
    let percent: Double        // usado (0–100)
    let timeLeft: Double?      // fracción de tiempo que queda hasta el reinicio (0–1)
    var height: CGFloat = 7

    var body: some View {
        let left = max(0, min(100, 100 - percent))
        VStack(alignment: .leading, spacing: max(2, height * 0.35)) {
            GeometryReader { g in
                let c = usageColor(percent)
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.10))
                    Capsule()
                        .fill(LinearGradient(colors: [c.opacity(0.65), c], startPoint: .leading, endPoint: .trailing))
                        .frame(width: left > 0 ? max(height, g.size.width * CGFloat(left / 100)) : 0)
                        .shadow(color: c.opacity(0.55), radius: percent >= 85 ? 4 : 0)
                }
                .animation(.spring(response: 0.9, dampingFraction: 0.75), value: percent)
            }
            .frame(height: height)
            if let t = timeLeft {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.07))
                        Capsule().fill(Color(red: 0.55, green: 0.75, blue: 1).opacity(0.85))
                            .frame(width: max(2, g.size.width * CGFloat(t)))
                    }
                }
                .frame(height: max(2, height * 0.4))
            }
        }
    }
}

struct LineView: View {
    let line: CardLine
    let now: Date
    var k: CGFloat = 1
    var showReset = true
    var short = false

    /// Fracción de tiempo que queda hasta el reinicio
    var timeLeft: Double? {
        guard let r = line.reset, let w = line.window, w > 0 else { return nil }
        let left = r.timeIntervalSince(now)
        guard left > 0 else { return nil }
        return min(1, left / w)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3 * k) {
            HStack(alignment: .firstTextBaseline) {
                Text(short ? (line.shortLabel ?? line.label) : line.label)
                    .font(.system(size: 10.5 * k, weight: .medium))
                    .foregroundColor(.white.opacity(0.75))
                    .lineLimit(1).minimumScaleFactor(0.7)
                Spacer(minLength: 4)
                Text(short ? (line.shortValue ?? line.value) : line.value)
                    .font(.system(size: (line.percent != nil && line.window != nil ? 15 : 12) * k, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(line.percent.map { usageColor($0) } ?? .white.opacity(0.9))
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
            if let p = line.percent { UsageBar(percent: p, timeLeft: timeLeft, height: 5 * k) }
            if showReset, let p = line.percent, let t = timeLeft, let r = line.reset {
                Text("Quedan \(Int((100 - p).rounded())) % uso · \(Int((t * 100).rounded())) % tiempo · vuelve \(hourText(r, now: now))")
                    .font(.system(size: 9.5 * k, weight: .medium))
                    .foregroundColor(.white.opacity(0.6))
                    .lineLimit(1).minimumScaleFactor(0.6)
            } else if showReset, let r = line.reset {
                Text(resetText(r, now: now))
                    .font(.system(size: 9.5 * k))
                    .foregroundColor(.white.opacity(0.5))
                    .lineLimit(1).minimumScaleFactor(0.6)
            }
        }
    }
}

// MARK: Botones del widget

struct WidgetActions {
    let refresh: () -> Void
    let minimize: () -> Void
    let newWidget: () -> Void
    let closeWidget: () -> Void
    let canClose: () -> Bool
    let toggleMenuBar: () -> Void
    let menuBarOn: () -> Bool
    let loginClaude: () -> Void
    let loginOpenAI: () -> Void
    let sonioxKey: () -> Void
    let elevenKey: () -> Void
    let anthropicKey: () -> Void
    let setKey: () -> Void
    let clearKey: () -> Void
    let quit: () -> Void
}

struct ControlsRectKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

struct Controls: View {
    @ObservedObject var settings: PanelSettings
    let actions: WidgetActions
    let vertical: Bool
    let onRect: (CGRect) -> Void

    func button(_ symbol: String, _ help: String, enabled: Bool = true, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 8, weight: .bold))
                .frame(width: 17, height: 17)
                .background(Circle().fill(Color.white.opacity(0.14)))
                .overlay(Circle().stroke(Color.white.opacity(0.25), lineWidth: 0.5))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundColor(.white.opacity(enabled ? 0.9 : 0.3))
        .disabled(!enabled)
        .help(help)
    }

    @ViewBuilder var buttons: some View {
        button("arrow.clockwise", "Actualizar ahora") { actions.refresh() }
        button("minus", "Más pequeño", enabled: settings.canZoomOut) { settings.zoomOut() }
        button("plus", "Más grande", enabled: settings.canZoomIn) { settings.zoomIn() }
        button(settings.isHorizontal ? "rectangle.split.1x2" : "rectangle.split.2x1",
               settings.isHorizontal ? "Poner en vertical" : "Poner en horizontal") { settings.toggleOrientation() }
        button("menubar.arrow.up.rectangle", "Minimizar en la barra de menús") { actions.minimize() }
    }

    var body: some View {
        Group {
            if vertical { VStack(spacing: 4) { buttons } } else { HStack(spacing: 4) { buttons } }
        }
        .background(GeometryReader { g in Color.clear.preference(key: ControlsRectKey.self, value: g.frame(in: .global)) })
        .onPreferenceChange(ControlsRectKey.self) { onRect($0) }
    }
}

// MARK: Reparto en columnas

/// Las tarjetas van en su orden, apiladas sin huecos, en columnas lo más igualadas posible
enum Columns {
    static func height(_ col: [Int], _ heights: [CGFloat], gap: CGFloat) -> CGFloat {
        col.reduce(0) { $0 + heights[$1] } + CGFloat(max(0, col.count - 1)) * gap
    }

    /// Reparte las tarjetas en `cols` columnas probando todas las combinaciones (son pocas): gana la que deja
    /// la columna más alta lo más baja posible; a igualdad, la que menos obliga a estirar una tarjeta y la más ordenada.
    /// Dentro de cada columna se respeta el orden, y las columnas van por su primera tarjeta.
    static func split(_ heights: [CGFloat], _ cols: Int, gap: CGFloat) -> [[Int]] {
        let n = heights.count
        guard n > 0 else { return [] }
        let c = max(1, min(cols, n))
        var best: [[Int]] = []
        var bestTall = CGFloat.infinity, bestStretch = CGFloat.infinity, bestMess = Int.max
        var cur: [[Int]] = []
        func rec(_ i: Int) {
            if n - i < c - cur.count { return }   // no quedan tarjetas para abrir las columnas que faltan
            if i == n {
                let hs = cur.map { height($0, heights, gap: gap) }
                let tall = hs.max() ?? 0
                var stretch: CGFloat = 0
                var mess = 0
                for (col, h) in zip(cur, hs) {
                    stretch = max(stretch, (tall - h) / CGFloat(col.count))
                    mess += (col.last ?? 0) - (col.first ?? 0) - (col.count - 1)
                }
                let better: Bool
                if tall < bestTall - 0.5 { better = true }
                else if tall > bestTall + 0.5 { better = false }
                else if stretch < bestStretch - 0.5 { better = true }
                else if stretch > bestStretch + 0.5 { better = false }
                else { better = mess < bestMess }
                if better { best = cur; bestTall = tall; bestStretch = stretch; bestMess = mess }
                return
            }
            for j in 0..<cur.count {
                cur[j].append(i); rec(i + 1); cur[j].removeLast()
            }
            if cur.count < c {
                cur.append([i]); rec(i + 1); cur.removeLast()
            }
        }
        rec(0)
        return best
    }
}

/// 0 tarjeta · 1 franja de arriba (cabecera) · 2 franja de abajo (pie)
struct BandKey: LayoutValueKey { static let defaultValue = 0 }

/// Mosaico del desplegable: elige cuántas columnas dejan menos hueco, apila las tarjetas y estira un poco
/// las de las columnas cortas para que todas acaben a la misma altura. Su tamaño es el de su contenido.
struct MasonryLayout: Layout {
    var tileWidth: CGFloat
    var gap: CGFloat
    var bandGap: CGFloat = 9
    var maxColumns: Int
    var maxHeight: CGFloat

    struct Plan {
        var top: [Int] = [], bottom: [Int] = [], tiles: [Int] = []
        var heights: [CGFloat] = []     // alto natural de cada tarjeta, en el orden de tiles
        var columns: [[Int]] = []       // posiciones dentro de tiles
        var width: CGFloat = 0, gridHeight: CGFloat = 0
    }

    func plan(_ subviews: Subviews) -> Plan {
        var p = Plan()
        for (i, v) in subviews.enumerated() {
            switch v[BandKey.self] {
            case 1: p.top.append(i)
            case 2: p.bottom.append(i)
            default: p.tiles.append(i)
            }
        }
        p.heights = p.tiles.map { subviews[$0].sizeThatFits(ProposedViewSize(width: tileWidth, height: nil)).height }
        p.width = tileWidth
        let n = p.heights.count
        guard n > 0 else { return p }
        var bestScore = CGFloat.infinity
        for c in 1...max(1, min(n, maxColumns)) {
            let split = Columns.split(p.heights, c, gap: gap)
            let colH = split.map { Columns.height($0, p.heights, gap: gap) }
            let tall = colH.max() ?? 0
            let wide = CGFloat(c) * tileWidth + CGFloat(c - 1) * gap
            // Hueco que quedaría bajo las columnas cortas, más un castigo si sale muy alto o muy apaisado
            var score = colH.reduce(0) { $0 + (tall - $1) } / (CGFloat(c) * max(1, tall))
            let aspect = wide / max(1, tall)
            if aspect < 1.15 { score += (1.15 - aspect) * 0.6 }
            if aspect > 3.2 { score += (aspect - 3.2) * 0.15 }
            if tall > maxHeight { score += (tall - maxHeight) / max(1, maxHeight) * 3 }
            if score < bestScore - 0.0001 {
                bestScore = score
                p.columns = split
                p.width = wide
                p.gridHeight = tall
            }
        }
        return p
    }

    func bandHeight(_ v: LayoutSubview, _ width: CGFloat) -> CGFloat {
        v.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let p = plan(subviews)
        var h = p.gridHeight
        for i in p.top + p.bottom { h += bandHeight(subviews[i], p.width) + bandGap }
        return CGSize(width: p.width, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let p = plan(subviews)
        var y = bounds.minY
        for i in p.top {
            let h = bandHeight(subviews[i], p.width)
            subviews[i].place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading,
                              proposal: ProposedViewSize(width: p.width, height: h))
            y += h + bandGap
        }
        var bottom = bounds.maxY
        for i in p.bottom.reversed() {
            let h = bandHeight(subviews[i], p.width)
            bottom -= h
            subviews[i].place(at: CGPoint(x: bounds.minX, y: bottom), anchor: .topLeading,
                              proposal: ProposedViewSize(width: p.width, height: h))
            bottom -= bandGap
        }
        let gridH = max(p.gridHeight, bottom - y)
        for (ci, col) in p.columns.enumerated() {
            let natural = Columns.height(col, p.heights, gap: gap)
            // Lo que le falta a la columna para llegar abajo se reparte entre sus tarjetas
            let extra = max(0, gridH - natural) / CGFloat(max(1, col.count))
            let x = bounds.minX + CGFloat(ci) * (tileWidth + gap)
            var cy = y
            for t in col {
                let h = p.heights[t] + extra
                subviews[p.tiles[t]].place(at: CGPoint(x: x, y: cy), anchor: .topLeading,
                                           proposal: ProposedViewSize(width: tileWidth, height: h))
                cy += h + gap
            }
        }
    }
}

// MARK: Desplegable de la barra de menús

/// Lo que sale al pulsar en la barra de menús: una tarjeta por servicio conectado, en mosaico y sin huecos.
/// No tiene tamaño fijo: mide lo que mide su contenido (settings.cfg.width/height es solo lo máximo que cabe en pantalla).
struct PopoverView: View {
    @ObservedObject var model: UsageModel
    @ObservedObject var settings: PanelSettings
    let actions: WidgetActions
    let floatingShown: () -> Bool
    let toggleFloating: () -> Void
    let showMenu: () -> Void
    @State private var tick = 0

    static let cardW: CGFloat = 236, pad: CGFloat = 10, gap: CGFloat = 8, margin: CGFloat = 12
    static var tileW: CGFloat { cardW + 2 * pad }

    func pill(_ icon: String, _ label: String, text: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: { action(); tick += 1 }) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 10, weight: .semibold))
                if text { Text(label).font(.system(size: 11, weight: .medium)).lineLimit(1).fixedSize() }
            }
            .padding(.horizontal, text ? 9 : 7).padding(.vertical, 4)
            .frame(height: 22)
            .background(Capsule().fill(Color.white.opacity(0.12)))
            .foregroundColor(.white.opacity(0.9))
        }
        .buttonStyle(.plain)
        .help(label)
    }

    func status(_ now: Date) -> String {
        if model.updating { return "instalando versión nueva…" }
        if model.loading { return "actualizando…" }
        guard let d = model.lastUpdate else { return "" }
        return "actualizado \(hourText(d, now: now))"
    }

    func header(_ now: Date, text: Bool) -> some View {
        HStack(spacing: 6) {
            Text("Uso de Claude").font(.system(size: 13, weight: .bold, design: .rounded)).foregroundColor(.white)
                .lineLimit(1).fixedSize()
            if text {
                Text(status(now)).font(.system(size: 10)).foregroundColor(.white.opacity(0.45)).lineLimit(1).fixedSize()
            }
            Spacer(minLength: 10)
            pill("arrow.clockwise", "Actualizar", text: text) { actions.refresh() }
            let shown = floatingShown() || tick < 0
            pill(shown ? "rectangle.slash" : "rectangle.on.rectangle", shown ? "Ocultar flotante" : "Ver flotante", text: text) { toggleFloating() }
            pill("ellipsis.circle", "Opciones", text: text) { showMenu() }
        }
        .frame(height: 22)
    }

    func tile(_ c: Card, _ now: Date) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let hue: Color = (c.hasData && c.level != nil) ? usageColor(c.level ?? 0).opacity(0.11) : Color.clear
        return CardView(card: c, now: now, k: 1)
            .frame(width: PopoverView.cardW, alignment: .topLeading)
            .padding(PopoverView.pad)
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .background(
                ZStack {
                    shape.fill(Color.white.opacity(0.055))
                    shape.fill(LinearGradient(colors: [hue, Color.clear], startPoint: .top, endPoint: .center))
                }
            )
            .overlay(shape.strokeBorder(Color.white.opacity(0.09), lineWidth: 0.5))
    }

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 20)) { ctx in
            let now = ctx.date
            let all = Service.allCases.map { model.card($0) }
            let ready = all.filter { $0.hasData || !model.notSetUp.contains($0.service) }
            let cards = ready.isEmpty ? all : ready
            let missing = all.filter { c in !cards.contains { $0.service == c.service } }
            let room = CGFloat(settings.cfg.width) - 2 * PopoverView.margin + PopoverView.gap
            let maxCols = max(1, min(4, Int(room / (PopoverView.tileW + PopoverView.gap))))
            MasonryLayout(tileWidth: PopoverView.tileW, gap: PopoverView.gap, maxColumns: maxCols,
                          maxHeight: CGFloat(settings.cfg.height) - 80) {
                ViewThatFits(in: .horizontal) {
                    header(now, text: true)
                    header(now, text: false)
                }
                .layoutValue(key: BandKey.self, value: 1)
                ForEach(cards, id: \.service) { c in tile(c, now) }
                if !missing.isEmpty {
                    Text("Sin conectar: " + missing.map { $0.service.title }.joined(separator: " · ") + ". Se conectan en Opciones › Cuentas y claves.")
                        .font(.system(size: 10)).foregroundColor(.white.opacity(0.45))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutValue(key: BandKey.self, value: 2)
                }
            }
            .padding(PopoverView.margin)
            .fixedSize()
        }
        .background(Color(red: 0.11, green: 0.10, blue: 0.11).opacity(0.35))
    }
}

// MARK: Formato libre

/// Reparte las tarjetas en la cuadrícula que mejor llena la ventana y escala todo el contenido
/// (letras incluidas) para que quepa: estirar la ventana lo agranda, encogerla lo reduce.
struct CardHeightsKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] = [:]
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) { value.merge(nextValue()) { $1 } }
}

struct FreeLayout: View {
    let cards: [Card]
    let now: Date
    let card: (Card, CGFloat) -> AnyView
    let status: String
    var topInset: CGFloat = FreeLayout.top
    /// Alto real de cada tarjeta a tamaño 1, medido sin mostrarla
    @State private var heights: [Int: CGFloat] = [:]

    static let cardW: CGFloat = 236
    static let gapX: CGFloat = 14, gapY: CGFloat = 10, top: CGFloat = 32, side: CGFloat = 12, foot: CGFloat = 16

    func h(_ i: Int) -> CGFloat { heights[i] ?? (60 + CGFloat(cards[i].lines.count) * 34) }

    /// Columnas que dan la mayor escala para este tamaño de ventana. Dentro de cada columna las tarjetas
    /// van apiladas sin huecos (antes iban por filas y bajo las tarjetas cortas quedaba un vacío).
    func arrange(_ size: CGSize) -> (split: [[Int]], k: CGFloat) {
        let n = cards.count
        guard n > 0 else { return ([], 1) }
        let W = size.width - 2 * FreeLayout.side, H = size.height - topInset - 10
        let hs = (0..<n).map(h)
        var best: (split: [[Int]], k: CGFloat) = ([Array(0..<n)], 0)
        for cols in 1...n {
            let split = Columns.split(hs, cols, gap: FreeLayout.gapY)
            let w = CGFloat(split.count) * FreeLayout.cardW + CGFloat(split.count - 1) * FreeLayout.gapX
            // Debajo va la línea de «Actualizado…», que no baja de 8 puntos por pequeña que sea la escala
            let tall = (split.map { Columns.height($0, hs, gap: FreeLayout.gapY) }.max() ?? 0) + FreeLayout.gapY
            var k = min(W / w, (H - FreeLayout.foot) / max(1, tall))
            let line = max(8, 8.5 * k) * 1.3
            if line > FreeLayout.foot { k = min(k, (H - line) / max(1, tall)) }
            if k > best.k { best = (split, k) }
        }
        return best
    }

    var body: some View {
        GeometryReader { g in
            let plan = arrange(g.size)
            // La escala se aplica a letras, barras y personajes
            let k = min(2.4, max(0.35, plan.k * 0.98))
            // Si manda el alto y sobra ancho, las tarjetas se ensanchan (las barras se alargan) para no dejar hueco a la derecha
            let cols = CGFloat(max(1, plan.split.count))
            let room = (g.size.width - 2 * FreeLayout.side - (cols - 1) * FreeLayout.gapX * k) / cols
            let cardWidth = min(max(FreeLayout.cardW * k, room), FreeLayout.cardW * k * 1.6)
            ZStack(alignment: .topLeading) {
                // Medición invisible a escala 1
                VStack(spacing: 0) {
                    ForEach(Array(cards.enumerated()), id: \.element.service) { item in
                        card(item.element, 1).frame(width: FreeLayout.cardW, alignment: .topLeading).fixedSize(horizontal: false, vertical: true)
                            .background(GeometryReader { p in Color.clear.preference(key: CardHeightsKey.self, value: [item.offset: p.size.height]) })
                    }
                }
                .hidden()
                .frame(width: 1, height: 1, alignment: .topLeading)
                .clipped()
                .onPreferenceChange(CardHeightsKey.self) { heights = $0 }

                VStack(alignment: .leading, spacing: FreeLayout.gapY * k) {
                    HStack(alignment: .top, spacing: FreeLayout.gapX * k) {
                        ForEach(Array(plan.split.enumerated()), id: \.offset) { col in
                            VStack(alignment: .leading, spacing: FreeLayout.gapY * k) {
                                ForEach(col.element.map { cards[$0] }, id: \.service) { c in
                                    card(c, k).frame(width: cardWidth, alignment: .topLeading)
                                }
                            }
                        }
                    }
                    Text(status).font(.system(size: max(8, 8.5 * k))).foregroundColor(.white.opacity(0.4))
                }
                .padding(.horizontal, FreeLayout.side)
                .padding(.top, topInset)
            }
            .frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
            .clipped()
        }
    }
}

/// Tarjeta completa de un servicio: personaje, titular y sus líneas
struct CardView: View {
    let card: Card
    let now: Date
    var k: CGFloat = 1
    var sprite: CGFloat = 46

    var body: some View {
        let c = card
        let head: Color = c.hasData ? usageColor(c.level ?? 0) : .white.opacity(0.5)
        VStack(alignment: .leading, spacing: 5 * k) {
            HStack(alignment: .center, spacing: 8 * k) {
                SpriteView(service: c.service, level: c.level, size: sprite * k)
                VStack(alignment: .leading, spacing: 1 * k) {
                    Text(c.service.title.uppercased())
                        .font(.system(size: 9 * k, weight: .heavy)).tracking(0.8)
                        .foregroundColor(c.service.color)
                    Text(phrase(c, now))
                        .font(.system(size: 11 * k, weight: .semibold, design: .rounded))
                        .foregroundColor(.white.opacity(0.9))
                        .lineLimit(1).minimumScaleFactor(0.7)
                    HStack(alignment: .firstTextBaseline, spacing: 4 * k) {
                        Text(c.headline)
                            .font(.system(size: 23 * k, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundColor(head)
                            .lineLimit(1).fixedSize()
                        Text(c.caption)
                            .font(.system(size: 9.5 * k, weight: .medium))
                            .foregroundColor(.white.opacity(0.55))
                            .lineLimit(2).minimumScaleFactor(0.8)
                    }
                }
            }
            if !c.hasData, let e = c.error {
                Text(e).font(.system(size: 10.5 * k)).foregroundColor(.white.opacity(0.65))
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(c.lines) { LineView(line: $0, now: now, k: k) }
            if c.hasData, let e = c.error {
                Text("⚠︎ " + e).font(.system(size: 9.5 * k)).foregroundColor(Color(red: 1, green: 0.7, blue: 0.4))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        // Siempre a su alto natural: si el contenedor apretaba un pelo, SwiftUI encogía la frase del personaje
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: El widget

struct WidgetView: View {
    @ObservedObject var model: UsageModel
    @ObservedObject var settings: PanelSettings
    let actions: WidgetActions
    let onControlsRect: (CGRect) -> Void
    /// Dentro del desplegable de la barra de menús: sin cristal, borde ni botones propios
    var inPopover = false

    var services: [Service] { settings.cfg.services }
    var z: CGFloat { CGFloat(settings.cfg.zoom) }
    var controlsVertical: Bool {
        [.compacto, .horizontal].contains(settings.cfg.layout) || (settings.cfg.layout == .mini && settings.cfg.horizontal)
    }
    var controlsAlignment: Alignment {
        settings.cfg.layout == .mini ? .trailing : (controlsVertical ? .trailing : .topTrailing)
    }

    func tint(_ level: Double?) -> Color {
        guard let l = level else { return Color(red: 0.45, green: 0.70, blue: 0.95) }
        return usageColor(l)
    }

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 20)) { ctx in
          if inPopover {
            content(ctx.date).frame(width: settings.cfg.width, height: settings.cfg.height)
          } else {
            let radius: CGFloat = (settings.cfg.layout == .mini ? 23 : 22) * z
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            let worst = services.compactMap { model.card($0).level }.max()
            Group {
                if settings.cfg.layout == .libre {
                    content(ctx.date).frame(width: settings.cfg.width - 2, height: settings.cfg.height - 2)
                } else {
                    content(ctx.date).fixedSize()
                }
            }
                .background(
                    ZStack {
                        if renderingShots { Color(red: 0.13, green: 0.12, blue: 0.13) } else { GlassBackground(radius: radius) }
                        LinearGradient(colors: [tint(worst).opacity(0.16), .clear], startPoint: .top, endPoint: .center)
                    }
                    .clipShape(shape)
                )
                .overlay(shape.strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.10), .white.opacity(0.22)],
                                   startPoint: .top, endPoint: .bottom),
                    lineWidth: 1))
                .overlay(shape.stroke(Color.black.opacity(0.18), lineWidth: 0.5))
                .overlay(alignment: controlsAlignment) {
                    Controls(settings: settings, actions: actions, vertical: controlsVertical, onRect: onControlsRect)
                        .padding(controlsVertical ? 8 : 9)
                }
                .overlay(alignment: .bottomTrailing) {
                    if settings.cfg.layout == .libre {
                        // Asa para estirar: arrastrar desde aquí cambia el tamaño
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(.white.opacity(0.55))
                            .padding(6)
                            .allowsHitTesting(false)
                    }
                }
                .padding(1)
                .contextMenu { menu }
          }
        }
    }

    func statusText(_ now: Date) -> String {
        if model.updating { return "instalando versión nueva…" }
        if model.loading { return "actualizando…" }
        guard let d = model.lastUpdate else { return "" }
        return "Actualizado \(hourText(d, now: now))" + (inPopover ? "" : " · toca para actualizar")
    }

    func headColor(_ c: Card) -> Color { c.hasData ? usageColor(c.level ?? 0) : .white.opacity(0.5) }

    // Tarjeta completa de un servicio
    func cardView(_ c: Card, _ now: Date, k: CGFloat, sprite: CGFloat = 46) -> some View {
        CardView(card: c, now: now, k: k, sprite: sprite)
    }

    func separator() -> some View { Rectangle().fill(Color.white.opacity(0.10)).frame(height: 0.5) }

    @ViewBuilder
    func content(_ now: Date) -> some View {
        let cards = services.map { model.card($0) }
        switch settings.cfg.layout {
        case .mini:
            let stack = settings.cfg.horizontal ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4 * z)) : AnyLayout(HStackLayout(spacing: 10 * z))
            stack {
                ForEach(cards, id: \.service) { c in
                    HStack(spacing: 3 * z) {
                        SpriteView(service: c.service, level: c.level, size: 34 * z)
                        Text(c.short)
                            .font(.system(size: 17 * z, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundColor(headColor(c))
                    }
                }
            }
            .padding(.vertical, 5 * z)
            .padding(.leading, 8 * z)
            .padding(.trailing, 8 * z + (settings.cfg.horizontal ? 30 : 108))

        case .compacto:
            let stack = settings.cfg.horizontal ? AnyLayout(HStackLayout(alignment: .top, spacing: 12 * z)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 7 * z))
            stack {
                ForEach(cards, id: \.service) { c in
                    HStack(spacing: 8 * z) {
                        SpriteView(service: c.service, level: c.level, size: 40 * z)
                        VStack(alignment: .leading, spacing: 1 * z) {
                            Text(c.service.title)
                                .font(.system(size: 10 * z, weight: .heavy))
                                .foregroundColor(c.service.color)
                            Text(c.hasData ? c.compact : (c.error ?? "sin datos"))
                                .font(.system(size: (c.hasData ? 14 : 10) * z, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundColor(c.hasData ? headColor(c) : .white.opacity(0.6))
                                .lineLimit(2).minimumScaleFactor(0.7)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(10 * z)
            .padding(.trailing, 28)
            .frame(width: settings.cfg.horizontal ? nil : 250 * z + 28)

        case .normal, .grande:
            let k: CGFloat = (settings.cfg.layout == .grande ? 1.25 : 1) * z
            if settings.cfg.horizontal {
                VStack(alignment: .leading, spacing: 8 * k) {
                    HStack(alignment: .top, spacing: 12 * k) {
                        ForEach(Array(cards.enumerated()), id: \.element.service) { item in
                            if item.offset > 0 { Rectangle().fill(Color.white.opacity(0.10)).frame(width: 0.5) }
                            cardView(item.element, now, k: k).frame(width: 230 * k)
                        }
                    }
                    Text(statusText(now)).font(.system(size: 8.5 * k)).foregroundColor(.white.opacity(0.4))
                }
                .padding(12 * k)
                .padding(.trailing, 110)
            } else {
                VStack(alignment: .leading, spacing: 9 * k) {
                    ForEach(Array(cards.enumerated()), id: \.element.service) { item in
                        if item.offset > 0 { separator() }
                        cardView(item.element, now, k: k)
                    }
                    if model.showSpend { spendSection(k: k) }
                    Text(statusText(now))
                        .font(.system(size: 8.5 * k))
                        .foregroundColor(.white.opacity(0.4))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .padding(12 * k)
                .padding(.top, 12)
                .frame(width: 270 * k)
            }

        case .libre:
            FreeLayout(cards: cards, now: now, card: { c, k in AnyView(cardView(c, now, k: k)) },
                       status: statusText(now), topInset: inPopover ? 8 : FreeLayout.top)

        case .horizontal:
            HStack(alignment: .top, spacing: 14 * z) {
                ForEach(Array(cards.enumerated()), id: \.element.service) { item in
                    if item.offset > 0 { Rectangle().fill(Color.white.opacity(0.10)).frame(width: 0.5) }
                    cardView(item.element, now, k: 0.85 * z, sprite: 58).frame(width: 215 * z)
                }
            }
            .padding(14 * z)
            .padding(.trailing, 26)

        case .vertical:
            VStack(spacing: 12 * z) {
                ForEach(Array(cards.enumerated()), id: \.element.service) { item in
                    let c = item.element
                    if item.offset > 0 { separator() }
                    VStack(spacing: 3 * z) {
                        SpriteView(service: c.service, level: c.level, size: 62 * z)
                        Text(c.service.title.uppercased())
                            .font(.system(size: 9 * z, weight: .heavy)).tracking(0.8)
                            .foregroundColor(c.service.color)
                        Text(c.headline)
                            .font(.system(size: 26 * z, weight: .bold, design: .rounded))
                            .monospacedDigit().foregroundColor(headColor(c))
                            .lineLimit(1).minimumScaleFactor(0.6)
                        Text(c.hasData ? c.caption : (c.error ?? ""))
                            .font(.system(size: 9.5 * z)).foregroundColor(.white.opacity(0.55))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        VStack(alignment: .leading, spacing: 6 * z) {
                            ForEach(c.lines) { LineView(line: $0, now: now, k: 0.85 * z, showReset: false, short: true) }
                        }
                    }
                }
                Text(statusText(now)).font(.system(size: 8.5 * z)).foregroundColor(.white.opacity(0.4))
                    .multilineTextAlignment(.center)
            }
            .padding(14 * z)
            .padding(.top, 14)
            .frame(width: 180 * z)
        }
    }

    // Gastos del mes (cerebro de Moni)
    @ViewBuilder
    func spendSection(k: CGFloat) -> some View {
        if model.spend != nil || model.spendError != nil {
            VStack(alignment: .leading, spacing: 6 * k) {
                separator()
                Text("GASTOS DEL MES")
                    .font(.system(size: 9 * k, weight: .bold)).tracking(0.8)
                    .foregroundColor(.white.opacity(0.45))
                if let s = model.spend {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(euros(s.spentEUR))
                            .font(.system(size: 22 * k, weight: .bold, design: .rounded))
                            .monospacedDigit().foregroundColor(.white)
                        Text("previsto \(euros(s.forecastEUR))")
                            .font(.system(size: 10 * k)).foregroundColor(.white.opacity(0.55))
                    }
                    HStack {
                        Text("Tokens del mes").font(.system(size: 11 * k)).foregroundColor(.white.opacity(0.75))
                        Spacer()
                        Text(tokensText(s.tokens)).font(.system(size: 11 * k, weight: .medium)).monospacedDigit()
                            .foregroundColor(.white.opacity(0.9))
                    }
                }
                if let e = model.spendError, model.spend == nil {
                    Text(e).font(.system(size: 10 * k)).foregroundColor(.white.opacity(0.6))
                }
            }
        }
    }

    @ViewBuilder
    var menu: some View {
        Button("Actualizar ahora") { actions.refresh() }
        Menu("Qué muestra este widget") {
            ForEach(Service.allCases) { s in
                Button((settings.cfg.services.contains(s) ? "✓ " : "") + s.title) { settings.toggle(s) }
            }
        }
        Menu("Formato") {
            ForEach(WidgetLayout.allCases) { l in
                Button((settings.cfg.layout == l ? "✓ " : "") + l.title) { settings.cfg.layout = l }
            }
            Divider()
            Button("Tamaño original") { settings.cfg.zoom = 1 }
        }
        Button("Nuevo widget") { actions.newWidget() }
        if actions.canClose() { Button("Cerrar este widget") { actions.closeWidget() } }
        Button(settings.cfg.onTop ? "✓ Siempre por encima" : "Siempre por encima") { settings.cfg.onTop.toggle() }
        Button(actions.menuBarOn() ? "✓ Mostrar en la barra de menús" : "Mostrar en la barra de menús") { actions.toggleMenuBar() }
        Button("Minimizar todo en la barra de menús") { actions.minimize() }
        Divider()
        Button("Iniciar sesión en claude.ai…") { actions.loginClaude() }
        Button("Iniciar sesión en OpenAI (saldo de la API)…") { actions.loginOpenAI() }
        Button("Clave de la API de Claude (gasto del mes)…") { actions.anthropicKey() }
        Button("Clave de la API de Soniox…") { actions.sonioxKey() }
        Button("Clave de la API de ElevenLabs…") { actions.elevenKey() }
        Menu("Más opciones de Claude") {
            Button("Configurar sessionKey de claude.ai…") { actions.setKey() }
            Button("Borrar sessionKey") { actions.clearKey() }
            if !model.source.isEmpty { Button("Origen: \(model.source)") {}.disabled(true) }
        }
        if MoniAPI.available {
            Button(model.showSpend ? "✓ Gastos del mes (Moni)" : "Gastos del mes (Moni)") { model.showSpend.toggle() }
            if let url = MoniAPI.panelURL { Button("Abrir panel de gastos") { NSWorkspace.shared.open(url) } }
        }
        Divider()
        Button("Buscar actualizaciones") { model.checkForUpdate() }
        Button("Versión \(model.version) · mostrar todo: ⌃⌥⌘U") {}.disabled(true)
        Divider()
        Button("Salir") { actions.quit() }
    }
}

// MARK: - Ventana flotante

final class FloatingPanel: NSPanel {
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 300, height: 160),
                   styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        hidesOnDeactivate = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        appearance = NSAppearance(named: .darkAqua)
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Arrastrar mueve el widget; un toque sin mover lo actualiza; los botones funcionan como botones
final class DraggableHostingView<Content: View>: NSHostingView<Content> {
    var controlsRect: CGRect = .zero
    var onTap: (() -> Void)?
    /// Si devuelve true, la esquina inferior derecha sirve para estirar la ventana
    var canResize: () -> Bool = { false }
    var onResized: ((CGSize) -> Void)?

    override func resetCursorRects() {
        super.resetCursorRects()
        if canResize() { addCursorRect(NSRect(x: bounds.width - 22, y: isFlipped ? bounds.height - 22 : 0, width: 22, height: 22), cursor: .crosshair) }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let point = CGPoint(x: p.x, y: isFlipped ? p.y : bounds.height - p.y)
        if controlsRect.insetBy(dx: -3, dy: -3).contains(point) {
            super.mouseDown(with: event)
            return
        }
        if canResize(), let w = window, point.x > bounds.width - 22, point.y > bounds.height - 22 {
            let start = NSEvent.mouseLocation
            let f0 = w.frame
            while let e = w.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                let p = NSEvent.mouseLocation
                var f = f0
                f.size.width = max(160, f0.width + p.x - start.x)
                f.size.height = max(70, f0.height - (p.y - start.y))
                f.origin.y = f0.maxY - f.size.height
                w.setFrame(f, display: true)
                // El contenido sigue al ratón: así la ventana no queda atada a su tamaño anterior
                onResized?(f.size)
                if e.type == .leftMouseUp { break }
            }
            onResized?(w.frame.size)
            return
        }
        let before = window?.frame.origin
        window?.performDrag(with: event)
        if let b = before, let a = window?.frame.origin, abs(a.x - b.x) < 2, abs(a.y - b.y) < 2 {
            onTap?()
        }
    }
}

final class PanelController: NSObject {
    let settings: PanelSettings
    let panel = FloatingPanel()
    var hosting: DraggableHostingView<WidgetView>!
    var moving = false
    weak var app: AppDelegate?

    var posKey: String { "pos." + settings.cfg.id }

    init(cfg: PanelConfig, model: UsageModel, app: AppDelegate, actions: (PanelController) -> WidgetActions, index: Int) {
        settings = PanelSettings(cfg)
        self.app = app
        super.init()
        let acts = actions(self)
        hosting = DraggableHostingView(rootView: WidgetView(model: model, settings: settings, actions: acts,
                                                           onControlsRect: { [weak self] r in self?.hosting?.controlsRect = r }))
        hosting.onTap = { acts.refresh() }
        hosting.canResize = { [weak self] in self?.settings.cfg.layout == .libre }
        hosting.onResized = { [weak self] size in
            guard let self = self else { return }
            var c = self.settings.cfg
            c.width = Double(size.width); c.height = Double(size.height)
            self.settings.cfg = c
        }
        panel.contentView = hosting
        panel.setContentSize(fitting())
        settings.onSave = { [weak app] in app?.saveConfigs() }
        settings.onChange = { [weak self] in self?.applyLevel(); self?.contentChanged() }
        applyLevel()
        restorePosition(index: index)
        NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSWindow.didMoveNotification, object: panel)
    }

    func fitting() -> NSSize {
        if settings.cfg.layout == .libre { return NSSize(width: settings.cfg.width, height: settings.cfg.height) }
        hosting.layoutSubtreeIfNeeded()
        let s = hosting.fittingSize
        return NSSize(width: max(s.width, 60), height: max(s.height, 40))
    }

    func applyLevel() {
        panel.level = settings.cfg.onTop ? .statusBar : NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
    }

    func contentChanged() {
        for delay in [0.0, 0.05, 0.25] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self else { return }
                self.setSizeKeepingTopLeft(self.fitting())
            }
        }
    }

    func setSizeKeepingTopLeft(_ size: CGSize) {
        guard size.width > 20, size.height > 20 else { return }
        var f = panel.frame
        if abs(f.width - size.width) < 0.5 && abs(f.height - size.height) < 0.5 { return }
        let top = f.maxY
        f.size = size
        f.origin.y = top - size.height
        moving = true
        panel.setFrame(f, display: true)
        panel.invalidateShadow()
        moving = false
    }

    static func isOnScreen(_ f: NSRect) -> Bool {
        NSScreen.screens.contains { $0.visibleFrame.intersects(f.insetBy(dx: 20, dy: 20)) }
    }

    func restorePosition(index: Int) {
        let d = UserDefaults.standard
        if let p = d.array(forKey: posKey) as? [Double], p.count == 2 {
            let size = panel.frame.size
            let f = NSRect(x: p[0], y: p[1] - size.height, width: size.width, height: size.height)
            if PanelController.isOnScreen(f) { return setOrigin(f.origin) }
        }
        placeDefault(index: index)
    }

    func placeDefault(index: Int = 0) {
        guard let vf = NSScreen.main?.visibleFrame else { return }
        let size = panel.frame.size
        let off = CGFloat(index) * 30
        setOrigin(NSPoint(x: vf.maxX - size.width - 20 - off, y: vf.maxY - size.height - 20 - off))
        savePosition()
    }

    func setOrigin(_ p: NSPoint) { moving = true; panel.setFrameOrigin(p); moving = false }

    func savePosition() { UserDefaults.standard.set([Double(panel.frame.minX), Double(panel.frame.maxY)], forKey: posKey) }

    @objc func moved() { if !moving { savePosition() } }

    func show() {
        if !PanelController.isOnScreen(panel.frame) { placeDefault() }
        panel.orderFrontRegardless()
    }

    func close() {
        NotificationCenter.default.removeObserver(self)
        panel.orderOut(nil)
        UserDefaults.standard.removeObject(forKey: posKey)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = UsageModel()
    var panels: [PanelController] = []

    var menuBarOn: Bool {
        get { UserDefaults.standard.bool(forKey: "menuBar") }
        set { UserDefaults.standard.set(newValue, forKey: "menuBar") }
    }
    var minimized: Bool {
        get { UserDefaults.standard.bool(forKey: "minimized") }
        set { UserDefaults.standard.set(newValue, forKey: "minimized") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        for cfg in loadConfigs() { addPanel(cfg) }
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        model.onChange = { [weak self] in
            self?.adoptNewServices()
            self?.panels.forEach { $0.contentChanged() }
            self?.updateStatusItem()
            self?.writeSnapshot()
        }
        // La página de Claude (artifact) pide actualizar dejando un archivo «refrescar»
        Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            let f = Updater.support.appendingPathComponent("refrescar")
            if FileManager.default.fileExists(atPath: f.path) {
                try? FileManager.default.removeItem(at: f)
                self?.refreshAll()
            }
        }
        WebSession.shared.onLogin = { [weak self] in self?.model.refresh() }
        PlatformSession.shared.onLogin = { [weak self] in self?.model.refreshAPIs(force: true) }
        registerHotKey()
        if minimized { minimize() } else { panels.forEach { $0.show() } }
        updateStatusItem()
        if ProcessInfo.processInfo.environment["WIDGET_SELFTEST"] != nil { return selfTest() }
        model.start()
    }

    // MARK: Widgets

    /// Lee los widgets guardados; la primera vez convierte los ajustes de la versión anterior
    func loadConfigs() -> [PanelConfig] {
        let d = UserDefaults.standard
        if let data = d.data(forKey: "panels.v2"),
           var list = try? JSONDecoder().decode([PanelConfig].self, from: data), !list.isEmpty {
            // Una vez: ElevenLabs aparece en todos los widgets que ya había (se quita en «Qué muestra este widget»)
            if !d.bool(forKey: "added.elevenlabs2") {
                d.set(true, forKey: "added.elevenlabs2")
                for i in list.indices where !list[i].services.contains(.elevenlabs) {
                    list[i].services.append(.elevenlabs)
                }
            }
            return list
        }
        var c = PanelConfig()
        if let l = d.string(forKey: "layout"), let layout = WidgetLayout(rawValue: l) { c.layout = layout }
        if let z = d.object(forKey: "zoom") as? Double { c.zoom = z }
        if let t = d.object(forKey: "alwaysOnTop") as? Bool { c.onTop = t }
        if let x = d.object(forKey: "posX") as? Double, let top = d.object(forKey: "posTop") as? Double {
            d.set([x, top], forKey: "pos." + c.id)
        }
        return [c]
    }

    /// Los servicios añadidos después (API de Claude…) no se cuelan vacíos en los widgets que ya había:
    /// entran solos, una vez, cuando tienen datos. Luego se quitan o ponen en «Qué muestra este widget».
    func adoptNewServices() {
        let d = UserDefaults.standard
        for s in [Service.anthropic] where !d.bool(forKey: "adopted." + s.rawValue) && model.card(s).hasData {
            d.set(true, forKey: "adopted." + s.rawValue)
            for pc in panels where !pc.settings.cfg.services.contains(s) { pc.settings.toggle(s) }
        }
    }

    func saveConfigs() {
        if let data = try? JSONEncoder().encode(panels.map { $0.settings.cfg }) {
            UserDefaults.standard.set(data, forKey: "panels.v2")
        }
    }

    func actions(for pc: PanelController) -> WidgetActions {
        WidgetActions(
            refresh: { [weak self] in self?.refreshAll() },
            minimize: { [weak self] in DispatchQueue.main.async { self?.minimize() } },
            newWidget: { [weak self] in DispatchQueue.main.async { self?.newWidget(from: pc) } },
            closeWidget: { [weak self, weak pc] in DispatchQueue.main.async { if let pc = pc { self?.closeWidget(pc) } } },
            canClose: { [weak self] in (self?.panels.count ?? 0) > 1 },
            toggleMenuBar: { [weak self] in DispatchQueue.main.async { self?.toggleMenuBar() } },
            menuBarOn: { [weak self] in self?.menuBarOn ?? false },
            loginClaude: { WebSession.shared.showLogin() },
            loginOpenAI: { PlatformSession.shared.showLogin() },
            sonioxKey: { [weak self] in DispatchQueue.main.async { self?.askSonioxKey() } },
            elevenKey: { [weak self] in DispatchQueue.main.async { self?.askElevenKey() } },
            anthropicKey: { [weak self] in DispatchQueue.main.async { self?.askAnthropicKey() } },
            setKey: { [weak self] in DispatchQueue.main.async { self?.askSessionKey() } },
            clearKey: { [weak self] in
                KeychainStore.delete()
                UserDefaults.standard.removeObject(forKey: "orgId")
                self?.model.refresh()
            },
            quit: { NSApp.terminate(nil) }
        )
    }

    @discardableResult
    func addPanel(_ cfg: PanelConfig) -> PanelController {
        let pc = PanelController(cfg: cfg, model: model, app: self, actions: { [unowned self] in self.actions(for: $0) },
                                 index: panels.count)
        panels.append(pc)
        return pc
    }

    func newWidget(from pc: PanelController) {
        var c = PanelConfig()
        c.layout = .compacto
        c.services = pc.settings.cfg.services
        let n = addPanel(c)
        saveConfigs()
        n.placeDefault(index: panels.count - 1)
        n.show()
        n.contentChanged()
    }

    func closeWidget(_ pc: PanelController) {
        guard panels.count > 1 else { return }
        pc.close()
        panels.removeAll { $0 === pc }
        saveConfigs()
    }

    func refreshAll() {
        model.refresh()
        model.refreshAPIs(force: true)
        model.refreshSpend(force: true)
    }

    @objc func screensChanged() {
        for pc in panels where !PanelController.isOnScreen(pc.panel.frame) { pc.placeDefault() }
    }

    /// Prueba automática (solo en GitHub Actions): mide la ventana antes y después de agrandar
    func selfTest() {
        if let dir = ProcessInfo.processInfo.environment["WIDGET_SHOTS"] { return shots(dir) }
        guard let pc = panels.first else { exit(1) }
        func report(_ tag: String) {
            print("[\(tag)] zoom=\(pc.settings.cfg.zoom) ventana=\(pc.panel.frame.size) fitting=\(pc.fitting())")
            fflush(stdout)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { report("inicio"); pc.settings.zoomIn(); pc.settings.zoomIn() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { report("tras +2"); pc.settings.zoomOut() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            report("tras -1")
            pc.settings.cfg.layout = .horizontal
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 7.5) { report("horizontal"); exit(0) }
    }

    /// Capturas de cada formato con datos de ejemplo (solo en GitHub Actions, para revisar el diseño)
    func shots(_ dir: String) {
        let now = Date()
        model.rows = [
            UsageRow(id: "five_hour", label: "Sesión (5 h)", percent: 42, resetsAt: now.addingTimeInterval(7200), window: 18000),
            UsageRow(id: "seven_day", label: "Semana · todos los modelos", percent: 63, resetsAt: now.addingTimeInterval(3 * 86400), window: 604800),
            UsageRow(id: "seven_day_sonnet", label: "Semana · Sonnet", percent: 12, resetsAt: now.addingTimeInterval(3 * 86400), window: 604800),
        ]
        model.gptRows = [
            UsageRow(id: "gpt_p", label: "Sesión (5 h)", percent: 81, resetsAt: now.addingTimeInterval(3000), window: 18000),
            UsageRow(id: "gpt_s", label: "Semana", percent: 30, resetsAt: now.addingTimeInterval(5 * 86400), window: 604800),
        ]
        model.openai = Wallet(available: 7.30, used: 42.70, granted: 50, month: 3.10, source: "OpenAI")
        model.soniox = Wallet(available: 1.20, used: 18.80, granted: 20, month: 4.60, budget: 10, source: "Soniox")
        model.eleven = ElevenCredits(used: 61_250, limit: 100_000, resetAt: Date().addingTimeInterval(12 * 86400), window: 30 * 86400, tier: "creator")
        model.anthropic = Wallet(month: 12.40, today: 0.85, source: "Anthropic")
        model.lastUpdate = now
        renderingShots = true
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            var configs = WidgetLayout.allCases.map { (l: WidgetLayout) -> (String, PanelConfig) in (l.rawValue, PanelConfig(layout: l)) }
            var h = PanelConfig(layout: .normal); h.horizontal = true; configs.append(("normal-horizontal", h))
            var tall = PanelConfig(layout: .libre); tall.width = 300; tall.height = 760; configs.append(("libre-vertical", tall))
            var small = PanelConfig(layout: .libre); small.width = 900; small.height = 240; configs.append(("libre-ancho", small))
            for (name, cfg) in configs {
                let layout = name
                let st = PanelSettings(cfg)
                let view = WidgetView(model: self.model, settings: st, actions: self.actions(for: self.panels[0]), onControlsRect: { _ in })
                    .padding(20)
                    .background(Color(red: 0.55, green: 0.6, blue: 0.68))
                let r = ImageRenderer(content: view)
                r.scale = 2
                if let img = r.nsImage, let tiff = img.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(layout).png"))
                    print("[captura] \(layout) \(img.size)")
                }
            }
            // Desplegable de la barra de menús: con todo conectado, y con servicios sin conectar (salen en el pie)
            var pc = PanelConfig(layout: .libre); pc.width = 1400; pc.height = 860
            let pst = PanelSettings(pc)
            @MainActor func popShot(_ name: String) {
                let pop = PopoverView(model: self.model, settings: pst, actions: self.actions(for: self.panels[0]),
                                      floatingShown: { true }, toggleFloating: {}, showMenu: {})
                    .background(Color(red: 0.16, green: 0.15, blue: 0.17))
                let host = NSHostingController(rootView: pop)
                host.view.layoutSubtreeIfNeeded()
                print("[desplegable] \(name) fitting=\(host.view.fittingSize)")
                let pr = ImageRenderer(content: pop)
                pr.scale = 2
                if let img = pr.nsImage, let tiff = img.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
                    print("[captura] \(name) \(img.size)")
                }
            }
            popShot("desplegable")
            let keep = (self.model.anthropic, self.model.eleven, self.model.soniox, self.model.openai)
            self.model.anthropic = nil
            self.model.eleven = nil
            self.model.notSetUp = [.anthropic, .elevenlabs]
            popShot("desplegable-4")
            self.model.soniox = nil
            self.model.openai = nil
            self.model.notSetUp = [.anthropic, .elevenlabs, .soniox, .openai]
            popShot("desplegable-2")
            (self.model.anthropic, self.model.eleven, self.model.soniox, self.model.openai) = keep
            self.model.notSetUp = []
            // Los cuatro tamaños de la barra de menús, sobre fondo oscuro
            NSApp.appearance = NSAppearance(named: .darkAqua)
            for level in 0...4 {
                let t = self.statusTitle(level)
                let sz = t.size()
                let img = NSImage(size: NSSize(width: ceil(sz.width) + 16, height: 26))
                img.lockFocus()
                NSColor(white: 0.12, alpha: 1).setFill()
                NSRect(origin: .zero, size: img.size).fill()
                t.draw(at: NSPoint(x: 8, y: (26 - sz.height) / 2))
                img.unlockFocus()
                if let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("barra-\(level).png"))
                    print("[captura] barra-\(level) ancho \(Int(sz.width))")
                }
            }
            fflush(stdout)
            exit(0)
        }
    }

    // MARK: Atajo de teclado global ⌃⌥⌘U

    var hotKeyRef: EventHotKeyRef?

    func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData = userData else { return noErr }
            let me = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { me.showAll() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        let id = EventHotKeyID(signature: OSType(0x434C5544), id: 1)
        RegisterEventHotKey(UInt32(kVK_ANSI_U), UInt32(cmdKey | optionKey | controlKey), id,
                            GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    /// Abrir la app desde el Launchpad, Spotlight o el Finder con el widget ya en marcha: lo muestra
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showAll()
        return true
    }

    @objc func showAll() {
        minimized = false
        for pc in panels {
            pc.show()
            pc.panel.alphaValue = 0.3
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.35
                pc.panel.animator().alphaValue = 1
            }
        }
        updateStatusItem()
    }

    // MARK: Barra de menús

    var statusItem: NSStatusItem?

    func minimize() {
        panels.forEach { $0.panel.orderOut(nil) }
        minimized = true
        updateStatusItem()
    }

    func toggleMenuBar() {
        menuBarOn.toggle()
        updateStatusItem()
    }

    @objc func refreshAction() { refreshAll() }
    @objc func quitAction() { NSApp.terminate(nil) }
    @objc func newWidgetAction() { if let pc = panels.first { newWidget(from: pc) } }
    @objc func toggleMenuBarAction() { toggleMenuBar() }

    /// Servicios que aparecen en algún widget
    var shownServices: [Service] {
        Service.allCases.filter { s in panels.contains { $0.settings.cfg.services.contains(s) } }
    }

    /// Tamaño en la barra: -1 automático; 0 completo, 1 compacto, 2 suscripciones, 3 solo Claude, 4 solo personaje
    var statusPref: Int {
        get { UserDefaults.standard.object(forKey: "statusSize") as? Int ?? -1 }
        set { UserDefaults.standard.set(newValue, forKey: "statusSize") }
    }
    var statusLevel = 0
    var fitWork: DispatchWorkItem?
    var statusObservers: [NSObjectProtocol] = []
    lazy var popover: NSPopover = {
        let p = NSPopover()
        p.behavior = .transient
        p.animates = true
        p.appearance = NSAppearance(named: .darkAqua)
        return p
    }()
    lazy var popoverSettings = PanelSettings(PanelConfig(layout: .libre))

    func updateStatusItem() {
        let wanted = menuBarOn || minimized
        if !wanted {
            if popover.isShown { popover.performClose(nil) }
            if let item = statusItem { NSStatusBar.system.removeStatusItem(item) }
            statusItem = nil
            return
        }
        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item.autosaveName = "UsoDeClaude"
            item.behavior = []   // que no se pueda quitar sin querer arrastrándolo fuera
            item.isVisible = true // por si se quitó alguna vez arrastrándolo con ⌘
            statusItem = item
            if let b = item.button {
                b.target = self
                b.action = #selector(statusClicked(_:))
                b.sendAction(on: [.leftMouseUp, .rightMouseUp])
            }
            installStatusObservers()
            refitStatus()
            return
        }
        applyStatusTitle()
        scheduleFitCheck()
    }

    // Si no cabe en la barra (muesca del MacBook, menús largos de otra app), macOS lo esconde sin avisar.
    // Se comprueba si de verdad se ve y, si no, se pasa a una versión más pequeña.
    func statusVisible() -> Bool {
        guard let w = statusItem?.button?.window, let screen = w.screen else { return false }
        if !w.occlusionState.contains(.visible) { return false }
        let f = w.frame
        if f.width < 2 || f.minX < screen.frame.minX - 1 || f.maxX > screen.frame.maxX + 1 { return false }
        if #available(macOS 12.0, *), let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea, r.minX > l.maxX {
            let notch = NSRect(x: screen.frame.minX + l.maxX, y: f.minY, width: r.minX - l.maxX, height: f.height)
            if f.intersects(notch) { return false }
        }
        return true
    }

    /// Vuelve a probar desde el tamaño preferido (completo en automático)
    func refitStatus() {
        statusLevel = statusPref >= 0 ? statusPref : 0
        applyStatusTitle()
        scheduleFitCheck()
    }

    func scheduleFitCheck() {
        guard statusPref < 0 else { return }
        fitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.statusItem != nil else { return }
            // Con la barra oculta (pantalla completa) no se puede saber si cabe: no se toca
            guard NSMenu.menuBarVisible() else { return }
            if !self.statusVisible() && self.statusLevel < 4 {
                self.statusLevel += 1
                self.applyStatusTitle()
                self.scheduleFitCheck()
            }
        }
        fitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    func installStatusObservers() {
        guard statusObservers.isEmpty else { return }
        let nc = NSWorkspace.shared.notificationCenter
        // Al cambiar de app cambia el espacio libre de la barra (cada app tiene sus menús): si ya no cabe, se encoge
        statusObservers.append(nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleFitCheck()
        })
        statusObservers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.refitStatus()
        })
        // De vez en cuando prueba un tamaño más grande; si no cabe, vuelve al de antes al momento
        Timer.scheduledTimer(withTimeInterval: 240, repeats: true) { [weak self] _ in self?.tryGrowStatus() }
    }

    func tryGrowStatus() {
        guard statusPref < 0, statusLevel > 0, statusItem != nil, NSMenu.menuBarVisible(), !popover.isShown else { return }
        let before = statusLevel
        statusLevel -= 1
        applyStatusTitle()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self = self, self.statusLevel == before - 1 else { return }
            if !self.statusVisible() { self.statusLevel = before; self.applyStatusTitle() }
        }
    }

    func applyStatusTitle() {
        guard let button = statusItem?.button else { return }
        button.image = nil
        button.attributedTitle = statusTitle(statusLevel)
        let services = shownServices.isEmpty ? [Service.claude] : shownServices
        button.toolTip = services.map { model.card($0) }
            .map { "\($0.service.title): " + ($0.hasData ? $0.compact : ($0.error ?? "sin datos")) }.joined(separator: "\n")
    }

    func statusTitle(_ level: Int) -> NSAttributedString {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        let title = NSMutableAttributedString()
        func icon(_ img: NSImage?) {
            guard let img = img else { return }
            let a = NSTextAttachment()
            a.image = img
            a.bounds = CGRect(x: 0, y: -5, width: 19, height: 19)
            title.append(NSAttributedString(attachment: a))
        }
        func text(_ t: String, _ c: NSColor = .labelColor) {
            title.append(NSAttributedString(string: t, attributes: [.font: font, .foregroundColor: c]))
        }
        func small(_ t: String) {
            title.append(NSAttributedString(string: t, attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor]))
        }
        func pct(_ r: UsageRow?) -> String { r.map { "\(Int($0.percent.rounded()))%" } ?? "–" }
        let services = shownServices.isEmpty ? [Service.claude] : shownServices
        let everyCard = services.map { model.card($0) }
        let connected = everyCard.filter { $0.hasData || !model.notSetUp.contains($0.service) }
        let cards = connected.isEmpty ? everyCard : connected
        // El que va peor: es el que manda en las versiones pequeñas
        let worst = cards.filter { $0.hasData }.max { ($0.level ?? 0) < ($1.level ?? 0) } ?? cards[0]
        func short(_ c: Card) -> String {
            guard c.hasData else { return "–" }
            if c.service.isAPI || c.service == .elevenlabs { return c.short }
            return "\(Int((c.level ?? 0).rounded()))%"
        }
        switch level {
        case 0:
            for (i, c) in cards.enumerated() {
                let s = c.service
                if i > 0 { text("  ") }
                icon(Sprites.image(s.sprite, row: Sprites.row(c.level), frame: 0))
                if s.isAPI || s == .elevenlabs {
                    text(" " + (c.hasData ? c.short : "–"))
                } else {
                    let rows = s == .claude ? model.rows : model.gptRows
                    small(" sem ")
                    text(pct(rows.first { $0.window >= 6 * 86400 }))
                    small(" 5h ")
                    text(pct(rows.first { $0.window < 6 * 86400 }))
                }
            }
        case 1:
            // Un número por servicio: el más apurado de cada uno
            for (i, c) in cards.enumerated() {
                if i > 0 { text(" ") }
                icon(Sprites.image(c.service.sprite, row: Sprites.row(c.level), frame: 0))
                text(short(c))
            }
        case 2:
            // Solo las suscripciones (Claude y ChatGPT)
            let subs = cards.filter { !$0.service.isAPI && $0.service != .elevenlabs }
            for (i, c) in (subs.isEmpty ? [worst] : subs).enumerated() {
                if i > 0 { text(" ") }
                icon(Sprites.image(c.service.sprite, row: Sprites.row(c.level), frame: 0))
                text(short(c))
            }
        case 3:
            // Solo Claude
            let c = cards.first { $0.service == .claude } ?? worst
            icon(Sprites.image(c.service.sprite, row: Sprites.row(c.level), frame: 0))
            text(short(c))
        default:
            let c = cards.first { $0.service == .claude } ?? worst
            icon(Sprites.image(c.service.sprite, row: Sprites.row(c.level), frame: 0))
        }
        if title.length == 0 { text("Uso") }
        return title
    }

    @objc func statusClicked(_ sender: Any?) {
        let e = NSApp.currentEvent
        if e?.type == .rightMouseUp || e?.modifierFlags.contains(.control) == true { showStatusMenu() } else { togglePopover() }
    }

    /// Clic: el widget entero, desplegado bajo la barra
    func togglePopover() {
        guard let b = statusItem?.button else { return }
        if popover.isShown { popover.performClose(nil); return }
        let vf = (b.window?.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        // El desplegable mide lo que mide su contenido; aquí solo va lo máximo que cabe en esta pantalla
        var c = PanelConfig(layout: .libre)
        c.services = Service.allCases
        c.width = Double(vf.width) - 40
        c.height = Double(vf.height) - 30
        if popoverSettings.cfg.width != c.width || popoverSettings.cfg.height != c.height { popoverSettings.cfg = c }
        if popover.contentViewController == nil, let first = panels.first {
            let view = PopoverView(model: model, settings: popoverSettings, actions: actions(for: first),
                                   floatingShown: { [weak self] in !(self?.minimized ?? true) },
                                   toggleFloating: { [weak self] in
                                       guard let self = self else { return }
                                       if self.minimized { self.showAll() } else { self.minimize() }
                                   },
                                   showMenu: { [weak self] in
                                       self?.popover.performClose(nil)
                                       DispatchQueue.main.async { self?.showStatusMenu() }
                                   })
            let host = NSHostingController(rootView: view)
            host.sizingOptions = [.preferredContentSize]   // si cambian los datos con el desplegable abierto, se reajusta
            popover.contentViewController = host
        }
        if let v = popover.contentViewController?.view {
            v.layoutSubtreeIfNeeded()
            let fit = v.fittingSize
            if fit.width > 100, fit.height > 60 { popover.contentSize = fit }
        }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        // Si el dato tiene más de un minuto, se pide otro al abrir
        if let d = model.lastUpdate, Date().timeIntervalSince(d) > 60 { refreshAll() }
    }

    /// Clic derecho (o ⌃clic): las opciones
    func showStatusMenu() {
        guard let item = statusItem else { return }
        let menu = NSMenu()
        func add(_ title: String, _ sel: Selector, tag: Int = 0, on: Bool = false, to m: NSMenu? = nil) {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            i.target = self
            i.tag = tag
            i.state = on ? .on : .off
            (m ?? menu).addItem(i)
        }
        add("Ver el uso", #selector(popoverAction))
        add(minimized ? "Mostrar widget flotante  ⌃⌥⌘U" : "Ocultar widget flotante", #selector(toggleFloatingAction))
        add("Actualizar ahora", #selector(refreshAction))
        add("Nuevo widget", #selector(newWidgetAction))
        menu.addItem(.separator())
        add("Mostrar siempre en la barra de menús", #selector(toggleMenuBarAction), on: menuBarOn)
        let sizeItem = NSMenuItem(title: "Tamaño en la barra", action: nil, keyEquivalent: "")
        let sizes = NSMenu()
        for (t, v) in [("Automático (si no cabe, se encoge)", -1), ("Completo", 0), ("Compacto", 1), ("Solo Claude y ChatGPT", 2), ("Solo Claude", 3), ("Solo el personaje", 4)] {
            add(t, #selector(statusSizeAction(_:)), tag: v, on: statusPref == v, to: sizes)
        }
        sizeItem.submenu = sizes
        menu.addItem(sizeItem)
        // Cuentas y claves también desde la barra: con el flotante oculto no había forma de llegar a ellas
        let keysItem = NSMenuItem(title: "Cuentas y claves", action: nil, keyEquivalent: "")
        let keys = NSMenu()
        add("Iniciar sesión en claude.ai…", #selector(loginClaudeAction), to: keys)
        add("Iniciar sesión en OpenAI (saldo de la API)…", #selector(loginOpenAIAction), to: keys)
        add("Clave de la API de Claude (gasto del mes)…", #selector(anthropicKeyAction), to: keys)
        add("Clave de la API de Soniox…", #selector(sonioxKeyAction), to: keys)
        add("Clave de la API de ElevenLabs…", #selector(elevenKeyAction), to: keys)
        keysItem.submenu = keys
        menu.addItem(keysItem)
        menu.addItem(.separator())
        add("Salir", #selector(quitAction))
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc func popoverAction() { DispatchQueue.main.async { self.togglePopover() } }
    @objc func loginClaudeAction() { DispatchQueue.main.async { WebSession.shared.showLogin() } }
    @objc func loginOpenAIAction() { DispatchQueue.main.async { PlatformSession.shared.showLogin() } }
    @objc func anthropicKeyAction() { DispatchQueue.main.async { self.askAnthropicKey() } }
    @objc func sonioxKeyAction() { DispatchQueue.main.async { self.askSonioxKey() } }
    @objc func elevenKeyAction() { DispatchQueue.main.async { self.askElevenKey() } }
    @objc func toggleFloatingAction() { if minimized { showAll() } else { minimize() } }
    @objc func statusSizeAction(_ sender: NSMenuItem) {
        statusPref = sender.tag
        refitStatus()
    }

    // MARK: Instantánea para la página de Claude

    /// Guarda en ~/Library/Application Support/ClaudeUsage/estado.json lo mismo que pinta el widget,
    /// para que el artifact instalado como app de escritorio lo lea
    func writeSnapshot() {
        let now = Date()
        func ms(_ d: Date?) -> Any { d.map { Int($0.timeIntervalSince1970 * 1000) } ?? NSNull() }
        let services: [[String: Any]] = Service.allCases.map { s in
            let c = model.card(s)
            return [
                "key": s.rawValue, "title": s.title, "sprite": s.sprite, "isAPI": s.isAPI,
                "notSetUp": model.notSetUp.contains(s) && !c.hasData,
                "hasData": c.hasData, "level": c.level ?? NSNull(), "headline": c.headline, "caption": c.caption,
                "short": c.short, "compact": c.compact, "phrase": phrase(c, now), "error": c.error ?? NSNull(),
                "lines": c.lines.map { l -> [String: Any] in
                    ["label": l.label, "value": l.value, "percent": l.percent ?? NSNull(),
                     "reset": ms(l.reset), "window": l.window ?? NSNull()]
                },
            ]
        }
        let o: [String: Any] = ["updated": ms(model.lastUpdate), "written": ms(now), "loading": model.loading,
                                "version": Updater.installed ?? "", "services": services]
        guard let data = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted]) else { return }
        try? FileManager.default.createDirectory(at: Updater.support, withIntermediateDirectories: true)
        try? data.write(to: Updater.support.appendingPathComponent("estado.json"), options: .atomic)
        // Copia en Google Drive (si está Drive para escritorio): así la página de Claude lo lee desde
        // cualquier ordenador, con el conector de Drive, sin instalar nada. Como mucho una vez por minuto.
        if now.timeIntervalSince(lastDriveWrite) > 55 || model.loading == false && lastDriveWrite == .distantPast {
            lastDriveWrite = now
            let cloud = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/CloudStorage")
            let drives = ((try? FileManager.default.contentsOfDirectory(atPath: cloud.path)) ?? []).filter { $0.hasPrefix("GoogleDrive-") }
            for d in drives {
                for root in ["Mi unidad", "My Drive"] {
                    let dir = cloud.appendingPathComponent(d).appendingPathComponent(root)
                    if FileManager.default.fileExists(atPath: dir.path) {
                        try? data.write(to: dir.appendingPathComponent("uso-de-claude-estado.json"), options: .atomic)
                    }
                }
            }
        }
    }
    var lastDriveWrite = Date.distantPast

    // MARK: Claves

    func askSessionKey() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "sessionKey de claude.ai"
        alert.informativeText = "Opcional: úsala si no tienes Claude Code o su token caduca a menudo. En claude.ai abre el inspector web (⌥⌘I) › Almacenamiento/Application › Cookies › claude.ai y copia el valor de «sessionKey». Se guarda solo en el Llavero de este Mac."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "sk-ant-sid01-…"
        alert.accessoryView = field
        alert.addButton(withTitle: "Guardar")
        alert.addButton(withTitle: "Cancelar")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("sessionKey=") { value = String(value.dropFirst("sessionKey=".count)) }
        guard !value.isEmpty else { return }
        KeychainStore.save(value)
        UserDefaults.standard.removeObject(forKey: "orgId")
        model.refresh()
    }

    func askAnthropicKey() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Clave de administrador de la API de Claude"
        alert.informativeText = "Pega una clave de administrador (empieza por sk-ant-admin; se crea en la consola de Claude › Settings › Admin keys y solo existe si la cuenta es de organización). Con ella el widget lee el gasto del mes y el de hoy. Anthropic no da el saldo de créditos por API. Se guarda solo en este Mac. Déjala vacía para borrarla."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        field.placeholderString = "sk-ant-admin…"
        alert.accessoryView = field
        alert.addButton(withTitle: "Guardar")
        alert.addButton(withTitle: "Cancelar")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { Secret.delete(AnthropicAPI.account); model.anthropic = nil } else { Secret.save(value, AnthropicAPI.account) }
        model.refreshAPIs(force: true)
        let ok = NSAlert()
        ok.messageText = value.isEmpty ? "Clave de la API de Claude borrada" : "Clave de la API de Claude guardada"
        ok.informativeText = value.isEmpty ? "" : "Empieza por \(Secret.hint(AnthropicAPI.account)) y tiene \(value.count) caracteres." +
            (value.hasPrefix("sk-ant-admin") ? "" : "\n\nOjo: no empieza por sk-ant-admin. Las claves normales (sk-ant-api…) no dan acceso al gasto.")
        ok.runModal()
    }

    func askElevenKey() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Clave de la API de ElevenLabs"
        alert.informativeText = "Crea una clave en elevenlabs.io › Developers › API Keys con permiso de lectura en «User» (lo demás puede quedar sin acceso). Con ella el widget lee los créditos usados y cuándo se reinician. Se guarda solo en este Mac. Déjala vacía para borrarla."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        field.stringValue = ""
        alert.accessoryView = field
        alert.addButton(withTitle: "Guardar")
        alert.addButton(withTitle: "Cancelar")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { Secret.delete(ElevenAPI.account); model.eleven = nil } else { Secret.save(value, ElevenAPI.account) }
        model.refreshAPIs(force: true)
        let ok = NSAlert()
        ok.messageText = value.isEmpty ? "Clave de ElevenLabs borrada" : "Clave de ElevenLabs guardada"
        ok.informativeText = value.isEmpty ? "" : "Empieza por \(Secret.hint(ElevenAPI.account)) y tiene \(value.count) caracteres."
        ok.runModal()
    }

    func askSonioxKey() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Clave de la API de Soniox"
        alert.informativeText = "Pega una clave de organización de Soniox (empieza por snx_org_; console.soniox.com › Settings › Organization API keys). Las claves de proyecto (snx_proj_) no dan acceso al saldo. Con ella el widget lee el saldo prepago y el gasto del mes. Se guarda solo en el Llavero de este Mac. Déjala vacía para borrarla."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Guardar")
        alert.addButton(withTitle: "Cancelar")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { Secret.delete(SonioxAPI.account); model.soniox = nil } else { Secret.save(value, SonioxAPI.account) }
        model.refreshAPIs(force: true)
        // Confirmación: qué se ha guardado (solo el principio y la longitud)
        let ok = NSAlert()
        ok.messageText = value.isEmpty ? "Clave de Soniox borrada" : "Clave de Soniox guardada"
        ok.informativeText = value.isEmpty ? "" : "Empieza por \(Secret.hint(SonioxAPI.account)) y tiene \(value.count) caracteres." +
            (value.hasPrefix("snx_org_") ? "" : "\n\nOjo: no empieza por snx_org_. Soniox solo da el saldo con una clave de organización.")
        ok.runModal()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
// Menú Edición invisible: sin él, ⌘V, ⌘C, ⌘X y ⌘A no funcionan en los campos de texto
let mainMenu = NSMenu()
let editItem = NSMenuItem()
let editMenu = NSMenu(title: "Edición")
editMenu.addItem(withTitle: "Deshacer", action: Selector(("undo:")), keyEquivalent: "z")
editMenu.addItem(withTitle: "Cortar", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
editMenu.addItem(withTitle: "Copiar", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
editMenu.addItem(withTitle: "Pegar", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
editMenu.addItem(withTitle: "Seleccionar todo", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
editItem.submenu = editMenu
mainMenu.addItem(editItem)
app.mainMenu = mainMenu
app.run()
