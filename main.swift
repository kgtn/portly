// Portly — крошечная утилита для строки меню macOS.
// Показывает слушающие TCP-порты (dev-серверы, контейнеры), кто их запустил,
// на каком адресе они слушают, и позволяет их открыть/остановить.
// Сборка: ./build.sh install   |   Отладка: Portly --dump

import AppKit
import Combine
import Darwin
import SwiftUI

// MARK: - Язык интерфейса

/// Русский, если он первый среди языков системы, иначе английский.
/// Переопределить: `defaults write local.portly lang en` (или ru), для --dump — PORTLY_LANG=en.
let isRU: Bool = {
    if let forced = ProcessInfo.processInfo.environment["PORTLY_LANG"] ?? UserDefaults.standard.string(forKey: "lang") {
        return forced.hasPrefix("ru")
    }
    return (Locale.preferredLanguages.first ?? "en").hasPrefix("ru")
}()

func L(_ ru: String, _ en: String) -> String { isRU ? ru : en }

// MARK: - Модель

struct Proc {
    let pid: Int32
    let ppid: Int32
    let rssKB: Int
    let cpu: Double
    let etime: String
    let args: String
}

struct Server {
    let pid: Int32
    let port: Int
    let addrs: [String]
    let exposed: Bool          // слушает на всех интерфейсах (видно из сети)
    let name: String           // короткое имя команды
    let args: String
    let cwd: String?
    let group: String          // кто запустил (IDE / терминал / приложение)
    let groupAppPath: String?  // путь к .app для иконки
    let agent: String?         // CLI-агент в цепочке (Claude Code, Codex, …)
    let chain: [String]
    let memKB: Int             // память процесса + всех его потомков
    let cpu: Double
    let etime: String
    let container: String?     // имя docker-контейнера, если порт его
    let isVirt: Bool           // docker/orbstack/VM-бэкенд — не убивать
    let orphan: Bool           // родитель завершился, автор восстановлен по responsible pid
    let noise: Bool            // системный/служебный порт приложения
    let job: String?           // метка LaunchAgent, если процесс запущен автозапуском
    let tunnel: String?        // для ssh -L: куда ведёт туннель
    var http: Bool = false     // порт отвечает по HTTP (можно открыть в браузере)

    /// Ключ для «Скрыть»: переживает перезапуск процесса (PID не используется).
    var hideKey: String {
        if let c = container { return "container:" + String(c.prefix { $0 != " " }) }
        if let j = job { return "job:" + j }
        return "cmd:\(name)@\(port)"
    }
}

/// Человеческое имя скрытого элемента по его ключу.
func hideKeyTitle(_ key: String) -> String {
    if key.hasPrefix("container:") { return L("Контейнер ", "Container ") + key.dropFirst(10) }
    if key.hasPrefix("job:") { return L("Автозапуск ", "Autostart ") + key.dropFirst(4) }
    let s = key.hasPrefix("cmd:") ? String(key.dropFirst(4)) : key
    guard let at = s.lastIndex(of: "@") else { return s }
    return "\(s[s.index(after: at)...])  \(s[..<at])"
}

// MARK: - Проверка HTTP

/// Кеш «отвечает ли порт по HTTP»: pid:port -> (результат, когда проверяли).
/// Отрицательный результат перепроверяется через 30 с (сервер мог ещё стартовать).
var httpCache: [String: (ok: Bool, at: Date)] = [:]

func probeHTTP(port: Int, addrs: [String]) -> Bool {
    let host = addrs.contains { ["*", "0.0.0.0", "127.0.0.1"].contains($0) } ? "127.0.0.1"
        : (addrs.contains { $0 == "::" || $0 == "::1" } ? "::1" : (addrs.first ?? "127.0.0.1"))
    var hints = addrinfo()
    hints.ai_socktype = SOCK_STREAM
    hints.ai_flags = AI_NUMERICHOST
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(port), &hints, &res) == 0, let ai = res else { return false }
    defer { freeaddrinfo(res) }
    let fd = socket(ai.pointee.ai_family, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var tv = timeval(tv_sec: 0, tv_usec: 700_000)
    let tvLen = socklen_t(MemoryLayout<timeval>.size)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, tvLen)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, tvLen)
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    guard connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 else { return false }
    let req = "HEAD / HTTP/1.0\r\nHost: localhost\r\nUser-Agent: Portly\r\n\r\n"
    guard req.withCString({ send(fd, $0, strlen($0), 0) }) > 0 else { return false }
    var buf = [UInt8](repeating: 0, count: 5)
    return recv(fd, &buf, 5, MSG_WAITALL) == 5 && buf == Array("HTTP/".utf8)
}

// MARK: - Сбор данных

let interpreters: Set<String> = ["node", "python", "python3", "ruby", "bun", "deno", "php", "java", "perl", "Python", "uv", "uvx", "npx", "pnpm", "yarn", "npm"]
let shells: Set<String> = ["zsh", "bash", "sh", "fish", "nu", "tmux", "screen", "dash", "login", "xonsh"]
let agentNames: [String: String] = [
    "claude": "Claude Code", "codex": "Codex", "gemini": "Gemini CLI", "aider": "Aider",
    "opencode": "opencode", "amp": "Amp", "goose": "Goose", "cursor-agent": "Cursor Agent",
    "qwen": "Qwen Code", "crush": "Crush", "copilot": "Copilot CLI", "droid": "Droid",
    "kiro-cli": "Kiro CLI", "cline": "Cline", "openhands": "OpenHands",
]
let virtMarkers = ["docker", "orbstack", "colima", "lima", "rancher", "podman", "qemu", "vfkit",
                   "virtualbox", "vboxheadless", "parallels", "utm", "multipass", "krunkit"]
let prettyApps: [String: String] = [
    "Visual Studio Code": "VS Code", "Code - Insiders": "VS Code Insiders", "iTerm": "iTerm2",
    "Claude": "Claude", "Docker": "Docker Desktop",
]

func run(_ path: String, _ args: [String], timeout: TimeInterval = 3) -> String {
    guard FileManager.default.isExecutableFile(atPath: path) else { return "" }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    var env = ProcessInfo.processInfo.environment
    env["LC_ALL"] = "C"
    p.environment = env
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return "" }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { p.terminate() } }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

func readProcs() -> [Int32: Proc] {
    let out = run("/bin/ps", ["-axww", "-o", "pid=,ppid=,rss=,%cpu=,etime=,args="])
    var r: [Int32: Proc] = [:]
    for line in out.split(separator: "\n") {
        let f = line.split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true)
        guard f.count >= 5, let pid = Int32(f[0]), let ppid = Int32(f[1]) else { continue }
        r[pid] = Proc(pid: pid, ppid: ppid, rssKB: Int(f[2]) ?? 0, cpu: Double(f[3]) ?? 0,
                      etime: String(f[4]), args: f.count > 5 ? String(f[5]) : "")
    }
    return r
}

func readListeners() -> [(pid: Int32, port: Int, addrs: Set<String>)] {
    let out = run("/usr/sbin/lsof", ["-nP", "-w", "-iTCP", "-sTCP:LISTEN", "-Fpn"])
    var map: [String: (pid: Int32, port: Int, addrs: Set<String>)] = [:]
    var pid: Int32 = 0
    for line in out.split(separator: "\n") {
        guard let c = line.first else { continue }
        let v = String(line.dropFirst())
        if c == "p" { pid = Int32(v) ?? 0; continue }
        guard c == "n", let i = v.lastIndex(of: ":"), let port = Int(v[v.index(after: i)...]) else { continue }
        let host = String(v[..<i]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        map["\(pid):\(port)", default: (pid, port, [])].addrs.insert(host)
    }
    return Array(map.values)
}

/// «Ответственный» процесс (как в Activity Monitor). Переживает смену родителя:
/// сервер, запущенный агентом в фоне и осиротевший, всё равно указывает на агента/IDE.
let responsibleFn: (@convention(c) (Int32) -> Int32)? = {
    guard let s = dlsym(dlopen(nil, RTLD_NOW), "responsibility_get_pid_responsible_for_pid") else { return nil }
    return unsafeBitCast(s, to: (@convention(c) (Int32) -> Int32).self)
}()

func exePath(_ pid: Int32) -> String {
    var buf = [CChar](repeating: 0, count: 4096)
    return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
}

func cwdOf(_ pid: Int32) -> String? {
    var info = proc_vnodepathinfo()
    let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
    let s = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw in
        String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
    }
    return (s.isEmpty || s == "/") ? nil : s
}

