import AppKit

// MARK: - Route model

/// 一条静态路由：目的网段 via 网关
struct RouteEntry: Hashable {
    let dest: String      // "192.168.2.0/24"
    let gateway: String   // "192.168.4.180"

    static let routePath = "/sbin/route"

    var addCommand: String    { "route -n add -net \(dest) \(gateway)" }
    var deleteCommand: String { "route -n delete -net \(dest) \(gateway)" }
    var title: String         { "\(dest) via \(gateway)" }

    var addArgs: [String]    { ["-n", "add", "-net", dest, gateway] }
    var deleteArgs: [String] { ["-n", "delete", "-net", dest, gateway] }
}

/// 默认模板（首次启动写入配置文件；亦即 M0 的 ric-lan 组）
enum RouteGroup {
    static let ricLan: [RouteEntry] = [
        RouteEntry(dest: "192.168.2.0/24",   gateway: "192.168.4.180"),
        RouteEntry(dest: "192.168.100.0/24", gateway: "192.168.4.180"),
    ]
}

// MARK: - YAML config (M2)

/// 受限 YAML 子集解析器，schema 固定为：
///
///   组名:
///     - dest: 192.168.2.0/24
///       via: 192.168.4.180        # via 与 gateway 互为别名
///
/// 支持：`#` 行内注释、空行、值的引号。不支持多行/锚点等高级语法——够用且零依赖。
struct RouteConfig {
    struct Group {
        let name: String
        let routes: [RouteEntry]
    }

    static let configRelativePath = ".config/route-switch/routes.yaml"

    /// 配置文件路径；可用 ROUTE_SWITCH_CONFIG 覆盖（便于测试 / 多套配置）
    static func configURL() -> URL {
        if let override = ProcessInfo.processInfo.environment["ROUTE_SWITCH_CONFIG"],
           !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(configRelativePath)
    }

    static var template: String {
        let lines = RouteGroup.ricLan.map {
            "  - dest: \($0.dest)\n    via: \($0.gateway)"
        }
        return """
        # RouteSwitch 路由配置
        # 第一层 = 组（每个组是一个菜单项）；第二层 = 组内 route 列表（以组为单位 add / delete）
        # 字段：dest = CIDR 网段（如 192.168.2.0/24）；via（或 gateway）= 网关 IP
        # 保存后菜单自动生效；未配置 sudo 免密时，增删会弹系统授权框

        ric-lan:
        \(lines.joined(separator: "\n"))
        """
    }

    /// 首次启动时写入默认模板（仅 GUI 调用）
    static func ensureExists() {
        let url = configURL()
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? template.write(to: url, atomically: true, encoding: .utf8)
    }

    struct LoadResult {
        let groups: [Group]      // 解析失败时为空
        let errors: [String]     // 带行号的错误列表
        var ok: Bool { errors.isEmpty }
    }

