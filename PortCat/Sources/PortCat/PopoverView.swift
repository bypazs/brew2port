import SwiftUI

/// The big animated cat at the top of the popover.
struct CatView: View {
    let mood: CatMood
    let waveStartedAt: Date?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startedAt = Date()
    private static let frames: [CatMood: [NSImage]] = Dictionary(
        uniqueKeysWithValues: CatMood.allCases.map { ($0, CatArt.frames(for: $0, pixel: 4, template: false)) })

    var body: some View {
        Group {
            if let frames = Self.frames[mood], let first = frames.first {
                if reduceMotion || (mood == .waving && waveStartedAt == nil) {
                    Image(nsImage: first).interpolation(.none)
                } else if mood == .waving, let waveStartedAt {
                    let dates = mood.waveFrameDates(startingAt: waveStartedAt, count: frames.count)
                    if let end = dates.last, end > Date() {
                        TimelineView(.explicit(dates)) { context in
                            let index = mood.frameIndex(at: context.date.timeIntervalSince(waveStartedAt),
                                                        count: frames.count)
                            Image(nsImage: frames[index]).interpolation(.none)
                        }
                    } else {
                        Image(nsImage: first).interpolation(.none)
                    }
                } else {
                    TimelineView(.periodic(from: startedAt, by: 1.0 / mood.fps)) { context in
                        let index = mood.frameIndex(at: context.date.timeIntervalSince(startedAt), count: frames.count)
                        Image(nsImage: frames[index]).interpolation(.none)
                    }
                }
            }
        }
        .frame(width: 88, height: 64)
        .accessibilityHidden(true)
    }
}

struct PopoverView: View {
    @ObservedObject var manager: PortManager
    @State private var shownCheckLog: UpdateSource?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            if manager.isBusy || manager.isChecking {
                ProgressView().progressViewStyle(.linear)
            }

            if let problem = manager.problem { problemBox(problem) }
            if let notice = manager.notice { noticeBox(notice) }
            checkFailures
            codexSection
            extrasSection

            if !manager.isInstalled {
                notInstalled
            } else {
                if !manager.outdated.isEmpty { outdatedSection }
                staleIndexHint
                homebrewLeftover
                installedSection
                actions
            }
            logSection

