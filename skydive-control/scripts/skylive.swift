#!/usr/bin/swift
import Cocoa
import SQLite3

struct FeedbackError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

// The marker correlates a reply with one submission. It does not prove the answer is true.
enum TitleProtocol {
    static func suffix(_ marker: String) -> String {
        " Set visible task title exactly \"OK <result> \(marker)\" or if blocked \"NO <reason> \(marker)\". Fill placeholders briefly. No speech or annotation."
    }

    static func legacySuffix(_ marker: String) -> String {
        " Finish the current task with a visible, non-hidden task title exactly \"OK <result> \(marker)\". Replace <result> with the concise one-line answer or action outcome. If blocked use title \"NO <reason> \(marker)\". No speech or annotation."
    }

    static func wrap(_ text: String) -> String {
        text + suffix(String(UUID().uuidString.prefix(8)))
    }

    // Recover the marker for status/wait after a restart without a separate local log.
    static func marker(in request: String) -> String? {
        guard let range = request.range(of: "\"NO <reason> ", options: .backwards) else { return nil }
        let token = String(request[range.upperBound...].prefix(8))
        guard token.utf8.count == 8, token.allSatisfy({ "0123456789ABCDEF".contains($0) }) else { return nil }
        if request.hasSuffix(suffix(token)) || request.hasSuffix(legacySuffix(token)) { return token }
        // Also accept the original calculator trial's exact two-marker format.
        let trial = "Finish the current task with a visible, non-hidden task title exactly \"OK <number> \(token)\". Replace <number> with the displayed result in digits only, no commas. If blocked use title \"NO <reason> \(token)\". No annotation, speech or extra text."
        return request.hasSuffix(trial) ? token : nil
    }
}

struct Reply {
    let status: String
    let body: String?
    init(_ status: String, _ body: String? = nil) {
        self.status = status
        self.body = body
    }
    var incomplete: Bool { status == "missing" || status == "invalid" }
}

struct TaskRecord: Decodable {
    let id: Int64
    let source: String?
    let request: String?
    let submission_id: String?
    let created: Double
    let activated: Double?
    let deactivated: Double?
    let state: String
    let reason: String?
    let title: String?

    // Stored queue entries may gain an activation timestamp without a state change.
    var phase: String {
        let result = outcome(reply)
        if result != "pending" {
            return ["success", "ended_unverified"].contains(result) ? "completed" : result
        }
        if activated != nil || ["active", "running"].contains(state) { return "running" }
        if ["queued", "pending", "waiting"].contains(state) { return "queued" }
        return "accepted"
    }

    var reply: Reply {
        guard source == "typed", let request, let marker = TitleProtocol.marker(in: request) else {
            return Reply("status_only")
        }
        guard state == "done" else { return Reply("unavailable") }
        guard let title, !title.isEmpty else { return Reply("missing") }
        let suffix = " " + marker
        guard submission_id?.isEmpty == false, title.hasSuffix(suffix),
              title.hasPrefix("OK ") || title.hasPrefix("NO "),
              title.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            return Reply("invalid")
        }
        let body = String(title.dropFirst(3).dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty, !body.contains(marker),
              !["<result>", "<reason>", "<number>"].contains(body) else { return Reply("invalid") }
        if title.hasPrefix("NO ") { return Reply("blocked", body) }
        guard reason == nil || reason == "success" else { return Reply("conflict") }
        return Reply("ok", body)
    }

    // "done" also occurs for paused tasks and tasks with no declared outcome.
    func outcome(_ reply: Reply) -> String {
        switch (state, reason) {
        case ("paused", _), (_, "paused"): return "paused"
        case ("failed", _), (_, "failed"), (_, "error"): return "failed"
        case ("cancelled", _), (_, "cancelled"), ("canceled", _), (_, "canceled"): return "cancelled"
        case ("done", _):
            switch reply.status {
            case "ok": return "success"
            case "blocked": return "blocked"
            case "status_only" where reason == "success": return "success"
            default: return "ended_unverified"
            }
        default: return "pending"
        }
    }
}

final class TaskStore {
    private let db: OpaquePointer