    /// 从磁盘加载并解析
    static func load() -> LoadResult {
        let url = configURL()
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return LoadResult(groups: [], errors: ["配置文件不存在: \(url.path)"])
        }
        return parse(text: text)
    }

    // MARK: Parsing

    static func parse(text: String) -> LoadResult {
        var groups: [Group] = []
        var errors: [String] = []

        var currentName: String?
        var currentRoutes: [RouteEntry] = []
        var currentGroupLine = 0
        var pendingFields: [String: String]?
        var pendingLine = 0

        func finishPendingEntry() {
            guard let fields = pendingFields else { return }
            pendingFields = nil
            for key in fields.keys where !["dest", "via", "gateway"].contains(key) {
                errors.append("L\(pendingLine): 未知字段 '\(key)'")
            }
            guard let dest = fields["dest"] else {
                errors.append("L\(pendingLine): route 缺少 dest")
                return
            }
            guard let gateway = fields["via"] ?? fields["gateway"] else {
                errors.append("L\(pendingLine): route 缺少 via / gateway")
                return
            }
            guard isValidCIDR(dest) else {
                errors.append("L\(pendingLine): dest 不是合法 CIDR 网段: '\(dest)'")
                return
            }
            guard isValidIP(gateway) else {
                errors.append("L\(pendingLine): via 不是合法 IPv4: '\(gateway)'")
                return
            }
            currentRoutes.append(RouteEntry(dest: dest, gateway: gateway))
        }

        func finishGroup() {
            guard let name = currentName else { return }
            if currentRoutes.isEmpty {
                errors.append("L\(currentGroupLine): 组 '\(name)' 没有任何 route")
            }
            groups.append(Group(name: name, routes: currentRoutes))
            currentName = nil
            currentRoutes = []
        }

        let lines = text.components(separatedBy: .newlines)
        for (index, rawLine) in lines.enumerated() {
            let lineno = index + 1
            var line = rawLine
            if let hash = line.firstIndex(of: "#") {
                line = String(line[..<hash])
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if rawLine.first == "\t" {
                errors.append("L\(lineno): 不支持 Tab 缩进，请使用空格")
                continue
            }
            let indent = line.prefix(while: { $0 == " " }).count

            if trimmed.hasPrefix("- ") || trimmed == "-" {
                // 列表项：开始新的一条 route
                if currentName == nil {
                    errors.append("L\(lineno): 列表项出现在任何组定义之前")
                    continue
                }
                finishPendingEntry()
                let rest = trimmed == "-" ? ""
                    : String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                pendingLine = lineno
                if rest.isEmpty {
                    pendingFields = [:]
                } else if let (k, v) = splitKeyValue(rest) {
                    pendingFields = [k: v]
                } else {
                    pendingFields = nil
                    errors.append("L\(lineno): 无法解析 '\(trimmed)'")
                }
            } else if indent == 0 && trimmed.hasSuffix(":") {
                // 顶层键 = 组名
                finishPendingEntry()
                finishGroup()
                var name = String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces)
                name = unquote(name)
                if name.isEmpty {
                    errors.append("L\(lineno): 组名为空")
                    continue
                }
                if groups.contains(where: { $0.name == name }) || currentName == name {
                    errors.append("L\(lineno): 组名重复 '\(name)'")
                }
                currentName = name
                currentGroupLine = lineno
            } else if indent == 0 {
                finishPendingEntry()
                finishGroup()
                errors.append("L\(lineno): 顶层键必须写成 '组名:'（后跟 route 列表）")
            } else {
                // 组内字段行：k: v，归属当前正在构建的 route
                guard currentName != nil else {
                    errors.append("L\(lineno): 游离的键值行 '\(trimmed)'")
                    continue
                }
                guard pendingFields != nil else {
                    errors.append("L\(lineno): 字段行之前缺少 '- ' 列表项")
                    continue
                }
                guard let (k, v) = splitKeyValue(trimmed) else {
                    errors.append("L\(lineno): 无法解析 '\(trimmed)'")
                    continue
                }
                pendingFields?[k] = v
            }
        }
        finishPendingEntry()
        finishGroup()

        if groups.isEmpty && errors.isEmpty {
            errors.append("配置为空（模板可参考 RouteSwitch 内置示例）")
        }
        return LoadResult(groups: groups, errors: errors)
    }

    private static func splitKeyValue(_ s: String) -> (String, String)? {
        guard let colon = s.firstIndex(of: ":") else { return nil }
        let key = s[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        let value = unquote(s[s.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        guard !key.isEmpty else { return nil }
        return (key, value)
    }

    private static func unquote(_ s: String) -> String {
        guard s.count >= 2 else { return s }
        let first = s.first!, last = s.last!
        if (first == "\"" && last == "\"") || (first == "'" && last == "'") {
            return String(s.dropFirst().dropLast())
        }
        return s
    }

    private static func isValidIP(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".")
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { Int($0).map { (0...255).contains($0) } == true }
    }

    private static func isValidCIDR(_ cidr: String) -> Bool {
        let halves = cidr.split(separator: "/")
        guard halves.count == 2, let prefix = Int(halves[1]), (0...32).contains(prefix) else {
            return false
        }
        return isValidIP(String(halves[0]))
    }
}

// MARK: - Shell helpers

struct ShellResult {
    let exit: Int32
    let stdout: String
    let stderr: String
    var succeeded: Bool { exit == 0 }
}

@discardableResult
func runCommand(_ launchPath: String, _ args: [String]) -> ShellResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: launchPath)
    process.arguments = args
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe
    do {
        try process.run()
    } catch {
        return ShellResult(exit: -1, stdout: "", stderr: String(describing: error))
    }
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return ShellResult(
        exit: process.terminationStatus,
        stdout: String(data: outData, encoding: .utf8) ?? "",
        stderr: String(data: errData, encoding: .utf8) ?? ""
    )
}

