import AppKit
import Foundation
import ServiceManagement

struct OutdatedPort: Identifiable, Hashable {
    let name: String
    let current: String
    let latest: String
    var id: String { name }
}

enum UpdateSource: String, CaseIterable, Identifiable {
    case macPorts = "MacPorts"
    case codex = "Codex"
    case homebrew = "Homebrew"
    case npm = "npm"
    case appStore = "App Store"

    var id: Self { self }

    var extraSources: [ExtraSource] {
        switch self {
        case .homebrew: return [.brew, .brewCask]
        case .npm: return [.npm]
        case .appStore: return [.appStore]
        case .macPorts, .codex: return []
        }
    }
}

/// Talks to MacPorts. Read-only checks run as you; anything that changes
/// the system goes through the macOS admin password dialog.
@MainActor
final class PortManager: NSObject, ObservableObject {
    static let portPath = "/opt/local/bin/port"
    private static let lastSyncKey = "lastSync"
    private static let autoCheckInterval: TimeInterval = 3 * 60 * 60
    private static let openCheckInterval: TimeInterval = 5 * 60

    @Published private(set) var outdated: [OutdatedPort] = [] { didSet { onChange?() } }
    @Published private(set) var requested: [String] = []
    @Published private(set) var busyMessage: String? = nil { didSet { onChange?() } }
    @Published private(set) var problem: String? = nil { didSet { onChange?() } }
    @Published private(set) var celebrating = false { didSet { onChange?() } }
    @Published private(set) var notice: String? = nil
    @Published private(set) var lastChecked: Date? = nil
    @Published private(set) var isChecking = false { didSet { onChange?() } }
    @Published private(set) var checkFailures: [UpdateSource: String] = [:] { didSet { onChange?() } }
    private var checkTask: Task<Void, Never>?
    private var lastRefreshAttempt: Date?
    private var wave = UpdateWave()
    var waveStartedAt: Date? { wave.startedAt }
    @Published private(set) var lastSync: Date? = UserDefaults.standard.object(forKey: PortManager.lastSyncKey) as? Date
    @Published private(set) var version = ""
    @Published private(set) var log = ""
    /// Formulae still installed by Homebrew, minus the ones you chose to keep
    /// there (nil = Homebrew not found).
    @Published private(set) var homebrewLeftNames: [String]? = nil
    /// Homebrew dependencies nothing needs anymore (brew autoremove would remove them).
    @Published private(set) var homebrewOrphans: [String] = []
    @Published private(set) var keptInHomebrew: [String] =
        UserDefaults.standard.stringArray(forKey: PortManager.keptKey) ?? []
    private static let keptKey = "keptInHomebrew"
    /// Set after sending the user to Terminal; the next refresh clears the notice.
    private var clearNoticeOnRefresh = false
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    /// The Codex CLI, if installed (nil = not found).
    @Published private(set) var codex: CodexStatus? = nil { didSet { if oldValue != codex { onChange?() } } }
    private var codexLatest: (version: String, fetched: Date)?
    /// Updates from Homebrew, npm and the App Store.
    @Published private(set) var extras: [ExtraUpdate] = [] { didSet { if oldValue != extras { onChange?() } } }
    private var lastBrewUpdate: Date?
    private static let notifiedExtrasKey = "notifiedExtras"
    private static let disabledKey = "disabledSources"
    private static let snoozeKey = "snoozedUntil"
    static let codexKey = UpdateSource.codex.rawValue