    static func locate() throws -> URL {
        if let path = ProcessInfo.processInfo.environment["SKYDIVE_TASK_DB"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        let fm = FileManager.default
        let base = fm.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/com.openai.sky.dive/Tasks")
        let folders = try fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
        let files = folders.map { $0.appendingPathComponent("primary.sqlite3") }
            .filter { fm.fileExists(atPath: $0.path) }
        guard files.count == 1 else {
            throw FeedbackError("无法唯一确定 Skydive 任务库，可用 SKYDIVE_TASK_DB 指定文件。")
        }
        return files[0]
    }

    init() throws {
        let url = try Self.locate()
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let connection = handle else {
            sqlite3_close(handle)
            throw FeedbackError("无法只读打开 Skydive 任务库。")
        }
        db = connection
        sqlite3_busy_timeout(db, 200)
    }

    deinit { sqlite3_close(db) }

    private func query<T>(_ sql: String, _ id: Int64? = nil,
                          row: (OpaquePointer) throws -> T) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let stmt = statement else { throw FeedbackError("无法查询 tasks 表，请检查数据库版本。") }
        defer { sqlite3_finalize(stmt) }
        if let id { sqlite3_bind_int64(stmt, 1, id) }
        var result = [T]()
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: result.append(try row(stmt))
            case SQLITE_DONE: return result
            default: throw FeedbackError("读取任务库失败。")
            }
        }
    }

    func latestID() throws -> Int64 {
        try query("SELECT coalesce(max(id),0) FROM tasks") { sqlite3_column_int64($0, 0) }.first ?? 0
    }

    // Check only for contention on the shared desktop. Never pick a task by recency.
    func hasUnfinishedTasks() throws -> Bool {
        let sql = """
        SELECT EXISTS(SELECT 1 FROM tasks WHERE
            json_extract(CAST(record AS TEXT), '$.state') IN
            ('active','running','queued','pending','waiting'))
        """
        return try query(sql) { sqlite3_column_int($0, 0) != 0 }.first ?? true
    }

    private func records(_ sql: String, _ id: Int64) throws -> [TaskRecord] {
        try query(sql, id) { stmt in
            guard let blob = sqlite3_column_blob(stmt, 1) else { throw FeedbackError("任务记录为空。") }
            let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 1)))
            guard let task = try? JSONDecoder().decode(TaskRecord.self, from: data),
                  task.id == sqlite3_column_int64(stmt, 0) else {
                throw FeedbackError("无法识别任务记录格式。")
            }
            return task
        }
    }

    func lookup(_ id: Int64) throws -> TaskRecord? {
        try records("SELECT id,record FROM tasks WHERE id=?", id).first
    }

    // The panel routes text to the current session, not to an addressable ID.
    // Fail closed if the requested task isn't the only in-flight task.
    func relayTarget(_ id: Int64) throws -> TaskRecord {
        let sql = """
        SELECT id,record FROM tasks WHERE id=? OR
            json_extract(CAST(record AS TEXT), '$.state') IN
            ('active','running','queued','pending','waiting') LIMIT 2
        """
        let rows = try records(sql, id)
        guard rows.count == 1, let task = rows.first, task.id == id,
              task.source == "typed", task.submission_id?.isEmpty == false,
              task.phase == "running", task.deactivated == nil else {
            throw FeedbackError("无法确认指定 ID 是唯一正在执行的文字任务。")
        }
        return task
    }

    func match(after baseline: Int64, since: Double, text: String) throws -> TaskRecord? {
        let rows = try records("SELECT id,record FROM tasks WHERE id>? ORDER BY id LIMIT 101", baseline)
        let matches = rows.filter { $0.source == "typed" && $0.created >= since && $0.request == text }
        guard rows.count <= 100, matches.count <= 1 else {
            throw FeedbackError("新任务过多或有多条相同指令，无法确认归属。")
        }
        if let task = matches.first, task.submission_id?.isEmpty != false {
            throw FeedbackError("新任务缺少提交标识。")
        }
        return matches.first
    }
}

// Use a monotonic clock locally. Native timestamps give the boundaries within
// a task even when SQLite publishes multiple changes in one poll.
struct SubmissionTiming {
    let start: Double
    let sent: Double
    let sentWall: Double

    func fields(for task: TaskRecord? = nil) -> [String: Any] {
        let now = ProcessInfo.processInfo.systemUptime
        var values: [String: Any] = [
            "input_ms": ((sent - start) * 1000).rounded(),
            "elapsed_ms": ((now - start) * 1000).rounded()
        ]
        if let task {
            let observedWall = sentWall + (now - sent)
            if task.created >= sentWall, task.created <= observedWall {
                values["accept_ms"] = ((task.created - sentWall) * 1000).rounded()
            }
            if let end = task.deactivated, end >= task.created, end <= observedWall,
               task.outcome(task.reply) != "pending" {
                values["feedback_ms"] = ((observedWall - end) * 1000).rounded()
            }
        }
        return values
    }
}