/// 通过 osascript 的 "with administrator privileges" 以 root 执行 shell 脚本
/// （会弹出系统授权对话框，无需 sudo / 常驻守护进程）
enum AdminShell {
    static func run(_ script: String) -> ShellResult {
        let escaped = script
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = "do shell script \"\(escaped)\" with administrator privileges"
        return runCommand("/usr/bin/osascript", ["-e", appleScript])
    }

    /// 用户在授权框点了"取消"（AppleScript err -128）
    static func isUserCancelled(_ r: ShellResult) -> Bool {
        r.stderr.contains("(-128)")
    }
}

// MARK: - Privileged route execution

/// 提权执行 route 命令的统一入口（应用不管理系统授权配置）：
/// 1. 首选 `sudo -n`（无授权框；前提是系统侧已由用户/管理员配好 sudo NOPASSWD）
/// 2. sudo 需要密码时自动回退 osascript "with administrator privileges"（弹一次授权框）
enum RouteExec {
    struct Outcome {
        let error: String?
        let userCancelled: Bool   // osascript 兜底时用户取消授权 → 静默返回
    }

    /// route 的幂等类错误（并发下别人已加/已删），不算失败，交给事后核验
    static func isBenignRouteError(_ err: String) -> Bool {
        let e = err.lowercased()
        return e.contains("file exists") || e.contains("no such process") || e.contains("not in table")
    }

    private static func isPasswordError(_ err: String) -> Bool {
        err.localizedCaseInsensitiveContains("password")
            || err.localizedCaseInsensitiveContains("a terminal is required")
    }