/// Внешний .app в пути: "/Applications/Cursor.app/Contents/…/Helper.app/…" -> ("Cursor", "/Applications/Cursor.app")
func outerApp(_ path: String) -> (name: String, path: String)? {
    guard let r = path.range(of: ".app/") ?? (path.hasSuffix(".app") ? path.range(of: ".app", options: .backwards) : nil) else { return nil }
    let bundle = String(path[..<r.upperBound]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let full = "/" + bundle
    let name = ((full as NSString).lastPathComponent as NSString).deletingPathExtension
    return (prettyApps[name] ?? name, full)
}

func baseName(_ s: String) -> String {
    var b = (s as NSString).lastPathComponent
    if b.hasPrefix("-") { b.removeFirst() } // login-shell "-zsh"
    return b
}

/// Аргументы без пути к исполняемому файлу (путь может содержать пробелы).
func argTokens(_ p: Proc, exe: String) -> [String] {
    var rest = p.args
    if !exe.isEmpty, rest.hasPrefix(exe) { rest = String(rest.dropFirst(exe.count)) }
    else if let sp = rest.firstIndex(of: " ") { rest = String(rest[sp...]) } else { rest = "" }
    return rest.split(separator: " ").map(String.init)
}

func agentOf(_ p: Proc, exe: String) -> String? {
    let lower = exe.lowercased()
    if lower.contains("claude-code") || lower.contains("/.local/share/claude/") { return "Claude Code" }
    if let a = agentNames[baseName(exe)] { return a }
    let toks = argTokens(p, exe: exe)
    if interpreters.contains(baseName(exe)), let first = toks.first(where: { !$0.hasPrefix("-") }) {
        let b = baseName(first)
        if let a = agentNames[b] { return a }
        if first.contains("@anthropic-ai/claude-code") { return "Claude Code" }
        if first.contains("@openai/codex") { return "Codex" }
        if first.contains("@google/gemini-cli") { return "Gemini CLI" }
    }
    return nil
}

func shortName(_ p: Proc, exe: String) -> String {
    let base = baseName(exe.isEmpty ? (p.args.split(separator: " ").first.map(String.init) ?? "?") : exe)
    let toks = argTokens(p, exe: exe)
    guard interpreters.contains(base) || base.lowercased().hasPrefix("python") else { return base }
    var i = 0
    while i < toks.count {
        let t = toks[i]
        if t == "-m", i + 1 < toks.count { return ([toks[i + 1]] + toks.dropFirst(i + 2).prefix(1)).joined(separator: " ") }
        if t.hasPrefix("-") { i += 1; continue }
        // путь к скрипту может содержать пробелы ("Application Support") — склеиваем, пока файл не найдётся
        var script = t
        if t.hasPrefix("/") || t.hasPrefix("~") {
            for j in i..<min(toks.count, i + 8) {
                let cand = toks[i...j].joined(separator: " ")
                if FileManager.default.fileExists(atPath: cand) { script = cand; i = j; break }
            }
        }
        let b = baseName(script)
        let next = toks.dropFirst(i + 1).first.map { $0.hasPrefix("-") || $0.contains("/") ? "" : " " + $0 } ?? ""
        return b + next
    }
    return base
}

func dockerBinary() -> String? {
    ["/usr/local/bin/docker", "/opt/homebrew/bin/docker", NSHomeDirectory() + "/.orbstack/bin/docker",
     "/Applications/Docker.app/Contents/Resources/bin/docker", NSHomeDirectory() + "/.rd/bin/docker"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
}

/// host-порт -> (имя контейнера, образ)
func dockerPorts() -> [Int: (name: String, image: String)] {
    guard let d = dockerBinary() else { return [:] }
    let out = run(d, ["ps", "--format", "{{.Names}}\t{{.Image}}\t{{.Ports}}"], timeout: 2)
    var r: [Int: (String, String)] = [:]
    for line in out.split(separator: "\n") {
        let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard f.count == 3 else { continue }
        for spec in f[2].components(separatedBy: ", ") {
            guard let arrow = spec.range(of: "->") else { continue }
            let left = spec[..<arrow.lowerBound]
            guard let c = left.lastIndex(of: ":") else { continue }
            let ports = left[left.index(after: c)...].split(separator: "-").compactMap { Int($0) }
            if ports.count == 2 { for p in ports[0]...ports[1] { r[p] = (f[0], f[1]) } }
            else if let p = ports.first { r[p] = (f[0], f[1]) }
        }
    }
    return r
}

func collect() -> [Server] {
    let procs = readProcs()
    let listeners = readListeners()
    var children: [Int32: [Int32]] = [:]
    for p in procs.values { children[p.ppid, default: []].append(p.pid) }
    func subtreeKB(_ pid: Int32) -> Int {
        var total = 0, stack = [pid], seen = Set<Int32>()
        while let x = stack.popLast(), seen.insert(x).inserted {
            total += procs[x]?.rssKB ?? 0
            stack += children[x] ?? []
        }
        return total
    }
    var exeCache: [Int32: String] = [:]
    func exe(_ pid: Int32) -> String {
        if let e = exeCache[pid] { return e }
        let e = exePath(pid); exeCache[pid] = e; return e
    }

    let needDocker = listeners.contains { l in virtMarkers.contains { exe(l.pid).lowercased().contains($0) } }
    let docker = needDocker ? dockerPorts() : [:]

    // pid -> метка задания launchd (запрашиваем только если понадобится)
    var jobs: [Int32: String]?
    func jobLabel(_ pid: Int32) -> String? {
        if jobs == nil {
            var m: [Int32: String] = [:]
            for line in run("/bin/launchctl", ["list"]).split(separator: "\n").dropFirst() {
                let f = line.split(separator: "\t")
                if f.count == 3, let p = Int32(f[0]) { m[p] = String(f[2]) }
            }
            jobs = m
        }
        guard let l = jobs?[pid], !l.hasPrefix("application."), !l.hasPrefix("com.apple.") else { return nil }
        return l
    }

    var result: [Server] = listeners.compactMap { l in
        guard let p = procs[l.pid] else { return nil }
        let myExe = exe(l.pid)
        // предки (без launchd)
        func ancestors(from start: Proc?) -> [Proc] {
            var r: [Proc] = []
            var cur = start
            while let c = cur, r.count < 64 { r.append(c); cur = c.ppid > 1 ? procs[c.ppid] : nil }
            return r
        }
        var anc = ancestors(from: p.ppid > 1 ? procs[p.ppid] : nil)
        // Осиротевший процесс (родитель уже завершился) — восстанавливаем автора через responsible pid
        var orphan = false
        if anc.isEmpty, let f = responsibleFn {
            let r = f(l.pid)
            if r > 1, r != l.pid { anc = ancestors(from: procs[r]); orphan = true }
        }

        let selfAgent = agentOf(p, exe: myExe)
        let agent = selfAgent ?? anc.lazy.compactMap { agentOf($0, exe: exe($0.pid)) }.first
        let launcher = anc.reversed().lazy.compactMap { outerApp(exe($0.pid)) }.first
        // Корень цепочки запущен launchd? Тогда это, скорее всего, LaunchAgent (автозапуск, brew services…)
        let root = anc.last ?? p
        let job = root.ppid == 1 ? jobLabel(root.pid) : nil   // GUI-приложения (application.*) отфильтрованы
        let group: String
        if job != nil { group = L("Автозапуск", "Autostart") }
        else if let a = launcher { group = a.name }
        else if let top = anc.last { group = baseName(exe(top.pid).isEmpty ? top.args : exe(top.pid)) }
        else { group = L("Фоновые (launchd)", "Background (launchd)") }

        // ssh -L: показываем, куда ведёт туннель
        var tunnel: String?
        if baseName(myExe) == "ssh" {
            let toks = argTokens(p, exe: myExe)
            if let i = toks.firstIndex(of: "-L"), i + 1 < toks.count, let dest = toks.last, !dest.hasPrefix("-") {
                let spec = toks[i + 1].split(separator: ":")
                let target = spec.count >= 2 ? "\(spec[spec.count - 2]):\(spec[spec.count - 1])" : toks[i + 1]
                tunnel = "\(dest) → \(target)"
            }
        }

        let lowerExe = myExe.lowercased()
        let isVirt = virtMarkers.contains { lowerExe.contains($0) }
        let viaShell = anc.contains { shells.contains(baseName(exe($0.pid).isEmpty ? $0.args : exe($0.pid))) }
        let isInterp = interpreters.contains(baseName(myExe)) || baseName(myExe).lowercased().hasPrefix("python")
        let sysPath = ["/System/", "/usr/libexec/", "/usr/sbin/", "/Library/Apple/"].contains { myExe.hasPrefix($0) }
        let installedApp = outerApp(myExe).map { a in
            ["/Applications/", "/System/", NSHomeDirectory() + "/Applications/"].contains { a.path.hasPrefix($0) }
        } ?? false
        let noise: Bool
        if isVirt { noise = false }
        else if selfAgent != nil { noise = true }            // внутренние порты самих агентов
        else if sysPath { noise = true }
        else if viaShell || agent != nil || isInterp { noise = false }
        else { noise = installedApp }

        let addrs = l.addrs.sorted()
        let exposed = l.addrs.contains { $0 == "*" || $0 == "0.0.0.0" || $0 == "::" }
        let cont = docker[l.port]
        return Server(
            pid: l.pid, port: l.port, addrs: addrs, exposed: exposed,
            name: cont.map { $0.name } ?? (tunnel != nil ? L("ssh-туннель", "ssh tunnel") : shortName(p, exe: myExe)),
            args: p.args, cwd: cwdOf(l.pid), group: group, groupAppPath: job == nil ? launcher?.path : nil,
            agent: agent, chain: [baseName(myExe.isEmpty ? p.args : myExe)] + anc.map { baseName(exe($0.pid).isEmpty ? $0.args : exe($0.pid)) },
            memKB: subtreeKB(l.pid), cpu: p.cpu, etime: p.etime,
            container: cont.map { "\($0.name) (\($0.image))" }, isVirt: isVirt, orphan: orphan, noise: noise, job: job, tunnel: tunnel)
    }

    // HTTP-проверка: один раз на процесс+порт, отрицательные — повторно через 30 с
    let now = Date()
    var alive = Set<String>()
    for i in result.indices where !result[i].noise {
        let key = "\(result[i].pid):\(result[i].port)"
        alive.insert(key)
        if let c = httpCache[key], c.ok || now.timeIntervalSince(c.at) < 30 { result[i].http = c.ok; continue }
        let ok = probeHTTP(port: result[i].port, addrs: result[i].addrs)
        httpCache[key] = (ok, now)
        result[i].http = ok
    }
    httpCache = httpCache.filter { alive.contains($0.key) }

    return result.sorted { ($0.group, $0.port) < ($1.group, $1.port) }
}

func lanIP() -> String? {
    var ifap: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifap) == 0, let first = ifap else { return nil }
    defer { freeifaddrs(ifap) }
    for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
        let ifa = ptr.pointee
        guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
              String(cString: ifa.ifa_name).hasPrefix("en") else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            return String(cString: host)
        }
    }
    return nil
}