func emit(_ event: String, task: TaskRecord? = nil, note: String? = nil,
          fields: [String: Any] = [:]) {
    var result: [String: Any] = ["event":event, "answer_ready":false]
    result.merge(fields) { original, _ in original }
    if let task {
        result["task_id"] = task.id
        result["state"] = task.state
        result["phase"] = task.phase
        if let start = task.activated {
            result["queue_ms"] = max(0, ((start - task.created) * 1000).rounded())
            if let end = task.deactivated {
                result["execution_ms"] = max(0, ((end - start) * 1000).rounded())
            }
        }
        result["reason"] = task.reason as Any? ?? NSNull()
        let reply = task.reply
        result["outcome"] = task.outcome(reply)
        result["reply_status"] = reply.status
        if let body = reply.body, reply.status == "ok", task.outcome(reply) == "success",
           task.state == "done", event != "timeout" {
            result["answer_ready"] = true
            result["result"] = body
        } else if reply.status == "blocked", let reason = reply.body {
            result["blocked_reason"] = reason
        }
    }
    if let note { result["message"] = note }
    if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) {
        FileHandle.standardOutput.write(data + Data([10]))
    }
}

func feedbackMessage(_ error: Error) -> String {
    (error as? FeedbackError)?.message ?? "无法读取本机 Skydive 任务库。"
}

// Keep each read transaction short so that WAL updates are visible between polls.
func observe(timeout: Double, firstEvent: String, delegated: Bool = false,
             timing: SubmissionTiming? = nil, lookup: () throws -> TaskRecord?) throws -> Int32 {
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    var previous: TaskRecord?
    var titleDeadline: Double?
    var emitted = false
    repeat {
        if let current = try lookup() {
            if let old = previous, old.id != current.id || old.submission_id != current.submission_id ||
                old.request != current.request || old.source != current.source {
                throw FeedbackError("任务标识变化，停止跟踪。")
            }
            let reply = current.reply
            let outcome = current.outcome(reply)
            // A completed state and its title may land in different SQLite commits.
            if reply.incomplete && outcome == "ended_unverified" && timeout > 0 {
                let now = ProcessInfo.processInfo.systemUptime
                let until = titleDeadline ?? min(now + 1.5, deadline)
                titleDeadline = until
                if now < until {
                    previous = current
                    Thread.sleep(forTimeInterval: min(0.05, until - now))
                    continue
                }
            }
            if delegated && outcome != "pending" {
                let ready = outcome == "success" && reply.status == "ok" && reply.body != nil
                emit(ready ? "completed" : "no_result", task: current, fields: timing?.fields(for: current) ?? [:])
                return ready ? 0 : (outcome == "ended_unverified" ? 3 : 4)
            }
            if previous?.state != current.state || previous?.phase != current.phase ||
                previous?.reason != current.reason ||
                previous?.title != current.title || titleDeadline != nil {
                emit(emitted ? "status" : firstEvent, task: current, fields: timing?.fields(for: current) ?? [:])
                emitted = true
            }
            previous = current
            if outcome != "pending" || timeout == 0 {
                return outcome == "ended_unverified" && reply.status != "status_only" ? 3 : 0
            }
        }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        if remaining <= 0 { break }
        Thread.sleep(forTimeInterval: min(0.05, remaining))
    } while true
    emit("timeout", task: previous, note: previous == nil ? "未匹配到新任务，请勿重发。" : "尚未结束，可按 ID 继续查询。",
         fields: timing?.fields(for: previous) ?? [:])
    return 3
}

// Exit 2: no Return sent. Exit 3: incomplete feedback. Exit 4: task blocked or stopped.
func fail(_ message: String, _ status: Int32 = 2) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(status)
}

// Each newline represents a dependent step of one user goal. Send one prompt and
// one return key, then validate a single title for the complete operation.
func combineSteps(_ input: String) -> String {
    let steps = input.split(whereSeparator: { $0.isNewline }).map {
        $0.trimmingCharacters(in: .whitespaces)
    }.filter { !$0.isEmpty }
    guard steps.count > 1 else { return steps.first ?? "" }
    let numbered = steps.enumerated().map { "（\($0.offset + 1)）\($0.element)" }
    return "按顺序完成以下同一任务，遇阻即停并说明卡在哪一步，全部完成后只回传一次最终结果。" + numbered.joined(separator: " ")
}