    private static func trimmed(_ r: ShellResult) -> String {
        r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func sudoRoute(_ args: [String]) -> ShellResult {
        runCommand("/usr/bin/sudo", ["-n", "--", RouteEntry.routePath] + args)
    }

    /// 删除：逐条尽力执行（幂等错误容忍），不做回滚
    static func deleteViaSudo(entries: [RouteEntry]) -> (ok: Bool, needsPassword: Bool, stderr: String) {
        var needsPassword = false
        var errors: [String] = []
        for entry in entries {
            let r = sudoRoute(entry.deleteArgs)
            guard !r.succeeded else { continue }
            let err = trimmed(r)
            if isPasswordError(err) {
                needsPassword = true
            } else if !isBenignRouteError(err) {
                errors.append("\(entry.title): \(err)")
            }
        }
        return (errors.isEmpty && !needsPassword, needsPassword, errors.joined(separator: "\n"))
    }

    /// 添加（事务式）：逐条执行，任一条真实失败即中止并撤销本次操作中已加成功的条目。
    /// 注意 `route add` 的成败信号在 stderr 而非退出码：对已存在路由它也返回 0，
    /// 只在 stderr 打 "File exists"（成功时的 "add net ..." banner 走 stdout）。判定：
    /// - stderr 为空且 exit 0 → 本次真实新增：记入 added（失败时会被撤销）
    /// - stderr 为幂等错误（File exists 等）→ 已存在：不记入、不回滚，继续下一条
    /// - 其余 → 真实失败：中止，回滚 added
    static func addViaSudo(entries: [RouteEntry]) -> (ok: Bool, needsPassword: Bool, added: [RouteEntry], stderr: String) {
        var added: [RouteEntry] = []
        var needsPassword = false
        var errors: [String] = []
        for entry in entries {
            let r = sudoRoute(entry.addArgs)
            let err = trimmed(r)
            if isPasswordError(err) {
                needsPassword = true   // 本条未执行，停止 sudo 路径，交给回退（先回滚已加项）
                break
            }
            if err.isEmpty {
                if r.succeeded {
                    added.append(entry)   // 真实新增
                    continue
                }
                errors.append("\(entry.title): route 异常退出 (exit \(r.exit))，无错误输出")
                break
            }
            if isBenignRouteError(err) {
                continue   // 幂等错误（如 File exists）→ 视为已存在，不记入、不回滚，继续
            }
            errors.append("\(entry.title): \(err)")   // 真实失败，中止并回滚
            break
        }

        let failed = !errors.isEmpty || needsPassword
        var stderr = errors.joined(separator: "\n")
        if failed && !added.isEmpty {
            // 无论失败原因（真实错误或需要密码），本次已加成功的条目一律回退
            let rollbackErr = rollback(added)
            if !rollbackErr.isEmpty {
                stderr = stderr.isEmpty ? rollbackErr : "\(stderr)\n\(rollbackErr)"
            }
        }
        return (errors.isEmpty && !needsPassword, needsPassword, added, stderr)
    }

    /// 尽力撤销本次已加的条目（逆序删除）；幂等删除错误容忍，其余错误汇总返回
    private static func rollback(_ added: [RouteEntry]) -> String {
        var errs: [String] = []
        for entry in added.reversed() {
            let r = sudoRoute(entry.deleteArgs)
            guard !r.succeeded else { continue }
            let err = trimmed(r)
            if !isBenignRouteError(err) {
                errs.append("回滚失败 \(entry.title): \(err)")
            }
        }
        return errs.joined(separator: "\n")
    }

    /// 生成 osascript 兜底用的事务式添加脚本（一次授权完成 添加+失败回滚）。
    /// 与 addViaSudo 同一套 stderr 内容判定（成功 banner 走 stdout，故 2>&1 >/dev/null 只收 stderr）：
    /// - stderr 为空 → 本次真实新增：置位（失败时才会被撤销）
    /// - 含 file exists 等幂等字样 → 已存在：不置位、不回滚、继续（即使退出码为 0）
    /// - 其余 → 真实失败：撤销本次此前已加项，stderr 报错并退出 1
    /// dest/gateway 已通过 IPv4/CIDR 校验，可安全内插进 shell。
    static func transactionalAddScript(entries: [RouteEntry]) -> String {
        var parts: [String] = []
        for (i, entry) in entries.enumerated() {
            let flag = "RS_ADDED_\(i)"
            let add = "\(RouteEntry.routePath) -n add -net \(entry.dest) \(entry.gateway)"
            // 失败时先撤销本次此前已加成功的条目，再把错误打到 stderr 并以 1 退出
            let rollback = (0..<i).map { j in
                "[ \"$RS_ADDED_\(j)\" = 1 ] && \(RouteEntry.routePath) -n delete -net \(entries[j].dest) \(entries[j].gateway) >/dev/null 2>&1"
            }.joined(separator: "; ")
            let failBlock = "{ echo '\(entry.title) 添加失败' >&2; printf '%s\\n' \"$out\" >&2; "
                + rollback + (i > 0 ? "; " : "") + "exit 1; }"
            let branch = "if [ -z \"$out\" ]; then \(flag)=1; "
                + "else case \"$(printf '%s' \"$out\" | tr 'A-Z' 'a-z')\" in "
                + "*\"file exists\"*|*\"no such process\"*|*\"not in table\"*) ;; "
                + "*) \(failBlock) ;; esac; fi"
            parts.append("out=$( \(add) 2>&1 >/dev/null ); \(branch)")
        }
        let initFlags = entries.indices.map { "RS_ADDED_\($0)=0" }.joined(separator: "; ")
        return parts.isEmpty ? "true" : initFlags + "; " + parts.joined(separator: "; ")
    }

    static func run(entries: [RouteEntry], deleting: Bool) -> Outcome {
        if deleting {
            let sudo = deleteViaSudo(entries: entries)
            if sudo.ok { return Outcome(error: nil, userCancelled: false) }
            if sudo.needsPassword {
                // 回退：osascript 授权框，一次授权执行全部删除（尽力而为，事后核验兜底）
                let script = entries.map { "\($0.deleteCommand) || true" }
                    .joined(separator: " && ")
                return runFallback(script)
            }
            return Outcome(error: sudo.stderr.isEmpty ? "sudo 执行失败" : sudo.stderr, userCancelled: false)
        }

        let sudo = addViaSudo(entries: entries)
        if sudo.ok { return Outcome(error: nil, userCancelled: false) }

        if sudo.needsPassword {
            // 回退：osascript 授权框，一次授权内完成事务式添加（失败自动撤销本次已加项）
            return runFallback(transactionalAddScript(entries: entries))
        }
        return Outcome(error: sudo.stderr.isEmpty ? "sudo 执行失败" : sudo.stderr, userCancelled: false)
    }

    private static func runFallback(_ script: String) -> Outcome {
        let r = AdminShell.run(script)
        if r.succeeded { return Outcome(error: nil, userCancelled: false) }
        if AdminShell.isUserCancelled(r) { return Outcome(error: nil, userCancelled: true) }
        return Outcome(error: trimmed(r), userCancelled: false)
    }
}

// MARK: - Auto start (LaunchAgent)

/// 开机自启：通过 ~/Library/LaunchAgents 下的 LaunchAgent plist 实现。
/// check 状态 = plist 是否存在；开启时写入指向当前 .app 的 plist 并 launchctl load。
enum AutoStart {
    static let label = "local.dev.route-switch"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    /// 返回 nil 表示成功，否则为错误信息
    static func setEnabled(_ enabled: Bool) -> String? {
        let fm = FileManager.default
        if enabled {
            // 用当前进程真实可执行路径：.app 内启动 → .../Contents/MacOS/RouteSwitch；
            // 裸二进制（swift run）→ 二进制的实际路径，避免拼出不存在的路径
            let execPath = Bundle.main.executablePath ?? CommandLine.arguments[0]
            let dict: [String: Any] = [
                "Label": label,
                "ProgramArguments": [execPath],
                "RunAtLoad": true,
                "KeepAlive": false,
                "ProcessType": "Interactive",
            ]
            do {
                try fm.createDirectory(at: plistURL.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                let data = try PropertyListSerialization.data(fromPropertyList: dict,
                                                              format: .xml, options: 0)
                try data.write(to: plistURL)
            } catch {
                return String(describing: error)
            }
            // 先 unload 再 load，保证以最新 plist 内容加载（unload 失败可忽略）
            _ = runCommand("/bin/launchctl", ["unload", plistURL.path])
            let r = runCommand("/bin/launchctl", ["load", plistURL.path])
            guard r.succeeded else {
                let msg = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return msg.isEmpty ? "launchctl load 失败 (exit \(r.exit))" : msg
            }
            return nil
        } else {
            _ = runCommand("/bin/launchctl", ["unload", plistURL.path])
            if fm.fileExists(atPath: plistURL.path) {
                do {
                    try fm.removeItem(at: plistURL)
                } catch {
                    return String(describing: error)
                }
            }
            return nil
        }
    }
}

// MARK: - Route table

/// 解析 `netstat -rn -f inet` 的路由表。
/// 兼容两种目的地写法：CIDR（"192.168.2.0/24"）与 macOS 的 classful 截断写法
/// （"192.168.2" 即 192.168.2.0/24，按省略的八位组位数推断掩码）。
struct RouteTable {
    private let rows: Set<String>   // "network/prefix|gateway"

