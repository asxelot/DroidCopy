import Foundation

public struct AdbError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }

    public static let notRespondingMessage = "The device isn’t responding."
    /// adb was still waiting for the device when its time ran out.
    public static let notResponding = AdbError(notRespondingMessage)
}

public struct RunResult: Sendable {
    public let output: String
    public let error: String
    public let status: Int32

    public var ok: Bool { status == 0 }

    /// The status of a command that was stopped because it took too long.
    public static let timedOutStatus: Int32 = -2
    public var timedOut: Bool { status == Self.timedOutStatus }

    /// The most useful single line to show a person when the command failed.
    public var message: String {
        let lines = (error + "\n" + output)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.last(where: { $0.lowercased().contains("error") || $0.lowercased().contains("fail") })
            ?? lines.last
            ?? "adb exited with status \(status)"
    }
}

/// Output collected from a pipe as it arrives.
private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var collected = Data()
    func append(_ d: Data) { lock.lock(); collected.append(d); lock.unlock() }
    var data: Data { lock.lock(); defer { lock.unlock() }; return collected }
}

/// Resumes a continuation once, whichever of "finished" and "timed out" comes first.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<RunResult, Never>?
    init(_ cont: CheckedContinuation<RunResult, Never>) { self.cont = cont }
    func resume(_ r: RunResult) {
        lock.lock()
        let c = cont
        cont = nil
        lock.unlock()
        c?.resume(returning: r)
    }
}

public final class Adb: @unchecked Sendable {
    public let path: String

    public init(path: String) { self.path = path }