// MARK: - Форматирование

func fmtMem(_ kb: Int) -> String {
    kb >= 1024 * 1024
        ? String(format: "%.1f ", Double(kb) / 1048576).replacingOccurrences(of: ".", with: isRU ? "," : ".") + L("ГБ", "GB")
        : "\(max(1, kb / 1024)) " + L("МБ", "MB")
}

func fmtUptime(_ e: String) -> String {
    // ps etime: [[dd-]hh:]mm:ss
    var days = 0, rest = Substring(e)
    if let d = e.firstIndex(of: "-") { days = Int(e[..<d]) ?? 0; rest = e[e.index(after: d)...] }
    let parts = rest.split(separator: ":").compactMap { Int($0) }
    let (h, m) = parts.count == 3 ? (parts[0], parts[1]) : (0, parts.first ?? 0)
    if days > 0 { return L("\(days) д \(h) ч", "\(days) d \(h) h") }
    if h > 0 { return L("\(h) ч \(m) мин", "\(h) h \(m) min") }
    return m == 0 ? L("< 1 мин", "< 1 min") : L("\(m) мин", "\(m) min")
}

func tilde(_ p: String) -> String {
    let home = NSHomeDirectory()
    return p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p
}

// MARK: - CLI-режим

if CommandLine.arguments.contains("--dump") {
    let all = CommandLine.arguments.contains("--all")
    let hiddenKeys = Set(UserDefaults.standard.stringArray(forKey: "hidden") ?? [])
    for s in collect() where all || !s.noise {
        let who = [s.group, s.job ?? s.agent, s.orphan ? L("(осиротел)", "(orphaned)") : nil].compactMap { $0 }.joined(separator: " → ")
        func pad(_ x: String, _ n: Int) -> String { x.count >= n ? x + " " : x + String(repeating: " ", count: n - x.count) }
        print(pad(":\(s.port)", 7) + pad(s.name, 30) + pad(who, 26) + pad(s.addrs.joined(separator: ","), 12)
              + pad("pid \(s.pid)", 10) + pad(fmtMem(s.memKB), 8) + pad("up " + fmtUptime(s.etime), 12)
              + tilde(s.cwd ?? "-") + (s.http ? "  [http]" : "") + (s.tunnel.map { L("  [туннель ", "  [tunnel ") + $0 + "]" } ?? "")
              + (s.noise ? L("  [служебный]", "  [service]") : "") + (hiddenKeys.contains(s.hideKey) ? L("  [скрыт]", "  [hidden]") : ""))
    }
    exit(0)
}

func plural(_ n: Int) -> String {
    if !isRU { return n == 1 ? "1 server" : "\(n) servers" }
    let m10 = n % 10, m100 = n % 100
    if m10 == 1 && m100 != 11 { return "\(n) сервер" }
    if (2...4).contains(m10) && !(12...14).contains(m100) { return "\(n) сервера" }
    return "\(n) серверов"
}

// MARK: - Внешний вид

/// Системные цвета: сами подстраиваются под светлую и тёмную тему и повышенный контраст.
enum P {
    static let text = Color(nsColor: .labelColor)
    static let second = Color(nsColor: .secondaryLabelColor)
    static let muted = Color(nsColor: .tertiaryLabelColor)
    static let line = Color(nsColor: .separatorColor)
    static let fill = Color.primary.opacity(0.07)
    static let press = Color.primary.opacity(0.13)
    static let green = Color(nsColor: .systemGreen)
    static let blue = Color(nsColor: .systemBlue)
    static let orange = Color(nsColor: .systemOrange)
    static let red = Color(nsColor: .systemRed)
    static let width: CGFloat = 340
}

let frameworks: [(String, String)] = [
    ("vitepress", "VitePress"), ("vite", "Vite"), ("next", "Next.js"), ("nuxt", "Nuxt"), ("nuxi", "Nuxt"),
    ("astro", "Astro"), ("remix", "Remix"), ("storybook", "Storybook"), ("webpack", "webpack"),
    ("webpack-dev-server", "webpack"), ("parcel", "Parcel"), ("gatsby", "Gatsby"), ("docusaurus", "Docusaurus"),
    ("uvicorn", "Uvicorn"), ("gunicorn", "Gunicorn"), ("hypercorn", "Hypercorn"), ("fastapi", "FastAPI"),
    ("flask", "Flask"), ("manage.py", "Django"), ("streamlit", "Streamlit"), ("jupyter", "Jupyter"),
    ("jupyter-lab", "Jupyter"), ("mkdocs", "MkDocs"), ("http.server", "http.server"), ("rails", "Rails"),
    ("hugo", "Hugo"), ("jekyll", "Jekyll"), ("expo", "Expo"), ("wrangler", "Wrangler"), ("ollama", "Ollama"),
]