// Consecutive observations on the same field replace fixed handover delays.
// A conflicting draft or a focus change after typing is never retried.
enum EditorSample { case ready, waiting, unsafe }

func stableEditor(timeout: Double, sample: () -> EditorSample) -> Bool {
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    var count = 0
    repeat {
        switch sample() {
        case .unsafe: return false
        case .waiting: count = 0
        case .ready:
            count += 1
            if count == 3 { return true }
        }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        if remaining <= 0 { break }
        RunLoop.current.run(until: Date().addingTimeInterval(min(0.025, remaining)))
    } while ProcessInfo.processInfo.systemUptime < deadline
    return false
}

#if !SKYDIVE_TEST_INPUT
func get(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func children(_ element: AXUIElement, _ name: String = "AXChildren") -> [AXUIElement] {
    get(element, name) as? [AXUIElement] ?? []
}

func press(_ element: AXUIElement) -> Bool {
    AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
}

func waitFor<T>(_ seconds: Double, interval: Double = 0.08, _ lookup: () -> T?) -> T? {
    let deadline = ProcessInfo.processInfo.systemUptime + seconds
    repeat {
        if let value = lookup() { return value }
        Thread.sleep(forTimeInterval: interval)
    } while ProcessInfo.processInfo.systemUptime < deadline
    return nil
}

func launcherWindow(in root: AXUIElement) -> AXUIElement? {
    let windows = children(root, "AXWindows").filter { get($0, "AXTitle") as? String == "Skydive Launcher" }
    guard windows.count == 1, get(windows[0], "AXMinimized") as? Bool != true else { return nil }
    return windows[0]
}

// Activation is asynchronous. Only raise a launcher the user already opened.
func activate(_ instance: NSRunningApplication, root: AXUIElement, window: AXUIElement, retry: Bool) {
    if retry || get(root, "AXFrontmost") as? Bool != true {
        let requested = instance.activate(options: [])
        if retry || !requested {
            AXUIElementSetAttributeValue(root, "AXFrontmost" as CFString, kCFBooleanTrue)
        }
    }
    if get(window, "AXMain") as? Bool != true {
        AXUIElementSetAttributeValue(window, "AXMain" as CFString, kCFBooleanTrue)
    }
    if retry { AXUIElementPerformAction(window, kAXRaiseAction as CFString) }
}

func isEditor(_ node: AXUIElement) -> Bool {
    let role = get(node, "AXRole") as? String
    guard role == "AXTextArea" || role == "AXTextField" else { return false }
    return get(node, "AXDescription") as? String == "Instructions"
        || get(node, "AXPlaceholderValue") as? String == "Control computer"
}

func instructions(in window: AXUIElement, root: AXUIElement) -> [AXUIElement] {
    var queue = [window]
    // During a rebuild the focused control may be absent from AXChildren.
    // Never take a focused control from a different window.
    if let focused = get(root, "AXFocusedUIElement"),
       CFGetTypeID(focused) == AXUIElementGetTypeID() {
        let field = focused as! AXUIElement
        if let owner = get(field, "AXWindow"), CFEqual(owner, window), isEditor(field) {
            queue.append(field)
        }
    }
    var seen = Set<AXUIElement>()
    var matches = [AXUIElement]()
    while let node = queue.popLast() {
        guard seen.insert(node).inserted else { continue }
        if isEditor(node) {
            matches.append(node)
        } else {
            queue.append(contentsOf: children(node))
        }
    }
    return matches
}

func focused(_ field: AXUIElement, in root: AXUIElement) -> Bool {
    guard get(root, "AXFrontmost") as? Bool == true,
          let current = get(root, "AXFocusedUIElement") else { return false }
    return CFEqual(current, field) && get(field, "AXFocused") as? Bool == true
}

func verifyTypedText(_ text: String, field: AXUIElement, root: AXUIElement, relay: Bool) {
    let ready = stableEditor(timeout: 0.4) {
        guard focused(field, in: root), get(field, "AXEnabled") as? Bool != false,
              relay || get(field, "AXPlaceholderValue") as? String == "Control computer",
              get(field, "AXValue") as? String == text else { return .unsafe }
        return .ready
    }
    if !ready { fail("文字框未稳定、失焦或草稿已变化，未提交。请检查 Skydive 草稿。") }
}

// Setting AXValue changes the visible text without updating Skydive's draft.
// Return on such an empty draft can start voice. Use real, PID-scoped text events.
func typeText(_ text: String, pid: pid_t, field: AXUIElement, root: AXUIElement) {
    var expected = ""
    var rest = text[...]
    while !rest.isEmpty {
        var piece = ""
        while let c = rest.first, piece.utf16.count + String(c).utf16.count <= 24 {
            piece.append(rest.removeFirst())
        }
        guard !piece.isEmpty else { fail("字符过长，未提交。请检查草稿。") }
        guard focused(field, in: root), get(field, "AXValue") as? String == expected else {
            fail("输入框失焦或草稿有变化，未提交。")
        }
        let units = Array(piece.utf16)
        for down in [true, false] {
            guard let key = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else {
                fail("无法创建文字事件，未提交。")
            }
            key.flags = []
            key.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            key.postToPid(pid)
        }
        expected += piece
        guard waitFor(0.8, interval: 0.01, { get(field, "AXValue") as? String == expected ? true : nil }) != nil else {
            fail("文本校验失败，未提交。请检查输入法和 Skydive 草稿。")
        }
    }
}

func send(_ text: String, to field: AXUIElement, in root: AXUIElement,
          recheck: (() throws -> Void)? = nil) throws -> Double {
    var pid: pid_t = 0
    guard AXUIElementGetPid(root, &pid) == .success, pid > 0,
          let down = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: false)
    else { fail("无法创建定向回车事件。") }
    try recheck?()
    typeText(text, pid: pid, field: field, root: root)
    verifyTypedText(text, field: field, root: root, relay: recheck != nil)
    try recheck?()
    guard focused(field, in: root), get(field, "AXValue") as? String == text else {
        fail("提交前焦点或文字已改变，未发送。请检查 Skydive 草稿。")
    }
    let submittedAt = Date().timeIntervalSince1970
    for event in [down, up] {
        event.flags = []
        event.postToPid(pid)
    }
    return submittedAt
}