            Divider()
            footer
        }
        .padding(14)
        .frame(width: 370)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
            CatView(mood: manager.mood, waveStartedAt: manager.waveStartedAt).id(manager.mood)
            VStack(alignment: .leading, spacing: 3) {
                Text(manager.statusTitle).font(.headline)
                if manager.isChecking && !manager.isBusy {
                    Text("Checking for updates…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if let checked = manager.lastChecked {
                    Text("Last successful check \(checked, format: .relative(presentation: .named))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Button("Check now") { Task { await manager.refresh() } }
                    .controlSize(.small)
                    .disabled(manager.isBusy || manager.isChecking)
                    .help("Check all enabled sources for updates")
            }
            Spacer(minLength: 0)
        }
    }

    private var checkFailures: some View {
        ForEach(UpdateSource.allCases) { source in
            if let details = manager.checkFailures[source] {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Label("Couldn't check \(source.rawValue)", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Retry \(source.rawValue)") { Task { await manager.refresh(source: source) } }
                            .controlSize(.small)
                            .disabled(manager.isBusy || manager.isChecking)
                    }
                    DisclosureGroup("Show log", isExpanded: Binding(
                        get: { shownCheckLog == source },
                        set: { shownCheckLog = $0 ? source : nil }
                    )) {
                        ScrollView {
                            Text(details)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 88)
                    }
                    .accessibilityLabel("Show \(source.rawValue) log")
                }
                .font(.caption)
            }
        }
    }

    // MARK: Sections

    @ViewBuilder
    private var extrasSection: some View {
        if !manager.extras.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Apps & tools").font(.subheadline.weight(.semibold))
                    Spacer()
                    if manager.extras.count > 1 {
                        Button("Update \(manager.extras.count) items") { Task { await manager.updateAllExtras() } }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(manager.isBusy)
                    }
                }
                if manager.extras.count > 1 && manager.extras.contains(where: \.needsTerminal) {
                    Text("Some updates open Terminal.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(manager.extras) { item in
                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.title).font(.callout.weight(.medium))
                                    Text("\(item.source.rawValue) · \(item.current) → \(item.latest)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(item.needsTerminal ? "Update in Terminal…" : "Update") {
                                    Task { await manager.updateExtra(item) }
                                }
                                .controlSize(.small)
                                .disabled(manager.isBusy)
                                .help(item.needsTerminal ? "Opens Terminal, since the installer may ask for your password" : "Updates in the background")
                            }
                        }
                    }
                }
                .frame(height: min(CGFloat(manager.extras.count) * 36, 150))
            }
        }
    }

    @ViewBuilder
    private var codexSection: some View {
        if let codex = manager.codex, codex.updateAvailable, let latest = codex.latest {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Codex").font(.callout.weight(.medium))
                        Text("\(codex.current) → \(latest)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(codex.standalone ? "Update Codex" : "Update in Terminal…") { Task { await manager.updateCodex() } }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(manager.isBusy)
                        .help(Codex.installCommand)
                }
                Text(codex.standalone
                     ? "Uses the official Codex installer. No password needed."
                     : codex.path.hasPrefix("/opt/local")
                        ? "Your copy came from MacPorts, which can't update it. This opens Terminal and installs Codex with the official installer. Afterwards run \"sudo port uninstall codex\" so the new copy is the one used."
                        : "Opens Terminal and runs the official Codex installer. If it asks about your Homebrew or npm copy, removing it makes future updates one click.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var notInstalled: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("MacPorts isn't installed yet. I can set it up for you:")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                Task { await manager.installMacPorts() }
            } label: {
                Label("Install MacPorts", systemImage: "arrow.down.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(manager.isBusy)
            Text("Downloads the official installer for your macOS. After you enter your password, it checks the SHA256 and developer signature before installing.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if manager.hasHomebrew {
                Button {
                    Task { await manager.openMigration() }
                } label: {
                    Label("Move my Homebrew packages…", systemImage: "shippingbox")
                        .frame(maxWidth: .infinity)
                }
                .disabled(manager.isBusy)
                Text("Opens Terminal and runs brew2port. It installs MacPorts too, shows you the plan, and asks before changing anything.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Link("Or install MacPorts yourself", destination: URL(string: "https://www.macports.org/install.php")!)
                .font(.caption)
        }
    }

    private var homebrewLeftover: some View {
        VStack(alignment: .leading, spacing: 8) {
            homebrewFormulae
            homebrewOrphans
        }
    }

    @ViewBuilder
    private var homebrewOrphans: some View {
        let orphans = manager.homebrewOrphans
        if !orphans.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top) {
                    Image(systemName: "trash").foregroundStyle(.secondary)
                    Text("Homebrew has \(orphans.count) leftover dependenc\(orphans.count == 1 ? "y" : "ies") nothing uses anymore: \(orphans.prefix(6).joined(separator: ", "))\(orphans.count > 6 ? "…" : "")")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                Button("Clean up Homebrew") { Task { await manager.cleanHomebrew() } }
                    .controlSize(.small)
                    .disabled(manager.isBusy)
                    .help("Runs brew autoremove and brew cleanup. Only removes packages that were installed as dependencies and are no longer needed.")
            }
        }
    }

    @ViewBuilder
    private var homebrewFormulae: some View {
        if let names = manager.homebrewLeftNames, !names.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top) {
                    Image(systemName: "shippingbox").foregroundStyle(.secondary)
                    Text("Still in Homebrew: \(names.map { $0.components(separatedBy: "/").last ?? $0 }.joined(separator: ", "))")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                HStack {
                    Button("Move them…") { Task { await manager.openMigration(formulae: names) } }
                        .help("Install MacPorts versions of what's still in Homebrew")
                    Button("Remove old copies…") { Task { await manager.openRemoval(names) } }
                        .help("Remove the listed Homebrew copies after their MacPorts versions are installed")
                    Button("Keep in Homebrew") { manager.keepInHomebrew(names) }
                        .help("Some tools have no MacPorts port. Keep them in Homebrew and stop reminding me.")
                }
                .controlSize(.small)
                .disabled(manager.isBusy)
            }
        } else if !manager.keptInHomebrew.isEmpty {
            HStack {
                Text("Kept in Homebrew: \(manager.keptInHomebrew.map { $0.components(separatedBy: "/").last ?? $0 }.joined(separator: ", "))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Undo") { manager.forgetKept() }
                    .buttonStyle(.borderless)
                    .font(.caption2)
            }
        }
    }

    private func problemBox(_ text: String) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Text(text)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(12)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                    Button("Dismiss") { manager.dismissProblem() }
                }
                .controlSize(.small)
            }
        } label: {
            Label("Problem", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        }
    }

    private func noticeBox(_ text: String) -> some View {
        HStack(alignment: .top) {
            Image(systemName: "checkmark.circle").foregroundStyle(.green)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button { manager.dismissNotice() } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
        }
    }

    private var outdatedSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("MacPorts · \(manager.outdated.count)").font(.subheadline.weight(.semibold))
                Spacer()
                Button("Upgrade all ports…") { Task { await manager.upgradeAll() } }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(manager.isBusy)
            }
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(manager.outdated) { port in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(port.name).font(.callout.weight(.medium))
                                Text("\(port.current) → \(port.latest)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Upgrade…") { Task { await manager.upgrade(port) } }
                                .controlSize(.small)
                                .disabled(manager.isBusy)
                        }
                    }
                }
            }
            .frame(height: min(CGFloat(manager.outdated.count) * 36, 150))
        }
    }

    @ViewBuilder
    private var staleIndexHint: some View {
        if manager.lastSync == nil || (manager.indexAgeDays ?? 0) >= 3 {
            Text(manager.lastSync == nil
                 ? "Refresh the MacPorts index to check against the latest package list."
                 : "The MacPorts index is \(manager.indexAgeDays ?? 0) days old.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var installedSection: some View {
        DisclosureGroup("Installed (\(manager.requested.count))") {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(manager.requested, id: \.self) { name in
                        Text(name).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(height: min(CGFloat(manager.requested.count) * 18 + 4, 120))
        }
        .font(.subheadline)
    }

    private var actions: some View {
        HStack {
            Button("Refresh MacPorts index…") { Task { await manager.syncAndCheck() } }
                .help("Sync the MacPorts package list (asks for your password), then look for updates")
            Button("Diagnose") { Task { await manager.diagnose() } }
                .help("Run port diagnose")
            Button("Clean up") { Task { await manager.reclaim() } }
                .help("MacPorts: remove old versions, unused downloads and unneeded dependencies (port reclaim)")
        }
        .controlSize(.small)
        .disabled(manager.isBusy)
    }

    @ViewBuilder
    private var logSection: some View {
        if !manager.log.isEmpty {
            DisclosureGroup("Log") {
                ScrollView {
                    Text(manager.log)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 120)
            }
            .font(.subheadline)
        }
    }

    // MARK: Footer

    private var settingsMenu: some View {
        Menu {
            if !sourceToggles.isEmpty {
                Section("Look for updates in") {
                    ForEach(sourceToggles, id: \.key) { item in
                        Toggle(item.label, isOn: Binding(
                            get: { manager.isEnabled(item.key) },
                            set: { manager.setEnabled(item.key, $0) }))
                            .disabled(manager.isBusy || manager.isChecking)
                    }
                }
            }
            Section("Notifications") {
                if manager.isSnoozed, let until = manager.snoozedUntil {
                    Button("Resume (paused until \(until.formatted(date: .abbreviated, time: .shortened)))") {
                        manager.resumeAlerts()
                    }
                } else {
                    Button("Pause for a day") { manager.snoozeAlerts(days: 1) }
                    Button("Pause for a week") { manager.snoozeAlerts(days: 7) }
                }
            }
        } label: {
            Image(systemName: manager.isSnoozed ? "bell.slash" : "gearshape")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Choose what I check, or pause notifications")
    }

    /// Only the sources that exist on this Mac, so the menu isn't full of things that don't apply.
    private var sourceToggles: [(key: String, label: String)] {
        var list: [(key: String, label: String)] = []
        if PortManager.brewPath != nil {
            list.append((ExtraSource.brew.rawValue, "Homebrew tools"))
            list.append((ExtraSource.brewCask.rawValue, "Homebrew apps"))
        }
        if Extras.locate("npm") != nil { list.append((ExtraSource.npm.rawValue, "npm packages")) }
        if Extras.locate("mas") != nil { list.append((ExtraSource.appStore.rawValue, "App Store")) }
        if Codex.locate() != nil { list.append((PortManager.codexKey, "Codex")) }
        return list
    }

    private var footer: some View {
        HStack {
            Toggle("Open at login", isOn: Binding(
                get: { manager.launchAtLogin },
                set: { manager.setLaunchAtLogin($0) }))
                .toggleStyle(.checkbox)
                .font(.caption)
            Spacer()
            settingsMenu
            Link("☕ Buy me a coffee", destination: URL(string: "https://buymeacoffee.com/bypazs")!)
                .font(.caption)
                .help("Support PortCat and brew2port")
            Button("Quit") { NSApp.terminate(nil) }.controlSize(.small)
        }
    }
}