extension Server: Identifiable {
    var id: String { "\(pid):\(port)" }
    var containerName: String? { container.map { String($0.prefix { $0 != " " }) } }
    var image: String? {
        guard let c = container, let open = c.firstIndex(of: "(") else { return nil }
        return String(c[c.index(after: open)...].dropLast())
    }
    /// Крупная строка: проект, контейнер или команда.
    var title: String {
        if let c = containerName { return c }
        if tunnel != nil { return name }
        if let c = cwd, c != NSHomeDirectory() { return (c as NSString).lastPathComponent }
        return name
    }
    /// Мелкая строка: фреймворк, образ, адрес туннеля или команда.
    var service: String {
        if let i = image { return i }
        if let t = tunnel { return t }
        let toks = Set(args.lowercased().split(separator: " ").map { baseName(String($0)) })
        if let f = frameworks.first(where: { toks.contains($0.0) }) { return f.1 }
        let clean = name.split(separator: " ").filter { Int($0) == nil }.joined(separator: " ")
        return clean.isEmpty ? name : clean
    }
    var tone: Color { container != nil ? P.blue : (exposed ? P.orange : P.green) }
    var kindTitle: String {
        container != nil ? L("Docker-контейнер", "Docker container")
            : (exposed ? L("Доступен из сети", "Reachable from network") : L("Только этот Mac", "This Mac only"))
    }
    var canStop: Bool { container != nil || (!isVirt && !noise) }
    var launchedBy: String {
        if let j = job { return L("Автозапуск · ", "Autostart · ") + j }
        let who = [agent, group].compactMap { $0 }.joined(separator: L(" в ", " in "))
        return who + (orphan ? L(" · осиротел", " · orphaned") : "")
    }
}

// MARK: - Состояние панели

enum Page: Equatable { case list, settings, hidden, detail(String), group(String), confirm }

struct Toast: Identifiable {
    let id = UUID()
    let text: String
    var actionLabel: String?
    var action: (() -> Void)?
}

struct Pending {
    let title: String
    let message: String
    let label: String
    let targets: [Server]
    let force: Bool
}

final class Store: ObservableObject {
    @Published var servers: [Server] = []
    @Published var hidden = Set(UserDefaults.standard.stringArray(forKey: "hidden") ?? [])
    @Published var showAll = UserDefaults.standard.bool(forKey: "showAll")
    @Published var collapsed = Set(UserDefaults.standard.stringArray(forKey: "collapsed") ?? [])
    @Published var page: Page = .list
    @Published var toast: Toast?
    @Published var optionDown = false
    @Published var spin: Double = 0
    var pending: Pending?
    var history: [Page] = []
    var lan: String?
    var persist = true                       // в режиме --render ничего не сохраняем
    var onRefresh: () -> Void = {}
    var onLeave: () -> Void = {}             // открыли что-то в другом приложении — панель больше не нужна
    let agentPlist = NSHomeDirectory() + "/Library/LaunchAgents/local.portly.plist"

    var visible: [Server] { servers.filter { (showAll || !$0.noise) && !hidden.contains($0.hideKey) } }
    var groups: [String] {
        var seen = Set<String>()
        return visible.compactMap { seen.insert($0.group).inserted ? $0.group : nil }
    }
    var hiddenServers: [Server] { servers.filter { hidden.contains($0.hideKey) } }
    var hiddenIdle: [String] { hidden.filter { k in !servers.contains { $0.hideKey == k } }.sorted() }
    var totalMem: Int { visible.reduce(0) { $0 + $1.memKB } }
    var maxHeight: CGFloat { min(620, (NSScreen.main?.visibleFrame.height ?? 800) - 240) }
    func server(_ id: String) -> Server? { servers.first { $0.id == id } }

    // навигация
    func go(_ p: Page) {
        history.append(page)
        withAnimation(M.motion) { page = p }
    }
    func goBack() { withAnimation(M.motion) { page = history.popLast() ?? .list } }
    func home() {
        history = []
        withAnimation(M.motion) { page = .list }
    }

    // уведомления внизу панели
    func notify(_ text: String, _ label: String? = nil, _ action: (() -> Void)? = nil) {
        let t = Toast(text: text, actionLabel: label, action: action)
        withAnimation(.easeOut(duration: 0.15)) { toast = t }
        DispatchQueue.main.asyncAfter(deadline: .now() + (action == nil ? 2.3 : 4.7)) { [weak self] in
            if self?.toast?.id == t.id { withAnimation { self?.toast = nil } }
        }
    }