    private init(rows: Set<String>) { self.rows = rows }

    static func current() -> RouteTable {
        let result = runCommand("/usr/sbin/netstat", ["-rn", "-f", "inet"])
        var rows = Set<String>()
        for line in result.stdout.split(separator: "\n") {
            let cols = line
                .split(whereSeparator: { $0 == " " || $0 == "\t" })
                .filter { !$0.isEmpty }
            guard cols.count >= 2 else { continue }
            guard let normalized = normalize(destination: String(cols[0])) else { continue }
            rows.insert("\(normalized)|\(cols[1])")
        }
        return RouteTable(rows: rows)
    }

    func contains(_ entry: RouteEntry) -> Bool {
        guard let normalized = RouteTable.normalize(destination: entry.dest) else { return false }
        return rows.contains("\(normalized)|\(entry.gateway)")
    }

    /// 将目的地写法归一化为 "a.b.c.d/prefix"
    static func normalize(destination: String) -> String? {
        var ip = destination
        var prefix: Int?
        if let slash = destination.firstIndex(of: "/") {
            ip = String(destination[..<slash])
            prefix = Int(destination[destination.index(after: slash)...])
        }
        let parts = ip.split(separator: ".").map(String.init)
        guard !parts.isEmpty, parts.count <= 4, parts.allSatisfy({ Int($0).map { (0...255).contains($0) } == true }) else {
            return nil   // "default"、"link#4" 等非 IPv4 字面量
        }
        // 省略的尾部八位组补 .0；掩码按省略位数推断（/8 /16 /24），全写则默认 /32
        let padded = parts + Array(repeating: "0", count: 4 - parts.count)
        let inferredPrefix = 8 * parts.count
        let finalPrefix = prefix ?? (parts.count == 4 ? 32 : inferredPrefix)
        guard (0...32).contains(finalPrefix) else { return nil }
        return "\(padded.joined(separator: "."))/\(finalPrefix)"
    }
}

// MARK: - Group action plan

/// 组级点击的三态语义（菜单与 CLI --exec toggle 共用）：
/// - 全部存在        → 删除全部（正常 disable）
/// - 部分存在（◐）   → 仅删除已存在的（逃生门：网络环境变化导致"补齐"必败时，
///                     仍可把残留路由收敛回干净的 off 态）
/// - 一条都不存在    → 添加全部（正常 enable）
func planGroupAction(group: RouteConfig.Group, table: RouteTable) -> (deleting: Bool, targets: [RouteEntry]) {
    let existing = group.routes.filter { table.contains($0) }
    if existing.count == group.routes.count {
        return (true, group.routes)
    } else if !existing.isEmpty {
        return (true, existing)
    } else {
        return (false, group.routes)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let autoStartItem = NSMenuItem(title: "Auto start", action: #selector(toggleAutoStart), keyEquivalent: "")

    private var groups: [RouteConfig.Group] = []      // 最近一次有效的配置
    private var configErrors: [String] = []
    private var busy = false
    private var busyItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 单实例护栏：登录自启 + 手动 open 时只保留一个图标
        if let bundleId = Bundle.main.bundleIdentifier {
            let mine = NSRunningApplication.current.processIdentifier
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
            where app.processIdentifier != mine {
                NSApp.terminate(nil)
                return
            }
        }

        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "network", accessibilityDescription: "Route Switch")
            image?.isTemplate = true
            if let image = image {
                button.image = image
            } else {
                button.title = "RC"
            }
        }

        RouteConfig.ensureExists()

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        rebuildMenu(menu)
    }