func prepareInput(relay: Bool = false) -> (AXUIElement, AXUIElement) {
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.sky.dive")
    guard apps.count == 1, let instance = apps.first, !instance.isHidden else {
        fail("请先手动打开或显示 Skydive 的文字输入面板，未提交。")
    }
    let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
    guard AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary) else {
        fail("缺少辅助功能权限，未提交。请在系统设置 → 隐私与安全性 → 辅助功能中允许系统提示的应用，然后重试。")
    }
    let root = AXUIElementCreateApplication(instance.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 1)
    var reason = "未找到文字框"
    // Only discovery may retry. Typing and Return are outside this loop.
    for retry in [false, true] {
        guard !instance.isHidden, let window = waitFor(0.5, { launcherWindow(in: root) }) else {
            fail("未找到唯一可见的 Skydive 面板，请确认已打开且未最小化。未提交。")
        }
        activate(instance, root: root, window: window, retry: retry)
        var candidate: AXUIElement?
        let ready = stableEditor(timeout: retry ? 1.8 : 0.8) {
            guard get(root, "AXFrontmost") as? Bool == true else {
                reason = "未能激活 Skydive，请将其切到前台"
                return .waiting
            }
            guard let current = launcherWindow(in: root) else {
                reason = "Skydive 面板不可用"
                return .waiting
            }
            let matches = instructions(in: current, root: root)
            if matches.count > 1 { fail("Skydive 面板中有多个可能的文字框，未提交。") }
            guard let field = matches.first else {
                reason = "Skydive 已在前台，但未加载可识别的指令框"
                return .waiting
            }
            guard let draft = get(field, "AXValue") as? String else {
                reason = "无法读取 Skydive 指令框内容"
                return .waiting
            }
            guard draft.isEmpty else { fail("Skydive 文字框已有草稿，已保留，未提交。") }
            // A verified in-progress task can use a different placeholder.
            guard relay || get(field, "AXPlaceholderValue") as? String == "Control computer" else {
                reason = "Skydive 尚未进入文字待命状态，请确认已退出语音且显示 Control computer"
                return .waiting
            }
            guard get(field, "AXEnabled") as? Bool != false else {
                reason = "Skydive 文字框已禁用"
                return .waiting
            }
            let changed = candidate != field
            if changed {
                candidate = field
                if !focused(field, in: root) {
                    if AXUIElementSetAttributeValue(field, "AXFocused" as CFString, kCFBooleanTrue) != .success {
                        _ = press(field)
                    }
                }
            }
            reason = "Skydive 文字框焦点不稳定"
            return !changed && focused(field, in: root) ? .ready : .waiting
        }
        if ready, let field = candidate { return (root, field) }
    }
    fail("自动重试后仍未就绪。\(reason)，未提交。")
}
#endif