    /// Apps launched from Finder don't get the shell PATH, so look in the usual places.
    /// `DROIDCOPY_ADB` in the environment overrides the search (used to test the "not installed" screen).
    public static func locate(environment: [String: String] = ProcessInfo.processInfo.environment) -> Adb? {
        if let forced = environment["DROIDCOPY_ADB"] {
            return FileManager.default.isExecutableFile(atPath: forced) ? Adb(path: forced) : nil
        }
        let candidates = [
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map(Adb.init(path:))
    }

    /// Runs adb to completion. `onStart` receives the process so callers can terminate it.
    /// With a `timeout`, a command still running after that many seconds is stopped and reported
    /// as `timedOut`, so a device that stops answering can't leave the app waiting forever. Only
    /// this adb client process is stopped; the adb server and the device are left alone.
    ///
    /// Nothing here blocks a thread while adb runs: output arrives through readability handlers
    /// and the end through the termination handler. (Blocking worker threads while waiting on
    /// other worker threads deadlocks once many commands run at once and the pool is used up.)
    ///
    /// While a copy to or from the device runs (`runCopy`), its timeout is at least `busyTimeout`.
    public func run(_ args: [String], timeout: TimeInterval? = nil,
                    onStart: (@Sendable (Process) -> Void)? = nil) async -> RunResult {
        var timeout = timeout
        if let t = timeout, args.count > 1, args[0] == "-s", isCopying(args[1]) {
            timeout = max(t, busyTimeout)
        }
        return await Self.execute(path, args, timeout: timeout, onStart: onStart)
    }

    // MARK: Copies

    private let copyingLock = NSLock()
    private var copying: [String: Int] = [:]

    /// Whether a push, pull or install to or from this device is running.
    public func isCopying(_ serial: String) -> Bool {
        copyingLock.lock(); defer { copyingLock.unlock() }
        return copying[serial, default: 0] > 0
    }

    /// Runs `adb -s serial <args>` for a push, pull or install, which sends a lot of data.
    ///
    /// Other commands to the same device wait behind such a copy whenever the device is slow to
    /// take it in: adb can't let them past it on the one connection (without the `delayed_ack`
    /// feature, which many devices lack). While an SD card catches up on writing, that's 20
    /// seconds and more, even for `echo`. So while one runs, the device counts as busy, and
    /// commands to it wait up to `busyTimeout` before it counts as not responding.
    public func runCopy(_ serial: String, _ args: [String],
                        onStart: (@Sendable (Process) -> Void)? = nil) async -> RunResult {
        countCopy(serial, 1)
        let r = await run(["-s", serial] + args, onStart: onStart)
        countCopy(serial, -1)
        return r
    }

    private func countCopy(_ serial: String, _ change: Int) {
        copyingLock.lock(); defer { copyingLock.unlock() }
        let n = copying[serial, default: 0] + change
        copying[serial] = n > 0 ? n : nil
    }

    /// Runs any program the way `run` runs adb.
    public static func execute(_ executable: String, _ args: [String], timeout: TimeInterval? = nil,
                               onStart: (@Sendable (Process) -> Void)? = nil) async -> RunResult {
        await withCheckedContinuation { cont in
            let once = ResumeOnce(cont)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: executable)
            p.arguments = args
            let out = Pipe(), err = Pipe()
            p.standardOutput = out
            p.standardError = err
            p.standardInput = FileHandle.nullDevice

            let outBox = DataBox(), errBox = DataBox()
            let group = DispatchGroup()
            for (pipe, box) in [(out, outBox), (err, errBox)] {
                group.enter()
                pipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty {
                        handle.readabilityHandler = nil
                        group.leave()
                    } else {
                        box.append(data)
                    }
                }
            }
            group.enter()
            p.terminationHandler = { _ in group.leave() }

            do { try p.run() } catch {
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                once.resume(RunResult(output: "", error: error.localizedDescription, status: -1))
                return
            }
            onStart?(p)
            if let timeout {
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    guard p.isRunning else { return }
                    p.terminate()
                    // Don't wait for its output to close: something it started may hold it open.
                    once.resume(RunResult(output: "", error: AdbError.notRespondingMessage,
                                          status: RunResult.timedOutStatus))
                }
            }
            group.notify(queue: .global(qos: .userInitiated)) {
                once.resume(RunResult(
                    output: String(decoding: outBox.data, as: UTF8.self),
                    error: String(decoding: errBox.data, as: UTF8.self),
                    status: p.terminationStatus))
            }
        }
    }

    // MARK: The adb server

    /// Whether something (an adb server) is listening on adb's port on this Mac.
    public static func serverIsRunning(port: UInt16 = 5037) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return r == 0
    }

    /// Starts the adb server with `launch` when none is running, and waits until it listens.
    /// Returns false if it didn't come up; adb then starts the server itself, as it always does.
    ///
    /// Why not let adb start it: macOS counts processes an app starts, and everything they start,
    /// as part of that app. adb's server should outlive DroidCopy (other apps may use it), and
    /// while it runs the Dock shows DroidCopy as "Running in Background" after it has quit. The
    /// app's `launch` therefore starts the server from a separate background-only helper app.
    public func startServer(port: UInt16 = 5037, wait: TimeInterval = 10,
                            launch: () async -> Bool) async -> Bool {
        if Self.serverIsRunning(port: port) { return true }
        guard await launch() else { return false }
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            if Self.serverIsRunning(port: port) { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    /// How long a quick question to the device (a listing, free space, whether a name is taken)
    /// may take before the device counts as not responding.
    public var quickTimeout: TimeInterval = 20
    /// The same for slow questions, like the size of a big folder.
    public var slowTimeout: TimeInterval = 120
    /// How long any question may take while a copy to or from the device runs (see `runCopy`).
    public var busyTimeout: TimeInterval = 120

    public func devices() async -> [DeviceInfo] {
        Parse.devices(await run(["devices", "-l"], timeout: quickTimeout).output)
    }

    // MARK: Wi-Fi

    /// `adb connect`. adb exits 0 even when it couldn't connect, so the answer is read from what it
    /// says ("connected to …", "already connected to …", "failed to connect to …").
    public func connect(_ address: String) async -> (ok: Bool, message: String) {
        let r = await run(["connect", address], timeout: quickTimeout)
        let said = (r.output + "\n" + r.error).trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = said.lowercased()
        let ok = r.ok && lower.contains("connected to") && !lower.contains("failed") && !lower.contains("cannot")
            && !lower.contains("unable")
        return (ok, r.timedOut ? "The device didn’t answer at \(address)." : said.split(whereSeparator: \.isNewline).last.map(String.init) ?? r.message)
    }

    /// `adb pair` with the code from the device's "Pair device with pairing code" screen.
    public func pair(_ address: String, code: String) async -> (ok: Bool, message: String) {
        let r = await run(["pair", address, code], timeout: quickTimeout)
        let said = (r.output + "\n" + r.error).trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = r.ok && said.contains("Successfully paired")
        return (ok, r.timedOut ? "The device didn’t answer at \(address)." : said.split(whereSeparator: \.isNewline).last.map(String.init) ?? r.message)
    }

    /// `adb disconnect` of one Wi-Fi device. Other connections, and the server, are left alone.
    @discardableResult
    public func disconnect(_ address: String) async -> RunResult {
        await run(["disconnect", address], timeout: quickTimeout)
    }

    /// `adb tcpip`: the device's adb also listens on Wi-Fi, on `port`, until it restarts. Its USB
    /// connection drops for a moment while adb restarts on the device.
    public func tcpip(_ serial: String, port: Int = 5555) async -> RunResult {
        await run(["-s", serial, "tcpip", String(port)], timeout: quickTimeout)
    }

    /// The device's address on Wi-Fi, or nil when it isn't on Wi-Fi.
    public func wifiAddress(_ serial: String) async -> String? {
        Parse.wifiAddress(await shell(serial, "ip -f inet addr show wlan0", timeout: quickTimeout).output)
    }

    public func shell(_ serial: String, _ command: String, timeout: TimeInterval? = nil) async -> RunResult {
        await run(["-s", serial, "shell", command], timeout: timeout)
    }

    /// Flushes the device's write cache to its storage, so nothing written is lost if the device
    /// is switched off or the card is taken out after unplugging.
    public func sync(_ serial: String) async -> RunResult {
        await shell(serial, "sync")
    }

    public func list(_ serial: String, _ dir: String, showHidden: Bool = false) async throws -> [FileItem] {
        let q = Parse.shellQuote(dir)
        let r = await shell(serial, """
            [ -d \(q) ] || { echo 'Folder not found on the device' >&2; exit 2; }; \
            ls -A \(q) >/dev/null 2>&1 || { echo 'The device doesn’t allow reading this folder' >&2; exit 3; }; \
            find \(q) -mindepth 1 -maxdepth 1 -exec stat -L -c '%F/%s/%Y/%n' {} + 2>/dev/null; true
            """, timeout: quickTimeout)
        if r.timedOut { throw AdbError.notResponding }
        guard r.ok else { throw AdbError(r.message) }
        return Parse.listing(r.output, showHidden: showHidden)
    }

    /// Items anywhere inside `dir` whose names contain `text`, ignoring case, at most `limit` of
    /// them. `truncated` says there were more. Hidden items, and everything inside hidden
    /// folders, are skipped unless `showHidden`.
    public func search(_ serial: String, in dir: String, for text: String, showHidden: Bool = false,
                       limit: Int = 2000) async throws -> (items: [FileItem], truncated: Bool) {
        let q = Parse.shellQuote(dir)
        let pattern = Parse.shellQuote(Parse.containsPattern(text))
        let skipHidden = showHidden ? "" : "\\( -name '.*' -prune \\) -o "
        let r = await shell(serial, """
            [ -d \(q) ] || { echo 'Folder not found on the device' >&2; exit 2; }; \
            find \(q) -mindepth 1 \(skipHidden)\\( -iname \(pattern) -exec stat -L -c '%F/%s/%Y/%n' {} + \\) 2>/dev/null \
            | head -n \(limit + 1); true
            """, timeout: slowTimeout)
        if r.timedOut { throw AdbError.notResponding }
        guard r.ok else { throw AdbError(r.message) }
        let lines = r.output.split(separator: "\n", omittingEmptySubsequences: true)
        let truncated = lines.count > limit
        let items = Parse.listing(lines.prefix(limit).joined(separator: "\n"), showHidden: true)
        return (items, truncated)
    }

    /// Where Android mounts internal storage and cards. A temp folder in tests.
    public var storageRoot = "/storage"

    public func storages(_ serial: String) async -> [StorageRoot] {
        Parse.storages(await shell(serial, "ls \(Parse.shellQuote(storageRoot))", timeout: quickTimeout).output, root: storageRoot)
    }

    public func freeBytes(_ serial: String, _ dir: String) async -> Int64? {
        Parse.dfAvailableBytes(await shell(serial, "df -k \(Parse.shellQuote(dir))", timeout: quickTimeout).output)
    }

    /// Size in bytes of a file, or disk usage of a folder. nil if it doesn't exist.
    /// Follows a symlink at `path`, like adb push/pull do.
    public func size(_ serial: String, _ path: String) async -> Int64? {
        let q = Parse.shellQuote(path)
        let r = await shell(serial, "if [ -d \(q) ]; then echo D $(du -skH \(q) | cut -f1); elif [ -e \(q) ]; then echo F $(stat -L -c %s \(q)); fi", timeout: slowTimeout)
        return Parse.size(r.output)
    }

    /// How many items are inside a folder, at every depth. nil if that couldn't be counted.
    public func itemCount(_ serial: String, _ path: String) async -> Int? {
        let r = await shell(serial, "find \(Parse.shellQuote(path)) -mindepth 1 | wc -l", timeout: slowTimeout)
        guard r.ok else { return nil }
        return Int(r.output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public func exists(_ serial: String, _ path: String) async -> Bool {
        await shell(serial, "[ -e \(Parse.shellQuote(path)) ] && echo yes", timeout: quickTimeout).output.contains("yes")
    }

    /// Which of `names` already exist in `dir`, checked in one round trip.
    public func existingNames(_ serial: String, in dir: String, _ names: [String]) async -> Set<String> {
        guard !names.isEmpty else { return [] }
        let list = names.map(Parse.shellQuote).joined(separator: " ")
        let r = await shell(serial, "cd \(Parse.shellQuote(dir)) || exit 1; for n in \(list); do [ -e \"$n\" ] && printf '%s\\n' \"$n\"; done; true", timeout: quickTimeout)
        let found = Set(r.output.split(separator: "\n").map(String.init))
        return found.intersection(names)
    }

    /// Puts `staging` at `dest`, keeping the old `dest` at `aside` until that worked.
    /// If the swap fails, the old item is moved back.
    public func swapIn(_ serial: String, _ staging: String, as dest: String, aside: String) async -> RunResult {
        let (s, d, a) = (Parse.shellQuote(staging), Parse.shellQuote(dest), Parse.shellQuote(aside))
        return await shell(serial, "rm -rf \(a); mv \(d) \(a) || exit 1; if mv \(s) \(d); then rm -rf \(a); else mv \(a) \(d); exit 1; fi")
    }

    public func makeDirectory(_ serial: String, _ path: String) async -> RunResult {
        await shell(serial, "mkdir \(Parse.shellQuote(path))")
    }

    /// Moves or renames an item on the device. Without `replace` it fails if `to` exists; with it,
    /// the old item at `to` is kept aside until the move worked.
    public func move(_ serial: String, from: String, to: String, replace: Bool = false) async -> RunResult {
        if replace { return await swapIn(serial, from, as: to, aside: Self.asidePath(for: to)) }
        let (f, t) = (Parse.shellQuote(from), Parse.shellQuote(to))
        let tmp = Parse.shellQuote(Self.asidePath(for: from) + "-rename")
        // SD cards ignore case, so "ROMs" -> "Roms" finds "Roms" already there: it's the same
        // item. Rename it through a temporary name instead of refusing.
        return await shell(serial, """
            if [ -e \(t) ]; then
              if [ \(f) -ef \(t) ]; then mv \(f) \(tmp) && mv \(tmp) \(t); exit; fi
              echo 'An item with that name already exists' >&2; exit 1
            fi
            mv \(f) \(t)
            """)
    }

    /// Copies an item to `to` on the device. Like copies from the Mac, it's written under a hidden
    /// name first and only renamed into place once complete, so a failed copy leaves nothing
    /// under the real name. `replace` works as for `move`.
    public func copy(_ serial: String, from: String, to: String, replace: Bool = false) async -> RunResult {
        let dir = Parse.parent(to), name = (to as NSString).lastPathComponent
        let staging = Parse.join(dir, ".dc~" + name)
        let (f, s) = (Parse.shellQuote(from), Parse.shellQuote(staging))
        let r = await shell(serial, "rm -rf \(s); cp -R \(f) \(s) || { rm -rf \(s); exit 1; }")
        guard r.ok else { return r }
        let placed = await move(serial, from: staging, to: to, replace: replace)
        if !placed.ok { _ = await delete(serial, staging) }
        return placed
    }

    static func asidePath(for path: String) -> String {
        Parse.join(Parse.parent(path), ".dc-old~" + (path as NSString).lastPathComponent)
    }

    /// What an item holds: the relative path, kind and size of it and everything inside, sorted.
    /// Tells whether a copy changed after DroidCopy made it.
    public func fingerprint(_ serial: String, _ path: String) async -> String? {
        let dir = Parse.shellQuote(Parse.parent(path))
        let name = Parse.shellQuote("./" + (path as NSString).lastPathComponent)
        let r = await shell(serial, "cd \(dir) && find \(name) -exec stat -c '%F/%s/%n' {} + | sort", timeout: slowTimeout)
        guard r.ok, !r.output.isEmpty else { return nil }
        return r.output
    }

    /// Removes a folder only if it's empty (`rmdir`), so nothing inside can be lost.
    /// MD5 of a file (keyed "."), or of every file inside a folder (keyed "./sub/name"), the same
    /// shape as `LocalFS.checksums`. nil if it couldn't be read. Reads everything, so it takes
    /// about as long as reading the item from storage; `onStart` lets the caller stop it.
    public func checksums(_ serial: String, _ path: String,
                          onStart: (@Sendable (Process) -> Void)? = nil) async -> [String: String]? {
        let q = Parse.shellQuote(path)
        let r = await run(["-s", serial, "shell", """
            if [ -d \(q) ]; then cd \(q) && find . -type f -exec md5sum {} +; \
            else s=$(md5sum \(q)) && echo "${s%% *}  ."; fi
            """], onStart: onStart)
        guard r.ok else { return nil }
        return Parse.checksums(r.output)
    }

    public func removeEmptyDirectory(_ serial: String, _ path: String) async -> RunResult {
        await shell(serial, "rmdir \(Parse.shellQuote(path))")
    }

    public func delete(_ serial: String, _ path: String) async -> RunResult {
        await shell(serial, "rm -rf \(Parse.shellQuote(path))")
    }
}