    // MARK: Menu build / refresh

    /// 菜单弹出前：重读配置 + 刷新所有 check 状态
    func menuNeedsUpdate(_ menu: NSMenu) {
        reloadConfig()
        rebuildMenu(menu)
    }

    private func reloadConfig() {
        let result = RouteConfig.load()
        if result.ok {
            groups = result.groups
            configErrors = []
        } else {
            configErrors = result.errors     // 保留上次有效 groups，菜单内提示
            NSLog("RouteSwitch: 配置解析失败: %@", result.errors.joined(separator: "; "))
        }
    }

    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let table = RouteTable.current()

        for group in groups {
            let existingCount = group.routes.filter { table.contains($0) }.count
            let isOn = existingCount == group.routes.count
            let isPartial = existingCount > 0 && !isOn
            let item = NSMenuItem(title: isPartial ? "\(group.name)  ◐" : group.name,
                                  action: #selector(toggleGroup(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = group.name
            item.state = isOn ? .on : .off
            if !busy {
                item.toolTip = groupTooltip(group, table: table)
            }
            menu.addItem(item)
        }

        if !configErrors.isEmpty {
            let warn = NSMenuItem(title: "⚠ routes.yaml 有 \(configErrors.count) 处错误",
                                  action: nil, keyEquivalent: "")
            warn.toolTip = configErrors.prefix(10).joined(separator: "\n")
            menu.addItem(warn)
        }

        menu.addItem(.separator())
        autoStartItem.state = AutoStart.isEnabled ? .on : .off
        autoStartItem.toolTip = "Launch at login\n\(AutoStart.plistURL.path)"
        menu.addItem(autoStartItem)
        let quitItem = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        applyBusyState()
    }