// Callers carry the native task ID between invocations. Never infer a predecessor.
func canSubmit(in store: TaskStore, after dependency: Int64?) throws -> Bool {
    if let id = dependency {
        guard let prior = try store.lookup(id) else {
            emit("dependency_unverified", note: "未找到指定的前置任务，未提交。")
            return false
        }
        let reply = prior.reply
        let outcome = prior.outcome(reply)
        if outcome == "pending" {
            emit("busy", task: prior, note: "前置任务尚未结束，新任务未提交。")
            return false
        }
        guard outcome == "success", reply.status == "ok" else {
            emit("dependency_unverified", note: "指定的前置任务没有有效的成功回执，未提交。")
            return false
        }
    }
    guard try !store.hasUnfinishedTasks() else {
        emit("busy", note: "Skydive 仍有执行中或排队的任务，新任务未提交。")
        return false
    }
    return true
}

func lockSender() -> Int32 {
    let lock = open(CommandLine.arguments[0], O_RDONLY)
    guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { fail("发送器正忙或无法锁定程序。") }
    return lock
}

// Relay exactly one user utterance. No title protocol, task queue or Stop action.
func relay(_ text: String, to id: Int64) -> Int32 {
    let started = ProcessInfo.processInfo.systemUptime
    let lock = lockSender()
    defer { close(lock) }
    do {
        let store = try TaskStore()
        let target = try store.relayTarget(id)
        func recheck() throws {
            let current = try store.relayTarget(id)
            guard current.submission_id == target.submission_id, current.request == target.request else {
                throw FeedbackError("任务标识已变化。")
            }
        }
        #if SKYDIVE_TEST_INPUT
        try recheck()
        FileHandle.standardError.write(Data((text + "\n").utf8))
        #else
        let (root, field) = prepareInput(relay: true)
        _ = try send(text, to: field, in: root, recheck: recheck)
        #endif
        let elapsed = ((ProcessInfo.processInfo.systemUptime - started) * 1000).rounded()
        emit("relay_sent", note: "已向 Skydive 发出文字，执行情况请查原任务。",
             fields: ["target_task_id": id, "input_ms": elapsed])
        return 0
    } catch {
        emit("relay_not_sent", note: feedbackMessage(error) + " 未提交，请检查是否有残留草稿。",
             fields: ["target_task_id": id])
        return 2
    }
}

func checkOrSend(_ text: String?, timeout: Double, delegated: Bool = false,
                 after dependency: Int64? = nil) -> Int32 {
    let started = ProcessInfo.processInfo.systemUptime
    let lock = lockSender()
    defer { close(lock) }

    var store: TaskStore?
    var baseline: Int64 = 0
    do {
        let db = try TaskStore()
        baseline = try db.latestID()
        store = db
        if text != nil, try !canSubmit(in: db, after: dependency) { return 2 }
    } catch {
        if text == nil || delegated || store != nil || dependency != nil {
            fail(feedbackMessage(error) + " 未提交。")
        }
        emit("feedback_unavailable", note: feedbackMessage(error))
    }
    #if !SKYDIVE_TEST_INPUT
    let (root, field) = prepareInput()
    #endif
    guard let text else {
        emit("ready", note: "Skydive 文字框及只读任务库可用，未提交。")
        return 0
    }

    #if SKYDIVE_TEST_INPUT
    // Compiled only into the fixture runner. Simulate the text received by Skydive.
    FileHandle.standardError.write(Data((text + "\n").utf8))
    let submittedAt = Date().timeIntervalSince1970
    #else
    let submittedAt: Double
    do { submittedAt = try send(text, to: field, in: root) }
    catch { fail(feedbackMessage(error) + " 未提交。") }
    #endif
    let timing = delegated ? SubmissionTiming(start: started, sent: ProcessInfo.processInfo.systemUptime,
                                               sentWall: submittedAt) : nil
    if !delegated { emit("return_sent", note: "已发送回车，等待 Skydive 接收。") }
    guard let store else {
        #if !SKYDIVE_TEST_INPUT
        if waitFor(4, { get(field, "AXValue") as? String == "" ? true : nil }) != nil {
            emit("input_cleared", note: "文字框已清空，任务状态未知，勿重发。")
        }
        #endif
        return 3
    }
    do {
        var boundID: Int64?
        return try observe(timeout: timeout, firstEvent: "accepted", delegated: delegated, timing: timing) {
            if let id = boundID {
                guard let task = try store.lookup(id), task.request == text, task.source == "typed" else {
                    throw FeedbackError("任务记录已不可用或请求已改变。")
                }
                return task
            }
            let matched = try store.match(after: baseline, since: submittedAt, text: text)
            if let matched {
                // Once bound, follow this submission only. Allow the next instruction.
                boundID = matched.id
                flock(lock, LOCK_UN)
            }
            return matched
        }
    } catch {
        emit("unknown", note: feedbackMessage(error) + " 回车已发送，勿重发。", fields: timing?.fields() ?? [:])
        return 3
    }
}