    // действия
    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        notify(L("Скопировано в буфер обмена", "Copied to clipboard"))
    }
    func open(_ url: String) { if let u = URL(string: url) { NSWorkspace.shared.open(u) }; onLeave() }
    func reveal(_ path: String) { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path); onLeave() }
    func refreshTapped() {
        withAnimation(.easeInOut(duration: 0.54)) { spin += 360 }
        onRefresh()
        notify(L("Список обновлён", "List refreshed"))
    }
    func save(_ key: String, _ value: Any) { if persist { UserDefaults.standard.set(value, forKey: key) } }
    func toggleCollapse(_ g: String) {
        withAnimation(M.motion) { if collapsed.contains(g) { collapsed.remove(g) } else { collapsed.insert(g) } }
        save("collapsed", Array(collapsed))
    }
    func hide(_ items: [Server]) {
        let keys = Set(items.map(\.hideKey)).subtracting(hidden)
        hidden.formUnion(keys)
        save("hidden", Array(hidden))
        home()
        notify(L("Скрыто", "Hidden") + " · \(items.count)", L("Отменить", "Undo")) { [weak self] in
            guard let self else { return }
            self.hidden.subtract(keys)
            self.save("hidden", Array(self.hidden))
        }
    }
    func unhide(_ keys: [String]) {
        hidden.subtract(keys)
        save("hidden", Array(hidden))
        if hidden.isEmpty { goBack() }
        notify(L("Возвращено в список", "Back in the list") + " · \(keys.count)")
    }
    func toggleAll() { showAll.toggle(); save("showAll", showAll) }
    var launchAtLogin: Bool { FileManager.default.fileExists(atPath: agentPlist) }
    func toggleLogin() {
        let fm = FileManager.default
        if fm.fileExists(atPath: agentPlist) { try? fm.removeItem(atPath: agentPlist) } else {
            let plist: [String: Any] = ["Label": "local.portly", "RunAtLoad": true,
                                        "ProgramArguments": [Bundle.main.executablePath ?? CommandLine.arguments[0]]]
            try? fm.createDirectory(atPath: (agentPlist as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            (plist as NSDictionary).write(toFile: agentPlist, atomically: true)
        }
        objectWillChange.send()
    }
    func askStop(_ items: [Server], group: String? = nil) {
        let targets = items.filter(\.canStop)
        guard let first = targets.first else { return }
        let force = group == nil && optionDown && first.container == nil
        let label = force ? L("Завершить принудительно", "Force quit") : L("Остановить", "Stop")
        let title: String
        var message: String
        if let g = group {
            title = L("Остановить все серверы «\(g)»?", "Stop all servers in “\(g)”?")
            message = targets.map { "\($0.port)  \($0.title)" }.joined(separator: "\n")
        } else {
            title = label + L(" «\(first.title)»?", " “\(first.title)”?")
            message = first.container != nil
                ? L("Контейнер будет остановлен командой docker stop.", "The container will be stopped with docker stop.")
                : force ? L("Процесс получит SIGKILL и завершится сразу, без сохранения данных.",
                            "The process gets SIGKILL and quits immediately, without saving anything.")
                : L("Процесс получит сигнал SIGTERM и сможет корректно завершиться.",
                    "The process gets SIGTERM and can shut down cleanly.")
            if first.job != nil {
                message += L(" Он запущен автозапуском и может подняться снова.", " It was started by a LaunchAgent and may come back.")
            }
        }
        pending = Pending(title: title, message: message, label: label, targets: targets, force: force)
        go(.confirm)
    }
    func applyStop() {
        guard let p = pending else { return }
        let docker = dockerBinary()
        DispatchQueue.global().async {
            for s in p.targets {
                if let c = s.containerName { if let d = docker { _ = run(d, ["stop", c], timeout: 20) } }
                else { Darwin.kill(s.pid, p.force ? SIGKILL : SIGTERM) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.onRefresh() }
        }
        home()
        notify(L("Остановлено", "Stopped") + " · \(p.targets.count)")
    }
}

// MARK: - Типографика и размеры

/// Шкала в духе нативных панелей macOS (Control Center, Wi-Fi): основной текст 13, подписи 11.
enum T {
    static let title = Font.system(size: 15, weight: .semibold)        // «Portly»
    static let pageTitle = Font.system(size: 14, weight: .semibold)    // заголовок вложенного экрана
    static let body = Font.system(size: 13)
    static let bodyStrong = Font.system(size: 13, weight: .semibold)
    static let small = Font.system(size: 12)
    static let caption = Font.system(size: 11)
    static let section = Font.system(size: 11, weight: .semibold)      // заголовки групп и разделов
    static let port = Font.system(size: 12, design: .monospaced)
    static let mono = Font.system(size: 12, design: .monospaced)
}

enum M {
    static let inset: CGFloat = 14       // поля панели слева и справа
    static let rowHeight: CGFloat = 42
    static let icon: CGFloat = 26        // кнопки-иконки
    static let radius: CGFloat = 7       // подсветка строк и кнопок
    static let panelRadius: CGFloat = 13 // углы панели: подсветка строк + отступ до края
    static let motion = Animation.easeOut(duration: 0.18)   // одна на смену экрана и высоту панели
}

// MARK: - Элементы

struct HoverStyle: ButtonStyle {
    var radius: CGFloat = M.radius
    var danger = false
    func makeBody(configuration: Configuration) -> some View {
        HoverBody(configuration: configuration, radius: radius, danger: danger)
    }
}

struct HoverBody: View {
    let configuration: ButtonStyle.Configuration
    let radius: CGFloat
    let danger: Bool
    @State private var hover = false
    var body: some View {
        configuration.label
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(fill))
            .onHover { hover = $0 }
    }
    var fill: Color {
        if configuration.isPressed { return P.press }
        if hover { return danger ? P.red.opacity(0.12) : P.fill }
        return .clear
    }
}

struct Rule: View {
    var body: some View { Rectangle().fill(P.line).frame(height: 1) }
}

/// Знак Portly: буква «P», у которой чаша — открытый порт, а точка внутри — живой сервер. Сетка 24×24.
struct PortMark: Shape {
    static let line: CGFloat = 2.3, dot: CGFloat = 2.1
    static func center(in r: CGRect) -> CGPoint { CGPoint(x: r.minX + r.width / 2, y: r.minY + r.width * 9.3 / 24) }
    func path(in r: CGRect) -> Path {
        let k = r.width / 24, c = Self.center(in: r), b = 5.75 * k
        var p = Path(ellipseIn: CGRect(x: c.x - b, y: c.y - b, width: 2 * b, height: 2 * b))
        p.move(to: CGPoint(x: c.x - b, y: c.y))
        p.addLine(to: CGPoint(x: c.x - b, y: r.minY + 20.5 * k))
        return p
    }

    /// Одноцветная версия для строки меню.
    static func menuBarImage(size: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: true) { r in
            guard let g = NSGraphicsContext.current?.cgContext else { return false }
            let k = r.width / 24, c = center(in: r), d = dot * k
            g.setLineWidth(line * k)
            g.setLineCap(.round)
            g.addPath(PortMark().path(in: r).cgPath)
            g.strokePath()
            g.fillEllipse(in: CGRect(x: c.x - d, y: c.y - d, width: 2 * d, height: 2 * d))
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "Portly"
        return img
    }
}

struct Logo: View {
    var size: CGFloat = 26
    var color: Color = P.text
    var dot: Color = P.green
    var body: some View {
        let k = size / 24
        ZStack {
            PortMark().stroke(color, style: StrokeStyle(lineWidth: PortMark.line * k, lineCap: .round))
            Circle().fill(dot).frame(width: 2 * PortMark.dot * k, height: 2 * PortMark.dot * k)
                .position(PortMark.center(in: CGRect(x: 0, y: 0, width: size, height: size)))
        }
        .frame(width: size, height: size)
    }
}

struct IconButton: View {
    let symbol: String
    let help: String
    var width: CGFloat = M.icon
    var height: CGFloat = M.icon
    var rotation: Double = 0
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .medium))
                .rotationEffect(.degrees(rotation))
                .frame(width: width, height: height)
        }
        .buttonStyle(HoverStyle(radius: 6))
        .foregroundColor(P.second)
        .help(help)
    }
}

struct CountBadge: View {
    let n: Int
    var body: some View {
        Text("\(n)")
            .font(.system(size: 10.5, weight: .medium)).monospacedDigit()
            .foregroundColor(P.second)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .frame(minWidth: 16)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(P.fill))
    }
}

struct StatusDot: View {
    let color: Color
    var body: some View { Circle().fill(color).frame(width: 7, height: 7) }
}

struct GroupLogo: View {
    let path: String?
    let group: String
    var size: CGFloat = 16
    var body: some View {
        if let p = path {
            Image(nsImage: NSWorkspace.shared.icon(forFile: p)).resizable().frame(width: size, height: size)
        } else {
            Image(systemName: group == L("Автозапуск", "Autostart") ? "clock.arrow.circlepath" : "server.rack")
                .font(.system(size: size * 0.55, weight: .medium))
                .foregroundColor(P.second)
                .frame(width: size, height: size)
                .background(RoundedRectangle(cornerRadius: size * 0.25, style: .continuous).fill(P.fill))
        }
    }
}

struct ServerRow: View {
    let s: Server
    var restore = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                StatusDot(color: s.tone).frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(s.title).font(T.body).lineLimit(1)
                    Text([s.service, fmtUptime(s.etime), fmtMem(s.memKB)].joined(separator: " · "))
                        .font(T.caption).monospacedDigit().foregroundColor(P.second).lineLimit(1)
                }
                Spacer(minLength: 6)
                Text(verbatim: "\(s.port)").font(T.port).foregroundColor(P.second)
                Image(systemName: restore ? "eye" : "chevron.right")
                    .font(.system(size: restore ? 11 : 9, weight: .semibold))
                    .foregroundColor(P.muted)
            }
            .padding(.horizontal, 8)
            .frame(height: M.rowHeight)
        }
        .buttonStyle(HoverStyle())
        .help(restore ? L("Вернуть в список", "Show in the list again") : s.kindTitle + " · " + s.title)
    }
}

/// Строка с системным переключателем.
struct ToggleRow: View {
    let symbol: String
    let title: String
    let on: Bool
    let action: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 12.5)).frame(width: 16).foregroundColor(P.second)
            Text(title).font(T.body)
            Spacer(minLength: 6)
            Toggle(title, isOn: Binding(get: { on }, set: { _ in action() }))
                .labelsHidden().toggleStyle(.switch).controlSize(.mini)
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 30)
    }
}

/// Строка-действие: иконка, текст и, при необходимости, что-то справа.
struct ActionRow<Trailing: View>: View {
    let symbol: String
    let title: String
    var danger = false
    let action: () -> Void
    @ViewBuilder var trailing: Trailing
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 12.5)).frame(width: 16)
                    .foregroundColor(danger ? P.red : P.second)
                Text(title).font(T.body).foregroundColor(danger ? P.red : P.text)
                Spacer(minLength: 6)
                trailing
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 30)
        }
        .buttonStyle(HoverStyle(danger: danger))
    }
}

extension ActionRow where Trailing == EmptyView {
    init(symbol: String, title: String, danger: Bool = false, action: @escaping () -> Void) {
        self.init(symbol: symbol, title: title, danger: danger, action: action) { EmptyView() }
    }
}

struct SubHeader<Trailing: View>: View {
    @EnvironmentObject var st: Store
    let title: String
    @ViewBuilder var trailing: Trailing
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                IconButton(symbol: "chevron.left", help: L("Назад", "Back")) { st.goBack() }
                Text(title).font(T.pageTitle).lineLimit(1)
                Spacer(minLength: 4)
                trailing
            }
            .padding(.leading, 8).padding(.trailing, 10)
            .frame(height: 44)
            Rule()
        }
    }
}

