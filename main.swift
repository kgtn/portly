// Portly — крошечная утилита для строки меню macOS.
// Показывает слушающие TCP-порты (dev-серверы, контейнеры), кто их запустил,
// на каком адресе они слушают, и позволяет их открыть/остановить.
// Сборка: ./build.sh install   |   Отладка: Portly --dump

import AppKit
import Darwin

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
    kb >= 1024 * 1024 ? String(format: "%.1f GB", Double(kb) / 1048576) : "\(kb / 1024) MB"
}

func fmtUptime(_ e: String) -> String {
    // ps etime: [[dd-]hh:]mm:ss
    var days = 0, rest = Substring(e)
    if let d = e.firstIndex(of: "-") { days = Int(e[..<d]) ?? 0; rest = e[e.index(after: d)...] }
    let parts = rest.split(separator: ":").compactMap { Int($0) }
    let (h, m) = parts.count == 3 ? (parts[0], parts[1]) : (0, parts.first ?? 0)
    if days > 0 { return L("\(days)д \(h)ч", "\(days)d \(h)h") }
    if h > 0 { return L("\(h)ч \(m)м", "\(h)h \(m)m") }
    return L("\(m)м", "\(m)m")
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

// MARK: - Оформление

let menuWidth: CGFloat = 340

/// Цветная точка-статус: зелёная — только локально, оранжевая — видно из сети, синяя — контейнер.
func dot(_ color: NSColor) -> NSImage {
    NSImage(size: NSSize(width: 8, height: 8), flipped: false) { r in
        color.setFill(); NSBezierPath(ovalIn: r.insetBy(dx: 0.5, dy: 0.5)).fill(); return true
    }
}

func statusColor(_ s: Server) -> NSColor {
    s.container != nil ? .systemBlue : (s.exposed ? .systemOrange : .systemGreen)
}

func truncate(_ s: String, _ n: Int) -> String { s.count > n ? String(s.prefix(n - 1)) + "…" : s }

/// Строка без подсветки: заголовок меню или группы (иконка · текст слева, приглушённый текст справа).
final class HeaderView: NSView {
    init(icon: NSImage?, title: String, detail: String, prominent: Bool) {
        let h: CGFloat = prominent ? 30 : 24
        super.init(frame: NSRect(x: 0, y: 0, width: menuWidth, height: h))
        autoresizingMask = [.width]
        var x: CGFloat = 14
        if let icon {
            let iv = NSImageView(frame: NSRect(x: x, y: (h - 16) / 2 - (prominent ? 0 : 1), width: 16, height: 16))
            iv.image = icon
            addSubview(iv)
            x += 22
        }
        let l = NSTextField(labelWithString: title)
        l.font = prominent ? .systemFont(ofSize: 13, weight: .semibold) : .systemFont(ofSize: 11, weight: .semibold)
        l.textColor = prominent ? .labelColor : .secondaryLabelColor
        l.sizeToFit()
        l.frame.origin = NSPoint(x: x, y: (h - l.frame.height) / 2 - (prominent ? 0 : 1))
        addSubview(l)
        let r = NSTextField(labelWithString: detail)
        r.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        r.textColor = .tertiaryLabelColor
        r.alignment = .right
        r.sizeToFit()
        r.frame.origin = NSPoint(x: menuWidth - r.frame.width - 14, y: (h - r.frame.height) / 2 - (prominent ? 0 : 1))
        r.autoresizingMask = [.minXMargin]
        addSubview(r)
    }
    required init?(coder: NSCoder) { nil }
}

func plural(_ n: Int) -> String {
    if !isRU { return n == 1 ? "1 server" : "\(n) servers" }
    let m10 = n % 10, m100 = n % 100
    if m10 == 1 && m100 != 11 { return "\(n) сервер" }
    if (2...4).contains(m10) && !(12...14).contains(m100) { return "\(n) сервера" }
    return "\(n) серверов"
}

// MARK: - Приложение

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    let queue = DispatchQueue(label: "portly.refresh")
    var servers: [Server] = []
    var refreshing = false
    var showAll = UserDefaults.standard.bool(forKey: "showAll")
    let agentPlist = NSHomeDirectory() + "/Library/LaunchAgents/local.portly.plist"

    func applicationDidFinishLaunching(_ n: Notification) {
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        let img = NSImage(systemSymbolName: "dot.radiowaves.left.and.right", accessibilityDescription: "Portly")?
            .withSymbolConfiguration(cfg)
        img?.isTemplate = true
        item.button?.image = img
        item.button?.imagePosition = .imageLeading
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        refresh()
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.refresh() }
        t.tolerance = 1.5
        RunLoop.main.add(t, forMode: .common)
    }

    var hidden = Set(UserDefaults.standard.stringArray(forKey: "hidden") ?? [])
    var visible: [Server] { servers.filter { (showAll || !$0.noise) && !hidden.contains($0.hideKey) } }

    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        queue.async {
            let s = collect()
            DispatchQueue.main.async {
                self.servers = s
                self.refreshing = false
                let v = self.visible
                self.item.button?.attributedTitle = NSAttributedString(
                    string: v.isEmpty ? "" : " \(v.count)",
                    attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)])
                self.item.button?.toolTip = v.isEmpty ? L("Portly: серверов нет", "Portly: no servers")
                    : "Portly: \(plural(v.count)) · \(fmtMem(v.reduce(0) { $0 + $1.memKB }))"
            }
        }
    }

    func headerItem(_ view: NSView) -> NSMenuItem {
        let i = NSMenuItem(); i.view = view; return i
    }

    // Меню строится только в момент открытия — в фоне память не тратится.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let v = visible
        let ip = lanIP()

        if v.isEmpty {
            menu.addItem(headerItem(HeaderView(icon: nil, title: L("Всё тихо", "All quiet"), detail: L("серверов нет", "no servers"), prominent: true)))
        } else {
            menu.addItem(headerItem(HeaderView(icon: nil, title: plural(v.count),
                                               detail: fmtMem(v.reduce(0) { $0 + $1.memKB }), prominent: true)))
        }

        var lastGroup: String?
        for s in v {
            if s.group != lastGroup {
                lastGroup = s.group
                let members = v.filter { $0.group == s.group }
                var icon: NSImage?
                if let p = s.groupAppPath { icon = NSWorkspace.shared.icon(forFile: p); icon?.size = NSSize(width: 16, height: 16) }
                menu.addItem(.separator())
                menu.addItem(headerItem(HeaderView(icon: icon, title: s.group,
                                                   detail: fmtMem(members.reduce(0) { $0 + $1.memKB }), prominent: false)))
            }
            menu.addItem(serverItem(s, lan: ip, groupSize: v.filter { $0.group == s.group }.count))
        }

        menu.addItem(.separator())
        let settings = NSMenuItem(title: L("Настройки", "Settings"), action: nil, keyEquivalent: "")
        let sm = NSMenu()
        let all = NSMenuItem(title: L("Показывать служебные порты", "Show Service Ports"), action: #selector(toggleAll), keyEquivalent: "")
        all.state = showAll ? .on : .off
        all.target = self
        sm.addItem(all)
        let login = NSMenuItem(title: L("Запускать при входе", "Launch at Login"), action: #selector(toggleLogin), keyEquivalent: "")
        login.state = FileManager.default.fileExists(atPath: agentPlist) ? .on : .off
        login.target = self
        sm.addItem(login)
        if !hidden.isEmpty {
            let h = NSMenuItem(title: L("Скрытые", "Hidden") + " (\(hidden.count))", action: nil, keyEquivalent: "")
            let hm = NSMenu()
            for key in hidden.sorted() {
                let i = NSMenuItem(title: hideKeyTitle(key), action: #selector(unhide(_:)), keyEquivalent: "")
                i.target = self; i.representedObject = key; i.toolTip = L("Нажмите, чтобы снова показывать", "Click to show again")
                hm.addItem(i)
            }
            hm.addItem(.separator())
            let all = NSMenuItem(title: L("Показать все", "Show All"), action: #selector(unhideAll), keyEquivalent: "")
            all.target = self
            hm.addItem(all)
            h.submenu = hm
            sm.addItem(h)
        }
        sm.addItem(.separator())
        for (c, t) in [(NSColor.systemGreen, L("только этот Mac", "this Mac only")), (.systemOrange, L("доступен из сети", "reachable from network")),
                       (.systemBlue, L("Docker-контейнер", "Docker container"))] {
            let i = NSMenuItem(title: t, action: nil, keyEquivalent: ""); i.image = dot(c); i.isEnabled = false; sm.addItem(i)
        }
        settings.submenu = sm
        menu.addItem(settings)
        menu.addItem(NSMenuItem(title: L("Выйти из Portly", "Quit Portly"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        refresh()
    }

    func serverItem(_ s: Server, lan: String?, groupSize: Int) -> NSMenuItem {
        let mi = NSMenuItem()
        mi.image = dot(statusColor(s))

        let para = NSMutableParagraphStyle()
        para.tabStops = [NSTextTab(textAlignment: .right, location: menuWidth - 62)]
        let t = NSMutableAttributedString()
        t.append(NSAttributedString(string: "\(s.port)", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)]))
        let label = s.container.map { String($0.prefix { $0 != " " }) } ?? s.name
        t.append(NSAttributedString(string: "   " + truncate(label, 22), attributes: [.font: NSFont.menuFont(ofSize: 13)]))
        if let c = s.cwd, s.container == nil {
            t.append(NSAttributedString(string: "  " + truncate((c as NSString).lastPathComponent, 16), attributes: [
                .font: NSFont.menuFont(ofSize: 13), .foregroundColor: NSColor.secondaryLabelColor]))
        }
        t.append(NSAttributedString(string: "\t" + fmtMem(s.memKB), attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.tertiaryLabelColor]))
        t.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: t.length))
        mi.attributedTitle = t

        let sub = NSMenu()
        sub.autoenablesItems = false
        func info(_ text: String, tip: String? = nil) {
            let i = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            i.attributedTitle = NSAttributedString(string: text, attributes: [
                .font: NSFont.menuFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor])
            i.isEnabled = false; i.toolTip = tip
            sub.addItem(i)
        }
        @discardableResult
        func action(_ title: String, _ sel: Selector, _ obj: Any?) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            i.target = self; i.representedObject = obj; i.keyEquivalentModifierMask = []
            sub.addItem(i)
            return i
        }

        // детали
        let who = s.job.map { L("Автозапуск: ", "Autostart: ") + $0 }
            ?? [s.agent, s.group].compactMap { $0 }.joined(separator: L(" в ", " in ")) + (s.orphan ? L(" · осиротел", " · orphaned") : "")
        info(truncate(who, 48), tip: L("Цепочка: ", "Chain: ") + s.chain.prefix(8).joined(separator: " ← "))
        if let t = s.tunnel { info(truncate(L("Туннель: ", "Tunnel: ") + t, 48), tip: t) }
        if let c = s.container { info(c) }
        if let c = s.cwd { info(truncate(tilde(c), 44), tip: c) }
        info(["PID \(s.pid)", fmtUptime(s.etime), s.cpu >= 1 ? String(format: "CPU %.0f%%", s.cpu) : nil]
                .compactMap { $0 }.joined(separator: " · "))
        info(s.exposed ? L("Доступен из сети: ", "Reachable from network: ") + "\(lan ?? "*"):\(s.port)"
                       : L("Только локально: ", "Local only: ") + s.addrs.joined(separator: ", "))
        sub.addItem(.separator())

        // действия
        // «Открыть» — только если порт реально отвечает по HTTP
        let local = s.http ? "http://localhost:\(s.port)" : "localhost:\(s.port)"
        if s.http {
            action(L("Открыть в браузере", "Open in Browser"), #selector(openURL(_:)), local)
            if s.exposed, let ip = lan { action(L("Открыть по адресу в сети", "Open via Network Address"), #selector(openURL(_:)), "http://\(ip):\(s.port)") }
        }
        action(L("Скопировать адрес", "Copy Address"), #selector(copy(_:)), local)
        if let c = s.cwd { action(L("Показать в Finder", "Show in Finder"), #selector(reveal(_:)), c) }
        action(L("Скопировать команду", "Copy Command"), #selector(copy(_:)), s.args)
        action(L("Скрыть", "Hide"), #selector(hide(_:)), s.hideKey)
        sub.addItem(.separator())

        if let c = s.container {
            action(L("Остановить контейнер", "Stop Container"), #selector(stopContainer(_:)), String(c.prefix { $0 != " " }))
        } else if !s.isVirt {
            action(s.job != nil ? L("Остановить (автозапуск может поднять снова)", "Stop (autostart may restart it)") : L("Остановить", "Stop"),
                   #selector(term(_:)), NSNumber(value: s.pid))
            // зажмите ⌥ — пункт превратится в «Убить принудительно»
            let force = action(L("Убить принудительно", "Force Kill"), #selector(kill9(_:)), NSNumber(value: s.pid))
            force.isAlternate = true
            force.keyEquivalentModifierMask = [.option]
        }
        if groupSize > 1 {
            action(L("Остановить все из «\(s.group)» (\(groupSize))", "Stop All in “\(s.group)” (\(groupSize))"), #selector(stopGroup(_:)), s.group)
        }
        mi.submenu = sub
        return mi
    }

    @objc func openURL(_ i: NSMenuItem) { if let s = i.representedObject as? String, let u = URL(string: s) { NSWorkspace.shared.open(u) } }
    @objc func copy(_ i: NSMenuItem) {
        guard let s = i.representedObject as? String else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string)
    }
    @objc func reveal(_ i: NSMenuItem) { if let p = i.representedObject as? String { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: p) } }
    @objc func term(_ i: NSMenuItem) { signal(i, SIGTERM) }
    @objc func kill9(_ i: NSMenuItem) { signal(i, SIGKILL) }
    func signal(_ i: NSMenuItem, _ sig: Int32) {
        guard let n = i.representedObject as? NSNumber else { return }
        Darwin.kill(n.int32Value, sig)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { self.refresh() }
    }
    @objc func stopContainer(_ i: NSMenuItem) {
        guard let name = i.representedObject as? String, let d = dockerBinary() else { return }
        queue.async { _ = run(d, ["stop", name], timeout: 20); DispatchQueue.main.async { self.refresh() } }
    }
    @objc func stopGroup(_ i: NSMenuItem) {
        guard let g = i.representedObject as? String else { return }
        let targets = visible.filter { $0.group == g }
        let alert = NSAlert()
        alert.messageText = L("Остановить \(plural(targets.count)) из «\(g)»?", "Stop \(plural(targets.count)) in “\(g)”?")
        alert.informativeText = targets.map { "\($0.port)  \($0.container.map { String($0.prefix { $0 != " " }) } ?? $0.name)" }
            .joined(separator: "\n")
        alert.addButton(withTitle: L("Остановить", "Stop"))
        alert.addButton(withTitle: L("Отмена", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let d = dockerBinary()
        queue.async {
            for s in targets {
                if let c = s.container, let d = d { _ = run(d, ["stop", String(c.prefix { $0 != " " })], timeout: 20) }
                else if !s.isVirt { Darwin.kill(s.pid, SIGTERM) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { self.refresh() }
        }
    }
    func saveHidden() {
        UserDefaults.standard.set(Array(hidden), forKey: "hidden")
        refresh()
    }
    @objc func hide(_ i: NSMenuItem) { if let k = i.representedObject as? String { hidden.insert(k); saveHidden() } }
    @objc func unhide(_ i: NSMenuItem) { if let k = i.representedObject as? String { hidden.remove(k); saveHidden() } }
    @objc func unhideAll() { hidden.removeAll(); saveHidden() }
    @objc func toggleAll() {
        showAll.toggle(); UserDefaults.standard.set(showAll, forKey: "showAll"); refresh()
    }
    @objc func toggleLogin() {
        let fm = FileManager.default
        if fm.fileExists(atPath: agentPlist) { try? fm.removeItem(atPath: agentPlist); return }
        let plist: [String: Any] = ["Label": "local.portly", "RunAtLoad": true,
                                    "ProgramArguments": [Bundle.main.executablePath ?? CommandLine.arguments[0]]]
        try? fm.createDirectory(atPath: (agentPlist as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        (plist as NSDictionary).write(toFile: agentPlist, atomically: true)
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