    private func groupTooltip(_ group: RouteConfig.Group, table: RouteTable) -> String {
        let lines = group.routes.map { "\(table.contains($0) ? "✓" : "✗") \($0.title)" }
        let existing = group.routes.filter { table.contains($0) }.count
        let hint: String
        if existing == group.routes.count {
            hint = "点击：删除全部 \(existing) 条"
        } else if existing > 0 {
            hint = "部分存在（\(existing)/\(group.routes.count)）——点击：清退已存在的 \(existing) 条"
        } else {
            hint = "点击：添加全部 \(group.routes.count) 条"
        }
        return (lines + ["", hint]).joined(separator: "\n")
    }

    private func applyBusyState() {
        for item in statusItem.menu?.items ?? [] where item.action == #selector(toggleGroup(_:)) {
            item.isEnabled = !busy
        }
        autoStartItem.isEnabled = !busy
    }

    private func setBusy(_ busy: Bool, on item: NSMenuItem?) {
        self.busy = busy
        self.busyItem = item
        if let item = item {
            let base = (item.representedObject as? String) ?? item.title
            item.title = busy ? "\(base) …" : base
        }
        applyBusyState()
    }

    // MARK: Actions

    /// 点击组菜单项：三态语义见 planGroupAction（全有→删全部；部分→清退现存；全无→加全部）
    @objc private func toggleGroup(_ sender: NSMenuItem) {
        guard !busy else { return }
        guard let name = sender.representedObject as? String,
              let group = groups.first(where: { $0.name == name }) else { return }

        let table = RouteTable.current()
        let plan = planGroupAction(group: group, table: table)
        let deleting = plan.deleting
        let targets = plan.targets
        guard !targets.isEmpty else {
            rebuildMenu(statusItem.menu!)
            return
        }

        setBusy(true, on: sender)
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = RouteExec.run(entries: targets, deleting: deleting)
            DispatchQueue.main.async {
                defer { self.setBusy(false, on: sender) }
                if outcome.userCancelled { return }
                if let error = outcome.error {
                    self.showAlert("\(name) 操作失败", error)
                    return
                }
                // 事后核验：删除后应全部不存在；添加后应全部存在
                let after = RouteTable.current()
                let mismatched = deleting
                    ? group.routes.filter { after.contains($0) }
                    : targets.filter { !after.contains($0) }
                if !mismatched.isEmpty {
                    let verb = deleting ? "未被删除" : "未生效"
                    self.showAlert("部分路由\(verb)",
                                   mismatched.map(\.title).joined(separator: "\n"))
                }
            }
        }
    }

    /// 点击 Auto start：切换开机自启（LaunchAgent plist 的写删 + load/unload）
    @objc private func toggleAutoStart() {
        guard !busy else { return }
        let enable = !AutoStart.isEnabled

        setBusy(true, on: autoStartItem)
        DispatchQueue.global(qos: .userInitiated).async {
            let error = AutoStart.setEnabled(enable)
            DispatchQueue.main.async {
                defer { self.setBusy(false, on: self.autoStartItem) }
                if let error = error {
                    self.showAlert("Auto start 操作失败", error)
                    return
                }
                if AutoStart.isEnabled != enable {
                    self.showAlert("部分状态未生效",
                                   enable ? "LaunchAgent 未写入" : "LaunchAgent 未被移除")
                }
            }
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: Alert

    private func showAlert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text.isEmpty ? "（无错误输出）" : text
        alert.alertStyle = .warning
        alert.runModal()
    }
}

// MARK: - Entry point

func printGroups(_ groups: [RouteConfig.Group], table: RouteTable) {
    for group in groups {
        let existing = group.routes.filter { table.contains($0) }.count
        print("[\(group.name)] \(existing)/\(group.routes.count)")
        for entry in group.routes {
            print("  \(table.contains(entry) ? "✓" : "✗") \(entry.title)")
        }
    }
}