func run() -> Int32 {
    let usage = "用法：skylive warmup | check | delegate [--after ID] [--timeout 秒] [指令] | relay ID [原话] | send [--status-only] [--after ID] [--timeout 秒] [单行指令] | status ID | wait ID [--timeout 秒]"
    var args = Array(CommandLine.arguments.dropFirst())
    guard !args.isEmpty else { fail(usage) }
    let action = args.removeFirst()
    if action == "--version" && args.isEmpty { print("skylive 4.6.0"); return 0 }
    let delegated = action == "delegate"
    if delegated && args.contains("--status-only") { fail("委派必须等待标题结果。") }
    let statusOnly = action == "send" && args.first == "--status-only"
    if statusOnly { args.removeFirst() }
    var timeout = delegated ? 90.0 : 30.0
    var dependency: Int64?
    if action == "send" || delegated || action == "wait" {
        let index = action == "wait" ? 1 : 0
        var hasTimeout = false
        while args.count > index, args[index].hasPrefix("--") {
            guard args.count > index + 1 else { fail(usage) }
            let value = args[index+1]
            switch args[index] {
            case "--after" where action != "wait" && dependency == nil:
                guard let id = Int64(value), id > 0 else { fail(usage) }
                dependency = id
            case "--timeout" where !hasTimeout:
                guard let seconds = Double(value), seconds.isFinite, seconds > 0, seconds <= 600 else { fail(usage) }
                timeout = seconds
                hasTimeout = true
            default: fail(usage)
            }
            args.removeSubrange(index...index+1)
        }
    }
    switch action {
    case "status", "wait":
        guard args.count == 1, let id = Int64(args[0]), id > 0 else { fail(usage) }
        do {
            let db = try TaskStore()
            return try observe(timeout: action == "status" ? 0 : timeout, firstEvent: "status") {
                guard let task = try db.lookup(id) else { throw FeedbackError("未找到指定任务。") }
                return task
            }
        } catch { fail(feedbackMessage(error)) }
    case "check", "warmup":
        guard args.isEmpty else { fail(usage) }
        return checkOrSend(nil, timeout: timeout)
    case "send", "delegate", "relay":
        var target: Int64?
        if action == "relay" {
            guard let first = args.first, let id = Int64(first), id > 0 else { fail(usage) }
            target = id
            args.removeFirst()
        }
        guard args.count <= 1 else { fail(usage) }
        let input: String
        if let value = args.first {
            input = value
        } else {
            guard isatty(STDIN_FILENO) == 0,
                  let value = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8)
            else { fail("请通过标准输入或参数提供 UTF-8 文字。") }
            input = value
        }
        let text: String
        if target != nil {
            // Strip only the here-document line ending. Preserve wording and spaces.
            text = args.isEmpty && input.last?.isNewline == true ? String(input.dropLast()) : input
        } else {
            text = delegated ? combineSteps(input) : input.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 8192,
              text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            fail("请输入一条非空单行指令，最多 8192 个 UTF-8 字节。")
        }
        if let target { return relay(text, to: target) }
        let prompt = statusOnly ? text : TitleProtocol.wrap(text)
        guard prompt.utf8.count <= 8192 else {
            fail("加上标题回传指令后超过 8192 字节，请缩短指令或指定 --status-only。")
        }
        return checkOrSend(prompt, timeout: timeout, delegated: delegated, after: dependency)
    default: fail(usage)
    }
}

exit(run())