extension SubHeader where Trailing == EmptyView {
    init(title: String) { self.init(title: title) { EmptyView() } }
}

struct EmptyState: View {
    let symbol: String?
    let title: String
    var subtitle: String?
    var body: some View {
        VStack(spacing: 8) {
            if let s = symbol {
                Image(systemName: s).font(.system(size: 24)).foregroundColor(P.muted)
            } else {
                Logo(size: 28, color: P.muted, dot: P.muted)
            }
            Text(title).font(T.bodyStrong)
            if let sub = subtitle { Text(sub).font(T.small).foregroundColor(P.second).multilineTextAlignment(.center) }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32).padding(.horizontal, M.inset)
    }
}

/// Прокрутка, которая по высоте подстраивается под содержимое (но не выше maxHeight).
struct FitScroll<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView { content }
            .frame(maxHeight: maxHeight)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Отступы содержимого вложенных экранов.
struct PageBody<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(.horizontal, 6).padding(.vertical, 8)
    }
}

struct PageRule: View {
    var body: some View { Rule().padding(.horizontal, 8).padding(.vertical, 6) }
}

// MARK: - Экраны

struct ListPage: View {
    @EnvironmentObject var st: Store
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                HStack(spacing: 10) {
                    Logo()
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Portly").font(T.title)
                        Text(st.visible.isEmpty ? L("Нет серверов", "No servers") : plural(st.visible.count) + " · " + fmtMem(st.totalMem))
                            .font(T.caption).monospacedDigit().foregroundColor(P.second)
                    }
                }
                Spacer()
                IconButton(symbol: "arrow.clockwise", help: L("Обновить список", "Refresh"), rotation: st.spin) { st.refreshTapped() }
                IconButton(symbol: "gearshape", help: L("Настройки", "Settings")) { st.go(.settings) }
            }
            .padding(.leading, M.inset).padding(.trailing, 9)
            .frame(height: 54)

            if st.visible.isEmpty {
                EmptyState(symbol: nil, title: L("Всё тихо", "All quiet"),
                           subtitle: L("Запущенные серверы появятся здесь", "Running servers will show up here"))
            } else {
                FitScroll(maxHeight: st.maxHeight) {
                    VStack(spacing: 0) {
                        ForEach(st.groups, id: \.self) { GroupSection(group: $0) }
                    }
                }
            }

            VStack(spacing: 0) {
                Rule()
                HStack(spacing: 4) {
                    Button { st.go(.hidden) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "eye.slash").font(.system(size: 11.5))
                            Text(L("Скрытые", "Hidden"))
                            if !st.hidden.isEmpty { CountBadge(n: st.hidden.count) }
                        }
                        .padding(.horizontal, 8).frame(height: 26)
                    }
                    .buttonStyle(HoverStyle(radius: 6))
                    Spacer()
                    Button { NSApp.terminate(nil) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "power").font(.system(size: 11.5))
                            Text(L("Выйти", "Quit"))
                            Text("⌘Q").foregroundColor(P.muted)
                        }
                        .padding(.horizontal, 8).frame(height: 26)
                    }
                    .buttonStyle(HoverStyle(radius: 6))
                    .help(L("Выйти из Portly", "Quit Portly"))
                }
                .font(T.small)
                .foregroundColor(P.second)
                .padding(.horizontal, 6).padding(.vertical, 5)
            }
        }
    }
}

struct GroupSection: View {
    @EnvironmentObject var st: Store
    let group: String
    var body: some View {
        let items = st.visible.filter { $0.group == group }
        let open = !st.collapsed.contains(group)
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { st.toggleCollapse(group) } label: {
                    HStack(spacing: 6) {
                        GroupLogo(path: items.first?.groupAppPath, group: group)
                        Text(group).font(T.section).foregroundColor(P.second).lineLimit(1)
                        Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold))
                            .foregroundColor(P.muted).rotationEffect(.degrees(open ? 0 : -90))
                        if !open { CountBadge(n: items.count) }
                    }
                    .frame(height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer()
                IconButton(symbol: "ellipsis", help: L("Действия с группой «\(group)»", "Actions for “\(group)”"),
                           width: 24, height: 20) { st.go(.group(group)) }
            }
            .padding(.leading, 8).padding(.trailing, 2)
            if open {
                ForEach(items) { s in ServerRow(s: s) { st.go(.detail(s.id)) } }
            }
        }
        .padding(.horizontal, 6).padding(.bottom, 6)
    }
}

struct DetailPage: View {
    @EnvironmentObject var st: Store
    let id: String
    var body: some View {
        if let s = st.server(id) {
            content(s)
        } else {
            VStack(spacing: 0) {
                SubHeader(title: "")
                EmptyState(symbol: "checkmark.circle", title: L("Сервер больше не запущен", "This server is no longer running"))
            }
        }
    }

    func fact(_ label: String, _ value: String, dot: Color? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).foregroundColor(P.second)
            Spacer(minLength: 10)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let dot { StatusDot(color: dot) }
                Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
            }
            .frame(maxWidth: 220, alignment: .trailing)
        }
        .font(T.small)
        .padding(.vertical, 4)
    }

    func content(_ s: Server) -> some View {
        let address = (s.http ? "http://" : "") + "localhost:\(s.port)"
        let cpu = String(format: "%.1f", s.cpu).replacingOccurrences(of: ".", with: isRU ? "," : ".")
        return VStack(spacing: 0) {
            SubHeader(title: s.title)
            FitScroll(maxHeight: st.maxHeight) {
                PageBody {
                    VStack(spacing: 0) {
                        HStack(spacing: 6) {
                            Text(address).font(T.mono).lineLimit(1).textSelection(.enabled)
                            Spacer()
                            IconButton(symbol: "doc.on.doc", help: L("Скопировать адрес", "Copy address"), width: 24, height: 24) { st.copy(address) }
                        }
                        .padding(.leading, 10).padding(.trailing, 3).padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(P.fill))
                        .padding(.bottom, 6)

                        fact(L("Доступ", "Access"), s.kindTitle, dot: s.tone)
                        if s.exposed { fact(L("Адрес в сети", "Network address"), (st.lan ?? "*") + ":\(s.port)") }
                        fact(L("Запущен", "Started by"), s.launchedBy)
                        if let t = s.tunnel { fact(L("Туннель", "Tunnel"), t) }
                        if let i = s.image { fact(L("Образ", "Image"), i) }
                        if let c = s.cwd { fact(L("Папка", "Folder"), tilde(c)) }
                        fact(L("Процесс", "Process"), s.service + " · PID \(s.pid)")
                        fact(L("Ресурсы", "Resources"), fmtMem(s.memKB) + " · CPU \(cpu) %")
                        fact(L("Время работы", "Uptime"), fmtUptime(s.etime))
                    }
                    .padding(.horizontal, 8).padding(.top, 2)

                    PageRule()

                    if s.http {
                        ActionRow(symbol: "arrow.up.forward.square", title: L("Открыть в браузере", "Open in Browser")) { st.open("http://localhost:\(s.port)") }
                        if s.exposed, let ip = st.lan {
                            ActionRow(symbol: "network", title: L("Открыть по адресу в сети", "Open via Network Address")) { st.open("http://\(ip):\(s.port)") }
                        }
                    }
                    if let c = s.cwd {
                        ActionRow(symbol: "folder", title: L("Показать в Finder", "Show in Finder")) { st.reveal(c) }
                    }
                    ActionRow(symbol: "terminal", title: L("Скопировать команду", "Copy Command")) { st.copy(s.args) }
                    ActionRow(symbol: "eye.slash", title: L("Скрыть сервер", "Hide Server")) { st.hide([s]) }
                    if s.canStop {
                        PageRule()
                        ActionRow(symbol: "stop", title: s.container != nil ? L("Остановить контейнер", "Stop Container")
                                  : st.optionDown ? L("Завершить принудительно", "Force Quit") : L("Остановить сервер", "Stop Server"),
                                  danger: true) { st.askStop([s]) }
                    }
                }
            }
        }
    }
}