    /// Sources you turned off (ExtraSource raw values, or "Codex").
    @Published private(set) var disabledSources: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: PortManager.disabledKey) ?? [])
    /// Notifications are paused until this time. The cat and the list still update.
    @Published private(set) var snoozedUntil: Date? =
        UserDefaults.standard.object(forKey: PortManager.snoozeKey) as? Date

    var isSnoozed: Bool { snoozedUntil.map { $0 > Date() } ?? false }
    func isEnabled(_ source: String) -> Bool { !disabledSources.contains(source) }

    func setEnabled(_ source: String, _ enabled: Bool) {
        if enabled { disabledSources.remove(source) } else { disabledSources.insert(source) }
        UserDefaults.standard.set(Array(disabledSources).sorted(), forKey: Self.disabledKey)
        guard let target = UpdateSource.allCases.first(where: {
            $0.rawValue == source || $0.extraSources.contains { $0.rawValue == source }
        }) else { return }
        Task { await refresh(source: target) }
    }

    func snoozeAlerts(days: Int = 1) {
        let until = Calendar.current.date(byAdding: .day, value: days, to: Date())
        snoozedUntil = until
        UserDefaults.standard.set(until, forKey: Self.snoozeKey)
    }

    func resumeAlerts() {
        snoozedUntil = nil
        UserDefaults.standard.removeObject(forKey: Self.snoozeKey)
    }
    private static let notifiedCodexKey = "notifiedCodexVersion"
    private static let notifiedPortsKey = "notifiedPorts"

    /// Posts macOS notifications; set by the app delegate.
    var notifier: Notifier?

    /// Called whenever something that affects the cat changes.
    var onChange: (@MainActor () -> Void)?

    private var autoTimer: Timer?
    private var celebrationTask: Task<Void, Never>?

    static let brewPath: String? = ["/usr/local/bin/brew", "/opt/homebrew/bin/brew"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
    var hasHomebrew: Bool { Self.brewPath != nil }

    var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: Self.portPath) }
    var isBusy: Bool { busyMessage != nil }

    var updateCount: Int { outdated.count + extras.count + (codex?.updateAvailable == true ? 1 : 0) }
    var availableUpdatesText: String { "\(updateCount) update\(updateCount == 1 ? "" : "s") available" }

    var statusTitle: String {
        if let busyMessage { return busyMessage }
        if celebrating { return "Done" }
        if updateCount > 0 { return availableUpdatesText }
        if !checkFailures.isEmpty { return "Update check incomplete" }
        if problem != nil { return "Something needs a look" }
        if !isInstalled { return "MacPorts not found" }
        return lastChecked == nil ? "Ready to check" : "All up to date"
    }

    var mood: CatMood {
        if isChecking { return .checking }
        if isBusy { return .running }
        if celebrating { return .happy }
        if updateCount > 0 { return .waving }
        return !isInstalled || problem != nil || !checkFailures.isEmpty ? .sad : .sleeping
    }

    /// Days since the package index was last synced, if known.
    var indexAgeDays: Int? {
        guard let lastSync else { return nil }
        return Calendar.current.dateComponents([.day], from: lastSync, to: Date()).day
    }

    // MARK: - Lifecycle

    func start() {
        Task { await refresh() }
        let timer = Timer(timeInterval: Self.autoCheckInterval, target: self,
                          selector: #selector(autoCheck), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        autoTimer = timer
    }

    @objc private func autoCheck() {
        guard !isBusy else { return }
        Task { await refresh() }
    }

    // MARK: - Read-only checks (no password)

    func refreshIfStale() async {
        guard lastRefreshAttempt.map({ Date().timeIntervalSince($0) >= Self.openCheckInterval }) ?? true else { return }
        await refresh()
    }

    /// A nil source checks everything. A retry updates only the selected source.
    func refresh(source: UpdateSource? = nil) async {
        guard !isBusy, !isChecking else { return }
        if clearNoticeOnRefresh, source == nil {
            notice = nil
            clearNoticeOnRefresh = false
        }
        await runCheck(source: source)
    }

    private func refreshAfterAction() async {
        busyMessage = "Checking the result…"
        await runCheck(source: nil)
    }

    private func runCheck(source: UpdateSource?) async {
        isChecking = true
        let task = Task {
            if let source {
                await check(source)
            } else {
                await countHomebrewFormulae()
                for source in UpdateSource.allCases { await check(source) }
                lastRefreshAttempt = Date()
                if checkFailures.isEmpty { lastChecked = lastRefreshAttempt }
            }
            var updates = Set(outdated.map { "MacPorts:\($0.name)@\($0.latest)" })
            updates.formUnion(extras.map { "\($0.id)@\($0.latest)" })
            if let codex, codex.updateAvailable, let latest = codex.latest { updates.insert("Codex@\(latest)") }
            wave.observe(updates, at: Date())
            if source.map({ !$0.extraSources.isEmpty }) ?? true { notifyExtrasIfNeeded() }
            checkTask = nil
            isChecking = false
        }
        checkTask = task
        await task.value
    }

    private func check(_ source: UpdateSource) async {
        switch source {
        case .macPorts: await checkMacPorts()
        case .codex: await checkCodex()
        case .homebrew, .npm, .appStore: await checkExtras(source)
        }
    }

    /// A click during a check reserves the next action until the package manager is free.
    private func beginAction(_ message: String) async -> Bool {
        guard !isBusy else { return false }
        if let checkTask {
            busyMessage = "Waiting for the current check…"
            await checkTask.value
        }
        busyMessage = message
        return true
    }

    private func checkMacPorts() async {
        guard isInstalled else {
            checkFailures[.macPorts] = nil
            outdated = []
            requested = []
            version = ""
            return
        }
        async let outdatedResult = Shell.run(Self.portPath, ["-q", "outdated"])
        async let requestedResult = Shell.run(Self.portPath, ["-q", "echo", "requested"])
        async let versionResult = Shell.run(Self.portPath, ["version"])
        let (o, r, v) = await (outdatedResult, requestedResult, versionResult)

        if r.succeeded { requested = Self.parseNames(r.output) }
        if v.succeeded {
            version = v.output.components(separatedBy: ":").last?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        if o.succeeded {
            // The MacPorts codex port can't be updated reliably; Codex has its own updater.
            outdated = Self.parseOutdated(o.output).filter { $0.name != Codex.portName }
            checkFailures[.macPorts] = nil
            notifyPortsIfNeeded()
        } else {
            checkFailures[.macPorts] = logCheckFailure("port outdated", o)
        }
    }

    // MARK: - Homebrew, npm and App Store updates

    private func checkExtras(_ source: UpdateSource) async {
        let types = source.extraSources
        var items: [ExtraUpdate]?
        var errors: [String] = []
        switch source {
        case .homebrew:
            if let brew = Self.brewPath, types.contains(where: { isEnabled($0.rawValue) }) {
                // Refresh the index periodically, and retry on the next check if it fails.
                if lastBrewUpdate.map({ Date().timeIntervalSince($0) > 6 * 3600 }) ?? true {
                    let update = await Shell.run(brew, ["update", "--quiet"], extraEnv: ["HOMEBREW_NO_ENV_HINTS": "1"])
                    if update.succeeded {
                        lastBrewUpdate = Date()
                    } else {
                        errors.append(logCheckFailure("brew update", update))
                    }
                }
                let result = await Shell.run(brew, ["outdated", "--json=v2"], extraEnv: Self.brewEnv)
                items = result.succeeded ? Extras.parseBrew(result.output) : nil
                if items == nil { errors.append(logCheckFailure("brew outdated", result)) }
            } else {
                items = []
            }
        case .npm:
            if let npm = Extras.locate("npm"), isEnabled(ExtraSource.npm.rawValue) {
                let env = Extras.environment(for: npm)
                let prefixResult = await Shell.run(npm, ["prefix", "-g"], extraEnv: env)
                let prefix = prefixResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
                if prefixResult.succeeded, prefix.hasPrefix("/"), !prefix.contains(where: \.isNewline) {
                    let needsAdmin = !FileManager.default.isWritableFile(atPath: prefix + "/lib/node_modules")
                    let result = await Shell.run(npm, ["outdated", "-g", "--json"], extraEnv: env)
                    // npm reports available updates with exit code 1 and valid JSON.
                    if result.succeeded || result.status == 1 {
                        items = Extras.parseNpm(result.output, needsAdmin: needsAdmin)
                    }
                    if items == nil { errors.append(logCheckFailure("npm outdated", result)) }
                } else {
                    errors.append(logCheckFailure("npm prefix", prefixResult))
                }
            } else {
                items = []
            }
        case .appStore:
            if let mas = Extras.locate("mas"), isEnabled(ExtraSource.appStore.rawValue) {
                let result = await Shell.run(mas, ["outdated"], extraEnv: Extras.environment(for: mas))
                if result.succeeded {
                    items = Extras.parseMas(result.output)
                } else {
                    errors.append(logCheckFailure("mas outdated", result))
                }
            } else {
                items = []
            }
        case .macPorts, .codex:
            return
        }

        let result = items ?? extras.filter { types.contains($0.source) }
        let updated = extras.filter { !types.contains($0.source) } + result
        extras = ExtraSource.allCases.filter { isEnabled($0.rawValue) }.flatMap { type in
            updated.filter { $0.source == type }
        }
        checkFailures[source] = errors.isEmpty || !types.contains(where: { isEnabled($0.rawValue) })
            ? nil : errors.joined(separator: "\n\n")
    }

    private func logCheckFailure(_ command: String, _ result: CommandResult) -> String {
        let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = result.succeeded ? "Unexpected output." : "Exit code \(result.status)."
        appendLog(command, "\(summary)\n\(output)")
        return "$ \(command)\n\(summary)\n" + String(output.prefix(4_000))
    }

    /// Runs one upgrade without a shell. Returns nil if the tool or name isn't usable.
    private func runExtra(_ item: ExtraUpdate) async -> CommandResult? {
        guard let command = Extras.upgradeCommand(for: item) else { return nil }
        let result = await Shell.run(command.executable, command.arguments,
                                     extraEnv: Extras.environment(for: command.executable))
        appendLog("\(item.source.rawValue): \(item.title)", result.output)
        return result
    }

    func updateExtra(_ item: ExtraUpdate) async {
        guard await beginAction("Updating \(item.title)…") else { return }
        guard let item = extras.first(where: { $0.id == item.id }) else {
            busyMessage = nil
            notice = "\(item.title) has no update pending."
            return
        }
        if item.needsTerminal {
            openExtrasInTerminal([item])
            busyMessage = nil
            return
        }
        notice = nil
        defer { busyMessage = nil }
        let result = await runExtra(item)
        if let result, result.succeeded {
            problem = nil
            await refreshAfterAction()
            notice = "\(item.title) is updated."
            celebrate()
        } else {
            let tail = result?.output.split(separator: "\n").suffix(6).joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            problem = "\(item.title) didn't update.\n" + (tail.isEmpty ? "Check the log below." : tail)
            await refreshAfterAction()
        }
    }

    /// Updates everything that doesn't need a password in the background,
    /// then opens Terminal for Homebrew apps (their installers can ask for one).
    func updateAllExtras() async {
        let selectedIDs = Set(extras.map(\.id))
        guard !selectedIDs.isEmpty, await beginAction("Updating packages…") else { return }
        let selected = extras.filter { selectedIDs.contains($0.id) }
        guard !selected.isEmpty else {
            busyMessage = nil
            notice = "These packages have no updates pending."
            return
        }
        let background = selected.filter { !$0.needsTerminal }
        let casks = selected.filter(\.needsTerminal)
        defer { busyMessage = nil }
        var failed: [String] = []
        notice = nil
        problem = nil
        for (index, item) in background.enumerated() {
            busyMessage = "Updating \(item.title) (\(index + 1)/\(background.count))…"
            let result = await runExtra(item)
            if result?.succeeded != true { failed.append(item.title) }
        }
        if !background.isEmpty { await refreshAfterAction() }
        if !casks.isEmpty { openExtrasInTerminal(casks) }
        if failed.isEmpty {
            if !background.isEmpty {
                let finished = "Updated \(background.count) package\(background.count == 1 ? "" : "s")."
                notice = [finished, notice].compactMap { $0 }.joined(separator: " ")
                celebrate()
            }
        } else {
            problem = "These didn't update: \(failed.joined(separator: ", ")). See the log below."
        }
    }

    private func openExtrasInTerminal(_ items: [ExtraUpdate]) {
        let lines = items.compactMap { item -> String? in
            guard let command = Extras.upgradeCommand(for: item) else { return nil }
            let line = ([command.executable] + command.arguments).map { "'\($0)'" }.joined(separator: " ")
            return item.needsAdmin ? "sudo " + line : line
        }
        guard !lines.isEmpty else { problem = "Couldn't build the update command."; return }
        let body = """
        #!/bin/bash
        clear
        echo "Updating \(items.map(\.name).filter(Extras.isValidName).joined(separator: ", "))…"
        echo
        \(lines.joined(separator: "\n"))
        echo
        read -r -p "Done. Press Enter to close this window… " _
        """
        do {
            try runInTerminal("extras-update.command", body)
            clearNoticeOnRefresh = true
            notice = "Updating in Terminal. Select Check now when it finishes."
        } catch {
            problem = "Couldn't open Terminal: \(error.localizedDescription)"
        }
    }

    /// Notifies once per new set of versions, not on every check.
    private func notifyExtrasIfNeeded() {
        guard !isSnoozed, !extras.isEmpty else { return }
        let current = Set(extras.map { "\($0.id)@\($0.latest)" })
        let seen = Set(UserDefaults.standard.stringArray(forKey: Self.notifiedExtrasKey) ?? [])
        guard !current.isSubset(of: seen) else { return }
        UserDefaults.standard.set(Array(current), forKey: Self.notifiedExtrasKey)
        let names = extras.prefix(4).map(\.title).joined(separator: ", ") + (extras.count > 4 ? "…" : "")
        notifier?.post(id: "extras",
                       title: "\(extras.count) app update\(extras.count == 1 ? "" : "s") available",
                       body: names,
                       category: NotifyID.extrasCategory)
    }

    // MARK: - Codex (updates through its own installer)

    private func checkCodex() async {
        guard isEnabled(Self.codexKey), let path = Codex.locate() else {
            codex = nil
            checkFailures[.codex] = nil
            return
        }
        let result = await Shell.run(path, ["--version"])
        guard result.succeeded, let current = Codex.parseVersion(result.output) else {
            checkFailures[.codex] = logCheckFailure("codex --version", result)
            return
        }
        var failure: String?
        // Reuse a successful lookup for an hour.
        if codexLatest.map({ Date().timeIntervalSince($0.fetched) > 60 * 60 }) ?? true {
            if let fresh = await Codex.latestVersion() {
                codexLatest = (fresh, Date())
            } else {
                let message = "Couldn't fetch the latest Codex version from the release sources."
                appendLog("Codex release check", message)
                failure = message
            }
        }
        checkFailures[.codex] = failure
        codex = CodexStatus(path: path, current: current, latest: codexLatest?.version,
                            standalone: path == Codex.standalonePath)
        notifyCodexIfNeeded()
    }

    /// Official-installer copies update in the background (no password).
    /// Homebrew/npm copies open Terminal, so the installer can offer to
    /// replace them; after that, updates are one click.
    func updateCodex() async {
        guard codex?.updateAvailable == true, await beginAction("Updating Codex…") else { return }
        guard let current = codex, current.updateAvailable else {
            busyMessage = nil
            notice = "Codex has no update pending."
            return
        }
        guard current.standalone else {
            openCodexInstaller()
            busyMessage = nil
            return
        }
        notice = nil
        let env = ["CODEX_NON_INTERACTIVE": "1",
                   "PATH": Codex.home + "/.local/bin:" + Shell.searchPath]
        let result = await Shell.run("/bin/bash", ["-c", "set -o pipefail; " + Codex.installCommand], extraEnv: env)
        appendLog(Codex.installCommand, result.output)
        await checkCodex()
        busyMessage = nil
        if result.succeeded, let now = codex, !now.updateAvailable {
            problem = nil
            notice = "Codex is updated to \(now.current)."
            celebrate()
        } else {
            let tail = result.output.split(separator: "\n").suffix(6).joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            problem = "Codex didn't update. \(tail)\nYou can also run it in Terminal:\n\(Codex.installCommand)"
        }
    }

    private func openCodexInstaller() {
        let body = """
        #!/bin/bash
        clear
        echo "Updating Codex with the official installer…"
        echo
        \(Codex.installCommand)
        echo
        read -r -p "Done. Press Enter to close this window… " _
        """
        do {
            try runInTerminal("codex-update.command", body)
            clearNoticeOnRefresh = true
            notice = "Codex is updating in Terminal. Select Check now when it finishes."
        } catch {
            problem = "Couldn't open Terminal: \(error.localizedDescription)"
        }
    }

    private func notifyCodexIfNeeded() {
        guard !isSnoozed, let status = codex, status.updateAvailable, let latest = status.latest,
              UserDefaults.standard.string(forKey: Self.notifiedCodexKey) != latest else { return }
        UserDefaults.standard.set(latest, forKey: Self.notifiedCodexKey)
        notifier?.post(id: "codex-\(latest)",
                       title: "Codex \(latest) is available",
                       body: "You have \(status.current). Press Update now to install it.",
                       category: NotifyID.codexCategory)
    }

    /// Notifies once per new version, not on every check.
    private func notifyPortsIfNeeded() {
        guard !isSnoozed, !outdated.isEmpty else { return }
        let current = Set(outdated.map { "\($0.name)@\($0.latest)" })
        let seen = Set(UserDefaults.standard.stringArray(forKey: Self.notifiedPortsKey) ?? [])
        guard !current.isSubset(of: seen) else { return }
        UserDefaults.standard.set(Array(current), forKey: Self.notifiedPortsKey)
        let names = outdated.prefix(4).map(\.name).joined(separator: ", ") + (outdated.count > 4 ? "…" : "")
        notifier?.post(id: "ports",
                       title: "\(outdated.count) MacPorts update\(outdated.count == 1 ? "" : "s") available",
                       body: names,
                       category: NotifyID.portsCategory)
    }

    private func countHomebrewFormulae() async {
        guard let brew = Self.brewPath else { homebrewLeftNames = nil; homebrewOrphans = []; return }
        async let orphanResult = Shell.run(brew, ["autoremove", "--dry-run"], extraEnv: Self.brewEnv)
        let result = await Shell.run(brew, ["leaves", "--installed-on-request"], extraEnv: Self.brewEnv)
        homebrewOrphans = Self.parseAutoremove(await orphanResult.output)
        guard result.succeeded else { homebrewLeftNames = nil; return }
        let kept = Set(keptInHomebrew)
        homebrewLeftNames = result.output.split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !kept.contains($0) }
    }

    private static let brewEnv = ["HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ENV_HINTS": "1"]

    /// "==> Would autoremove 3 unneeded formulae:" followed by one name per line.
    static func parseAutoremove(_ text: String) -> [String] {
        text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("==>") && isValidName($0.components(separatedBy: "/").last ?? $0) }
    }

    /// Removes Homebrew dependencies nothing uses anymore, then clears
    /// Homebrew's download cache. Runs as you; no password needed.
    func cleanHomebrew() async {
        guard let brew = Self.brewPath, !homebrewOrphans.isEmpty,
              await beginAction("Cleaning up Homebrew…") else { return }
        guard !homebrewOrphans.isEmpty else {
            busyMessage = nil
            notice = "There are no Homebrew leftovers to clean up."
            return
        }
        let count = homebrewOrphans.count
        defer { busyMessage = nil }
        let removed = await Shell.run(brew, ["autoremove"], extraEnv: Self.brewEnv)
        appendLog("brew autoremove", removed.output)
        let cleaned = await Shell.run(brew, ["cleanup", "--prune=all"], extraEnv: Self.brewEnv)
        appendLog("brew cleanup --prune=all", cleaned.output)
        if removed.succeeded {
            notice = "Removed \(count) leftover Homebrew package\(count == 1 ? "" : "s") and cleared its download cache."
            await refreshAfterAction()
            celebrate()
        } else {
            problem = removed.output.split(separator: "\n").suffix(6).joined(separator: "\n")
            await refreshAfterAction()
        }
    }

    /// Remembers formulae you want to leave in Homebrew (e.g. no MacPorts port).
    func keepInHomebrew(_ names: [String]) {
        keptInHomebrew = Array(Set(keptInHomebrew).union(names)).sorted()
        UserDefaults.standard.set(keptInHomebrew, forKey: Self.keptKey)
        homebrewLeftNames = homebrewLeftNames?.filter { !names.contains($0) }
    }

    func forgetKept() {
        keptInHomebrew = []
        UserDefaults.standard.removeObject(forKey: Self.keptKey)
        Task { await refresh() }
    }

    func diagnose() async {
        guard isInstalled, await beginAction("Running port diagnose…") else { return }
        let result = await Shell.run(Self.portPath, ["diagnose", "--quiet"])
        busyMessage = nil
        appendLog("port diagnose", result.output)
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            problem = nil
            notice = "port diagnose found no problems."
        } else {
            problem = text
        }
    }

    // MARK: - Admin actions (password dialog)

    /// Syncs the package index, then re-checks what's outdated.
    func syncAndCheck() async {
        guard isInstalled, await beginAction("Updating the MacPorts index…") else { return }
        defer { busyMessage = nil }
        guard await runAdminCommand("\(Self.portPath) -N selfupdate") else { return }
        markSynced()
        await refreshAfterAction()
        notice = "MacPorts index updated."
    }

    /// Syncs and upgrades everything in one password prompt.
    func upgradeAll() async {
        guard isInstalled, await beginAction("Upgrading MacPorts packages…") else { return }
        defer { busyMessage = nil }
        let command = "\(Self.portPath) -N selfupdate && \(Self.portPath) -N upgrade outdated and not \(Codex.portName)"
        let upgraded = await runAdminCommand(command)
        if upgraded { markSynced() }
        await refreshAfterAction()
        if upgraded {
            notice = "MacPorts upgrades finished."
            celebrate()
        }
    }

    func upgrade(_ port: OutdatedPort) async {
        guard Self.isValidName(port.name), await beginAction("Upgrading \(port.name)…") else { return }
        defer { busyMessage = nil }
        guard outdated.contains(where: { $0.name == port.name }) else {
            notice = "\(port.name) has no update pending."
            return
        }
        guard isInstalled, await runAdminCommand("\(Self.portPath) -N upgrade \(port.name)") else { return }
        await refreshAfterAction()
        notice = "\(port.name) was upgraded."
        celebrate()
    }

    func reclaim() async {
        guard isInstalled, await beginAction("Cleaning up old versions…") else { return }
        defer { busyMessage = nil }
        if await runAdminCommand("\(Self.portPath) -N reclaim") {
            notice = "Cleaned up old versions and unused files."
        }
    }

    /// The caller holds the action reservation through the password prompt and any follow-up check.
    private func runAdminCommand(_ command: String) async -> Bool {
        notice = nil
        let result = await Shell.runAsAdmin(command)
        if result.userCancelled { return false }
        appendLog(command, result.output)
        if result.succeeded {
            problem = nil
            return true
        }
        let tail = result.output.split(separator: "\n").suffix(6).joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        problem = tail.isEmpty ? "The command failed (exit code \(result.status))." : tail
        return false
    }

    // MARK: - Installing MacPorts

    private static let fallbackMacPortsVersion = "2.12.6"
    private static let installerNames = [11: "11-BigSur", 12: "12-Monterey", 13: "13-Ventura",
                                         14: "14-Sonoma", 15: "15-Sequoia", 26: "26-Tahoe"]

    // Keep the privileged verification in sync with install_macports in brew2port.sh.
    private static let verifiedInstallScript = #"""
        set -eu
        umask 077
        stage=$(/usr/bin/mktemp -d /private/var/root/brew2port.XXXXXXXX)
        trap '/bin/rm -f "$stage/MacPorts.pkg"; /bin/rmdir "$stage"' EXIT
        staged="$stage/MacPorts.pkg"
        /bin/cat > "$staged"
        digest=$(/usr/bin/shasum -a 256 < "$staged")
        if [ "${digest%% *}" != "$1" ]; then
            echo "MacPorts package SHA256 mismatch." >&2
            exit 1
        fi
        if ! signature=$(LC_ALL=C /usr/sbin/pkgutil --check-signature "$staged") ||
           ! /usr/bin/grep -Eq "^[[:space:]]*Status: signed by a developer certificate issued by Apple for distribution[[:space:]]*$" <<< "$signature" ||
           ! /usr/bin/grep -Eq "^[[:space:]]*1\. Developer ID Installer: .* \(QTA3A3B7F3\)[[:space:]]*$" <<< "$signature"; then
            echo "MacPorts package does not have a valid signature from the expected Developer ID team." >&2
            exit 1
        fi
        /usr/sbin/installer -pkg "$staged" -target /
        """#

    /// Downloads the official .pkg for this macOS, verifies its SHA256 and
    /// Apple Developer ID signature, then installs it (password dialog).
    func installMacPorts() async {
        guard !isInstalled, await beginAction("Checking the Command Line Tools…") else { return }
        defer { busyMessage = nil }
        notice = nil
        problem = nil

        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        guard let suffix = Self.installerNames[major] else {
            problem = "There's no MacPorts installer I know of for macOS \(major). Use “Get MacPorts” instead."
            return
        }

        if !(await Shell.run("/usr/bin/xcode-select", ["-p"]).succeeded) {
            _ = await Shell.run("/usr/bin/xcode-select", ["--install"])
            problem = "MacPorts needs the Xcode Command Line Tools. Apple's installer just opened; " +
                      "press Install there, then come back and try again."
            return
        }

        busyMessage = "Finding the latest MacPorts…"
        let version = await Self.latestMacPortsVersion() ?? Self.fallbackMacPortsVersion
        let file = "MacPorts-\(version)-\(suffix).pkg"
        let base = "https://github.com/macports/macports-base/releases/download/v\(version)/"

        do {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PortCat-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            let pkgURL = folder.appendingPathComponent(file)

            busyMessage = "Downloading \(file)…"
            let (downloaded, response) = try await URLSession.shared.download(from: URL(string: base + file)!)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw InstallError("Download failed (\(file)).")
            }
            try FileManager.default.moveItem(at: downloaded, to: pkgURL)

            busyMessage = "Fetching the published checksum…"
            let (checksums, checksumResponse) = try await URLSession.shared.data(from: URL(string: base + "MacPorts-\(version).chk.txt")!)
            guard (checksumResponse as? HTTPURLResponse)?.statusCode == 200 else {
                throw InstallError("Downloading the MacPorts checksum failed.")
            }
            // MacPorts labels the .pkg hashes "SHA2-256(...)" and tarballs "SHA256(...)".
            let keys = ["SHA2-256(\(file))=", "SHA256(\(file))="]
            guard let line = String(decoding: checksums, as: UTF8.self)
                    .split(separator: "\n").first(where: { l in keys.contains { l.hasPrefix($0) } }),
                  let expected = line.split(separator: " ").last.map({ $0.lowercased() }),
                  expected.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) != nil else {
                throw InstallError("No valid published SHA256 for \(file).")
            }

            let install = "/bin/bash -c \(Shell.quote(Self.verifiedInstallScript)) portcat \(Shell.quote(expected))"
            busyMessage = "Verifying and installing MacPorts \(version)…"
            if await runAdminCommand("\(install) < \(Shell.quote(pkgURL.path)) && \(Self.portPath) -N selfupdate") {
                markSynced()
                await refreshAfterAction()
                notice = "MacPorts \(version) is installed. Welcome to the harbor!"
                celebrate()
            }
        } catch {
            var message = (error as? InstallError)?.message ?? error.localizedDescription
            if message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { message = "\(error)" }
            problem = "Install failed: " + message
            appendLog("install MacPorts", "\(error)")
        }
    }

    /// Reads the version from GitHub's /releases/latest redirect.
    private static func latestMacPortsVersion() async -> String? {
        guard let url = URL(string: "https://github.com/macports/macports-base/releases/latest"),
              let result = try? await URLSession.shared.data(from: url),
              let tag = result.1.url?.lastPathComponent, tag.hasPrefix("v") else { return nil }
        let version = String(tag.dropFirst())
        return version.range(of: "^[0-9]+(\\.[0-9]+)*$", options: .regularExpression) != nil ? version : nil
    }

    // MARK: - Migrating from Homebrew

    /// Asks first, then runs brew2port with --uninstall-brew: it removes each
    /// Homebrew formula only after its MacPorts port is installed, and keeps
    /// anything with no match or that other formulae still need.
    func openRemoval(_ formulae: [String]) async {
        let alert = NSAlert()
        alert.messageText = "Remove the old Homebrew copies?"
        alert.informativeText = """
        Terminal will open and show a plan first. For each package, the Homebrew copy is \
        removed only once the MacPorts version is installed. Packages with no MacPorts \
        match, or that other formulae still need, stay in Homebrew.

        Homebrew itself is not uninstalled (it can't be reinstalled on Intel Macs).
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Continue in Terminal")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        await openMigration(formulae: formulae, removeHomebrewCopies: true)
    }

    /// Opens Terminal and runs the bundled brew2port.sh, which shows the plan
    /// and asks before changing anything.
    func openMigration(formulae: [String]? = nil, removeHomebrewCopies: Bool = false) async {
        if let formulae, formulae.isEmpty { return }
        guard let script = Bundle.main.path(forResource: "brew2port", ofType: "sh") else {
            problem = "brew2port.sh isn't bundled in this build. Rebuild with build-app.sh from the brew2port folder."
            return
        }
        guard await beginAction("Opening Terminal…") else { return }
        defer { busyMessage = nil }
        do {
            var arguments = [script, "--apply"]
            if removeHomebrewCopies { arguments.append("--uninstall-brew") }
            for formula in formulae ?? [] {
                arguments += ["--formula", formula]
            }
            let command = arguments.map(Shell.quote).joined(separator: " ")
            let body = """
            #!/bin/bash
            clear
            cd "$HOME"
            BREW2PORT_FROM_PORTCAT=1 /bin/bash \(command)
            migration_status=$?
            echo
            if [ "$migration_status" -eq 0 ]; then
                echo "Migration finished successfully."
            else
                echo "Migration ended with exit code $migration_status. See the output above for details."
            fi
            read -r -p "Press Enter to close this window… " _
            exit "$migration_status"
            """
            try runInTerminal("brew2port.command", body)
            clearNoticeOnRefresh = true
            notice = removeHomebrewCopies
                ? "Removing Homebrew copies in Terminal. Select Check now when it finishes."
                : "Migration is running in Terminal. Select Check now when it finishes."
        } catch {
            problem = "Couldn't start brew2port: \(error.localizedDescription)"
        }
    }

    /// Writes a .command script to a temp folder and opens it in Terminal.
    private func runInTerminal(_ name: String, _ body: String) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PortCat", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let command = folder.appendingPathComponent(name)
        try body.write(to: command, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        NSWorkspace.shared.open(command)
    }

    // MARK: - Misc

    func dismissProblem() { problem = nil }
    func dismissNotice() { notice = nil }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            notice = "Couldn't change Open at Login: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func celebrate() {
        celebrationTask?.cancel()
        celebrating = true
        celebrationTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            celebrating = false
        }
    }

    private func markSynced() {
        let now = Date()
        lastSync = now
        UserDefaults.standard.set(now, forKey: Self.lastSyncKey)
    }

    private func appendLog(_ title: String, _ output: String) {
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)
        let entry = "[\(stamp)] $ \(title)\n\(output.trimmingCharacters(in: .whitespacesAndNewlines))\n\n"
        log = String((entry + log).prefix(20_000))
    }

    // MARK: - Parsing

    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.range(of: "^[A-Za-z0-9._+-]+$", options: .regularExpression) != nil
    }

    /// Lines look like: "git   2.50.0_0 < 2.51.0_0"
    static func parseOutdated(_ text: String) -> [OutdatedPort] {
        text.split(separator: "\n").compactMap { line in
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 4, parts[2] == "<", isValidName(parts[0]) else { return nil }
            return OutdatedPort(name: parts[0], current: parts[1], latest: parts[3])
        }
    }

    /// Lines look like: "git   @2.51.0_0" — keep the first word.
    static func parseNames(_ text: String) -> [String] {
        let names = text.split(separator: "\n").compactMap { line -> String? in
            guard let first = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).first else { return nil }
            let name = String(first)
            return isValidName(name) ? name : nil
        }
        return Array(Set(names)).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }
}

struct InstallError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