func cliFail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write("error: \(message)\n".data(using: .utf8)!)
    exit(code)
}

let arguments = CommandLine.arguments

// —— 调试 / 管理 CLI（均不启动菜单栏）——

if arguments.contains("--print-state") {
    let config = RouteConfig.load()
    guard config.ok else { cliFail(config.errors.joined(separator: "\n")) }
    printGroups(config.groups, table: RouteTable.current())
    exit(0)
}

if let idx = arguments.firstIndex(of: "--check"), arguments.count >= idx + 3 {
    let entry = RouteEntry(dest: arguments[idx + 1], gateway: arguments[idx + 2])
    print(RouteTable.current().contains(entry) ? "✓" : "✗")
    exit(0)
}

// `RouteSwitch --debug-add-script <组名>` —— 打印 osascript 兜底用的事务式添加脚本（调试）
if let idx = arguments.firstIndex(of: "--debug-add-script"), arguments.count >= idx + 2 {
    let group = RouteConfig.load().groups.first(where: { $0.name == arguments[idx + 1] })
    guard let group = group else { cliFail("配置中不存在组 '\(arguments[idx + 1])'") }
    print(RouteExec.transactionalAddScript(entries: group.routes))
    exit(0)
}

if arguments.contains("--config-path") {
    print(RouteConfig.configURL().path)
    exit(0)
}

if arguments.contains("--config-check") {
    let url = RouteConfig.configURL()
    let config = RouteConfig.load()
    if config.ok {
        let count = config.groups.reduce(0) { $0 + $1.routes.count }
        print("✓ \(url.path)：\(config.groups.count) 组 / \(count) 条 route")
        exit(0)
    }
    print("✗ \(url.path)")
    for error in config.errors { print("  \(error)") }
    exit(1)
}

if arguments.contains("--autostart-status") {
    print(AutoStart.isEnabled ? "✓ on" : "✗ off")
    exit(0)
}

if let idx = arguments.firstIndex(of: "--autostart"), arguments.count >= idx + 2 {
    let enable = arguments[idx + 1] == "on"
    if let error = AutoStart.setEnabled(enable) { cliFail(error) }
    print("autostart \(enable ? "enabled ✓" : "disabled ✗")")
    exit(0)
}

// `RouteSwitch --exec <组名> apply|remove|toggle` —— 走与菜单完全相同的提权执行链
//   apply = 收敛到 on（补齐缺失）；remove = 收敛到 off（清退现存）；
//   toggle = 与菜单点击完全一致的三态语义（见 planGroupAction）
if let idx = arguments.firstIndex(of: "--exec"), arguments.count >= idx + 3,
   ["apply", "remove", "toggle"].contains(arguments[idx + 2]) {
    let group = RouteConfig.load().groups.first(where: { $0.name == arguments[idx + 1] })
    guard let group = group else { cliFail("配置中不存在组 '\(arguments[idx + 1])'") }
    let table = RouteTable.current()
    let plan: (deleting: Bool, targets: [RouteEntry])
    switch arguments[idx + 2] {
    case "apply":
        plan = (false, group.routes.filter { !table.contains($0) })
    case "remove":
        plan = (true, group.routes.filter { table.contains($0) })
    default:
        plan = planGroupAction(group: group, table: table)
    }
    let (deleting, targets) = plan
    guard !targets.isEmpty else {
        print("nothing to do")
        exit(0)
    }
    let outcome = RouteExec.run(entries: targets, deleting: deleting)
    if let error = outcome.error { cliFail(error) }
    if outcome.userCancelled { print("cancelled (授权被取消)"); exit(2) }
    printGroups([group], table: RouteTable.current())
    exit(0)
}

// —— GUI ——

let app = NSApplication.shared
let delegate = AppDelegate()   // 全局持有，防止被释放
app.delegate = delegate
app.setActivationPolicy(.accessory)   // 无 Dock 图标、无主窗口，仅菜单栏常驻
app.run()