struct GroupPage: View {
    @EnvironmentObject var st: Store
    let group: String
    var body: some View {
        let items = st.visible.filter { $0.group == group }
        let stoppable = items.filter(\.canStop)
        VStack(spacing: 0) {
            SubHeader(title: group) { GroupLogo(path: items.first?.groupAppPath, group: group, size: 18).padding(.trailing, 4) }
            if items.isEmpty {
                EmptyState(symbol: "checkmark.circle", title: L("В группе больше нет серверов", "No servers left in this group"))
            } else {
                FitScroll(maxHeight: st.maxHeight) {
                    PageBody {
                        ForEach(items) { s in ServerRow(s: s) { st.go(.detail(s.id)) } }
                        PageRule()
                        ActionRow(symbol: "eye.slash", title: L("Скрыть группу", "Hide Group")) { st.hide(items) }
                        if !stoppable.isEmpty {
                            ActionRow(symbol: "stop", title: L("Остановить все", "Stop All") + " (\(stoppable.count))", danger: true) {
                                st.askStop(stoppable, group: group)
                            }
                        }
                    }
                }
            }
        }
    }
}

struct SettingsPage: View {
    @EnvironmentObject var st: Store
    var body: some View {
        VStack(spacing: 0) {
            SubHeader(title: L("Настройки", "Settings"))
            PageBody {
                ToggleRow(symbol: "power", title: L("Запускать при входе", "Launch at Login"), on: st.launchAtLogin) { st.toggleLogin() }
                ToggleRow(symbol: "server.rack", title: L("Показывать служебные порты", "Show Service Ports"), on: st.showAll) { st.toggleAll() }
                PageRule()
                Text(L("Цвета точек", "Dot colors"))
                    .font(T.section).foregroundColor(P.second)
                    .padding(.horizontal, 8).padding(.top, 2).padding(.bottom, 4)
                ForEach([(P.green, L("Только этот Mac", "This Mac only")),
                         (P.orange, L("Доступен из сети", "Reachable from network")),
                         (P.blue, L("Docker-контейнер", "Docker container"))], id: \.1) { item in
                    HStack(spacing: 8) {
                        StatusDot(color: item.0).frame(width: 16)
                        Text(item.1).font(T.small)
                    }
                    .padding(.horizontal, 8).frame(height: 24)
                }
            }
        }
    }
}

struct HiddenPage: View {
    @EnvironmentObject var st: Store
    var body: some View {
        VStack(spacing: 0) {
            SubHeader(title: L("Скрытые серверы", "Hidden Servers"))
            if st.hidden.isEmpty {
                EmptyState(symbol: "eye", title: L("Нет скрытых серверов", "No hidden servers"))
            } else {
                FitScroll(maxHeight: st.maxHeight) {
                    PageBody {
                        ForEach(st.hiddenServers) { s in ServerRow(s: s, restore: true) { st.unhide([s.hideKey]) } }
                        ForEach(st.hiddenIdle, id: \.self) { key in
                            ActionRow(symbol: "moon.zzz", title: hideKeyTitle(key), action: { st.unhide([key]) }) {
                                Text(L("не запущен · Показать", "not running · Show")).font(T.caption).foregroundColor(P.second)
                            }
                        }
                        PageRule()
                        ActionRow(symbol: "eye", title: L("Показать все", "Show All")) { st.unhide(Array(st.hidden)) }
                    }
                }
            }
        }
    }
}

struct ConfirmPage: View {
    @EnvironmentObject var st: Store
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(st.pending?.title ?? "").font(T.title).fixedSize(horizontal: false, vertical: true)
            Text(st.pending?.message ?? "").font(T.small).foregroundColor(P.second).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer()
                Button(L("Отмена", "Cancel")) { st.goBack() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button(st.pending?.label ?? "") { st.applyStop() }
                    .buttonStyle(.borderedProminent).tint(P.red)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 10)
        }
        .padding(M.inset + 2)
    }
}

struct ToastView: View {
    @EnvironmentObject var st: Store
    let toast: Toast
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark").font(.system(size: 10.5, weight: .bold)).foregroundColor(P.green)
            Text(toast.text).lineLimit(2)
            if let label = toast.actionLabel, let action = toast.action {
                Button(label) { st.toast = nil; action() }
                    .buttonStyle(.plain).foregroundColor(.accentColor).font(.system(size: 12, weight: .medium))
            }
        }
        .font(T.small)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(P.line))
        .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
    }
}

/// Высоты экранов, которые сейчас в панели: при переходе их два — старый и новый.
struct PageHeights: PreferenceKey {
    struct Item: Equatable { let page: Page; let height: CGFloat }
    static var defaultValue: [Item] = []
    static func reduce(value: inout [Item], nextValue: () -> [Item]) { value += nextValue() }
}

/// Передаёт каждое промежуточное значение анимируемой высоты: окно растёт на той же кривой, что и содержимое.
struct HeightFollower: ViewModifier, Animatable {
    var height: CGFloat
    let onChange: (CGFloat) -> Void
    var animatableData: CGFloat {
        get { height }
        set { height = newValue }
    }
    func body(content: Content) -> some View { content.onChange(of: height) { onChange($0) } }
}

struct RootView: View {
    @EnvironmentObject var st: Store
    var onHeight: (CGFloat) -> Void = { _ in }
    @State private var heights: [PageHeights.Item] = []
    @State private var height: CGFloat = 0
    var body: some View {
        let current = st.page
        ZStack(alignment: .top) {
            page.fixedSize(horizontal: false, vertical: true)
                .background(GeometryReader { g in
                    Color.clear.preference(key: PageHeights.self, value: [.init(page: current, height: g.size.height)])
                })
                .transition(.opacity)
        }
        .animation(M.motion, value: st.visible.map(\.id))
        .frame(width: P.width)
        .frame(maxHeight: .infinity, alignment: .top)
        .overlay(alignment: .bottom) {
            if let t = st.toast {
                ToastView(toast: t).padding(.bottom, 44).transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .onPreferenceChange(PageHeights.self) { heights = $0; follow() }
        .onChange(of: st.page) { _ in follow() }
        .modifier(HeightFollower(height: height, onChange: onHeight))
        .foregroundColor(P.text)
        .font(T.body)
    }

    func follow() {
        guard let h = heights.last(where: { $0.page == st.page })?.height, h != height else { return }
        withAnimation(height == 0 ? nil : M.motion) { height = h }
    }

    @ViewBuilder var page: some View {
        switch st.page {
        case .list: ListPage()
        case .settings: SettingsPage()
        case .hidden: HiddenPage()
        case .detail(let id): DetailPage(id: id)
        case .group(let g): GroupPage(group: g)
        case .confirm: ConfirmPage()
        }
    }
}

// MARK: - Приложение

/// Панель под значком в строке меню, как у Wi-Fi и Пункта управления: без стрелки, на системном материале.
/// Принимает клавиатуру, не отбирая активность у текущего приложения.
final class MenuPanel: NSPanel {
    let host: NSHostingView<AnyView>
    override var canBecomeKey: Bool { true }

    init(store: Store) {
        host = NSHostingView(rootView: AnyView(EmptyView()))
        super.init(contentRect: NSRect(x: 0, y: 0, width: P.width, height: 100),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        level = .popUpMenu
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        animationBehavior = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        allowsToolTipsWhenApplicationIsInactive = true

        let back = NSVisualEffectView()
        back.material = .popover
        back.state = .active
        back.maskImage = Self.mask
        contentView = back

        host.rootView = AnyView(RootView(onHeight: { [weak self] in self?.setHeight($0) })
            .clipShape(RoundedRectangle(cornerRadius: M.panelRadius))
            .environmentObject(store))
        host.sizingOptions = [.intrinsicContentSize]
        setContentSize(NSSize(width: P.width, height: host.fittingSize.height))
        host.sizingOptions = []   // дальше высотой управляет setHeight
        host.frame = back.bounds
        host.autoresizingMask = [.width, .height]
        back.addSubview(host)
    }

    static let mask: NSImage = {
        let r = M.panelRadius, side = r * 2 + 1
        let img = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        img.resizingMode = .stretch
        return img
    }()

    /// Верхний край остаётся на месте, меняется только нижний.
    func setHeight(_ h: CGFloat) {
        guard h > 0, h != frame.height else { return }
        setFrame(NSRect(x: frame.minX, y: frame.maxY - h, width: frame.width, height: h), display: true)
        invalidateShadow()
    }

    func show(under button: NSRect, on screen: NSRect) {
        let x = max(screen.minX + 8, min(button.minX, screen.maxX - frame.width - 8))
        setFrameTopLeftPoint(NSPoint(x: x, y: min(button.minY, screen.maxY) - 5))
        makeKeyAndOrderFront(nil)
    }

    func fadeOut(then done: @escaping () -> Void) {
        ignoresMouseEvents = true
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.15
            animator().alphaValue = 0
        }, completionHandler: { self.orderOut(nil); done() })
    }
}

final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var panel: MenuPanel?     // создаётся на время показа: его окно держит ~3 МБ графической памяти
    let store = Store()
    let queue = DispatchQueue(label: "portly.refresh")
    var refreshing = false
    var monitors: [Any] = []
    var bag: AnyCancellable?

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.image = PortMark.menuBarImage(size: 18)
        item.button?.imagePosition = .imageLeading
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.sendAction(on: .leftMouseDown)   // панель открывается по нажатию, как системные

        store.onRefresh = { [weak self] in self?.refresh() }
        store.onLeave = { [weak self] in self?.close() }
        bag = store.objectWillChange.sink { [weak self] _ in DispatchQueue.main.async { self?.updateButton() } }
        refresh()
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.refresh() }
        t.tolerance = 1.5
        RunLoop.main.add(t, forMode: .common)
        // Первая вёрстка SwiftUI в разы медленнее следующих: делаем её заранее, чтобы первое нажатие не подтормаживало
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            autoreleasepool { _ = MenuPanel(store: self.store) }
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        queue.async {
            let s = collect()
            // Сбор списка каждые 5 с порождает лишние страницы кучи — возвращаем их системе
            malloc_zone_pressure_relief(nil, 0)
            DispatchQueue.main.async {
                self.refreshing = false
                self.store.servers = s
            }
        }
    }

    func updateButton() {
        let v = store.visible
        item.button?.attributedTitle = NSAttributedString(
            string: v.isEmpty ? "" : " \(v.count)",
            attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)])
        item.button?.toolTip = v.isEmpty ? L("Portly: серверов нет", "Portly: no servers")
            : "Portly: \(plural(v.count)) · \(fmtMem(store.totalMem))"
    }

    @objc func toggle() {
        if panel != nil { close(); return }
        guard let button = item.button, let screen = button.window?.screen ?? NSScreen.main else { return }
        store.history = []
        store.page = .list
        store.toast = nil
        store.lan = lanIP()
        // Панель создаётся на время показа и освобождается при закрытии — в фоне память не тратится
        let p = MenuPanel(store: store)
        p.delegate = self
        panel = p
        p.show(under: buttonFrame, on: screen.visibleFrame)
        // после обработки нажатия кнопка сама снимает подсветку, поэтому включаем её следом
        DispatchQueue.main.async { if self.panel != nil { button.highlight(true) } }
        refresh()
        monitors = [
            NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] e in
                self?.handle(e) ?? e
            },
            NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
                self?.closeUnlessOnButton()
            },
        ].compactMap { $0 }
    }

    var buttonFrame: NSRect {
        guard let b = item.button, let w = b.window else { return .zero }
        return w.convertToScreen(b.convert(b.bounds, to: nil))
    }

    /// Нажатие на сам значок обработает toggle — иначе панель закрылась бы и тут же открылась снова.
    func closeUnlessOnButton() {
        if NSEvent.pressedMouseButtons & 1 != 0, buttonFrame.contains(NSEvent.mouseLocation) { return }
        close()
    }

    func windowDidResignKey(_ n: Notification) { closeUnlessOnButton() }

    func handle(_ e: NSEvent) -> NSEvent? {
        if e.type == .flagsChanged {
            let down = e.modifierFlags.contains(.option)
            if store.optionDown != down { store.optionDown = down }
            return e
        }
        if e.modifierFlags.contains(.command), let c = e.charactersIgnoringModifiers?.lowercased() {
            if c == "q" { NSApp.terminate(nil); return nil }
            if c == "r" { store.refreshTapped(); return nil }
        }
        switch e.keyCode {
        case 53:  // Esc
            if store.page == .list { close() } else { store.goBack() }
            return nil
        case 123: // ←
            if store.page != .list { store.goBack(); return nil }
            return e
        default:
            return e
        }
    }

    func close() {
        guard let p = panel else { return }
        panel = nil
        p.delegate = nil
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        item.button?.highlight(false)
        store.optionDown = false
        p.fadeOut {
            // Отпускаем вид и окно и через секунду отдаём освободившуюся память системе
            p.contentView = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { malloc_zone_pressure_relief(nil, 0) }
        }
    }
}

// MARK: - Демо-рендер (для README и проверки вёрстки без экрана)

func demoServers() -> [Server] {
    func demo(_ port: Int, _ title: String, _ args: String, _ name: String, _ group: String, _ app: String?,
              _ agent: String?, exposed: Bool = false, container: String? = nil, mb: Int, etime: String) -> Server {
        var s = Server(pid: Int32(70000 + port), port: port, addrs: [exposed ? "*" : "127.0.0.1"], exposed: exposed,
                       name: name, args: args, cwd: container == nil ? "/Users/demo/code/" + title : nil,
                       group: group, groupAppPath: app, agent: agent, chain: [name], memKB: mb * 1024,
                       cpu: Double(port % 7) + 0.2, etime: etime, container: container, isVirt: container != nil,
                       orphan: false, noise: false, job: nil, tunnel: nil)
        s.http = container == nil
        return s
    }
    let gpt = FileManager.default.fileExists(atPath: "/Applications/ChatGPT.app") ? "/Applications/ChatGPT.app" : nil
    let claude = FileManager.default.fileExists(atPath: "/Applications/Claude.app") ? "/Applications/Claude.app" : nil
    let docker = FileManager.default.fileExists(atPath: "/Applications/Docker.app") ? "/Applications/Docker.app" : nil
    return [
        demo(6006, "OPEN-CRM", "python3 -m http.server 6006", "http.server 6006", "ChatGPT", gpt, "Codex", mb: 3, etime: "28:10"),
        demo(5173, "portly-web", "node /Users/demo/code/portly-web/node_modules/.bin/vite", "vite", "ChatGPT", gpt, "Codex", mb: 86, etime: "12:40"),
        demo(3000, "dashboard", "node node_modules/.bin/next dev -H 0.0.0.0", "next dev", "Claude", claude, "Claude Code",
             exposed: true, mb: 214, etime: "01:24:05"),
        demo(8000, "api-gateway", "python3 -m uvicorn main:app --reload", "uvicorn", "Claude", claude, "Claude Code", mb: 96, etime: "47:02"),
        demo(5432, "postgres", "com.docker.backend", "postgres", "Docker Desktop", docker, nil,
             container: "postgres (postgres:16)", mb: 42, etime: "03:15:44"),
    ]
}

if let i = CommandLine.arguments.firstIndex(of: "--render"), i + 1 < CommandLine.arguments.count {
    let out = CommandLine.arguments[i + 1]
    let which = i + 2 < CommandLine.arguments.count ? CommandLine.arguments[i + 2] : "list"
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let st = Store()
    st.persist = false
    st.servers = demoServers()
    st.hidden = ["cmd:redis@6379", "cmd:docs@8080"]
    st.collapsed = []
    st.showAll = false
    st.lan = "192.168.1.15"
    switch which {
    case "detail": st.page = .detail(st.servers[2].id)
    case "settings": st.page = .settings
    case "group": st.page = .group("Claude")
    case "hidden": st.page = .hidden
    case "empty": st.servers = []
    default: break
    }
    let host = NSHostingView(rootView: RootView().background(Color(nsColor: .windowBackgroundColor)).environmentObject(st))
    let win = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: P.width, height: 600), styleMask: .borderless,
                       backing: .buffered, defer: false)
    win.contentView = host
    for _ in 0..<4 {
        host.layoutSubtreeIfNeeded()
        win.setContentSize(host.fittingSize)
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
    }
    let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: rep)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
    print("\(out): \(Int(host.bounds.width))×\(Int(host.bounds.height))")
    exit(0)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
