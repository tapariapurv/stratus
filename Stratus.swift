// Stratus — menu bar app that keeps cloud folders Keep Downloaded or Cloud Only.
// Works with iCloud Drive and every File Provider drive in ~/Library/CloudStorage
// (Google Drive, Dropbox, OneDrive, Box, pCloud, ...). Never deletes files.
import SwiftUI
import ServiceManagement

enum Mode: String, Codable, CaseIterable {
    case keep = "Keep Downloaded", cloud = "Cloud Only"
    var icon: String { self == .keep ? "arrow.down.circle.fill" : "icloud.fill" }
}
struct Rule: Codable, Hashable { var path: String; var mode: Mode }
struct Provider: Hashable {
    let name: String, url: URL
    var path: String { url.resolvingSymlinksInPath().path }
}

let fm = FileManager.default
func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

func findProviders() -> [Provider] {
    let home = fm.homeDirectoryForCurrentUser
    var out: [Provider] = []
    let icloud = home.appending(path: "Library/Mobile Documents/com~apple~CloudDocs")
    if fm.fileExists(atPath: icloud.path) { out.append(.init(name: "iCloud Drive", url: icloud)) }
    let dirs = (try? fm.contentsOfDirectory(at: home.appending(path: "Library/CloudStorage"),
                                           includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
    let pretty = ["GoogleDrive": "Google Drive", "OneDrive": "OneDrive", "Dropbox": "Dropbox", "Box": "Box"]
    for u in dirs {
        let parts = u.lastPathComponent.split(separator: "-", maxSplits: 1).map(String.init)
        let name = pretty[parts[0]] ?? parts[0]
        out.append(.init(name: parts.count > 1 ? "\(name) · \(parts[1])" : name, url: u))
    }
    return out
}

func subfolders(_ u: URL) -> [URL] {
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey]
    return ((try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? [])
        .filter { (try? $0.resourceValues(forKeys: keys)).map { $0.isDirectory == true && $0.isPackage != true } ?? false }
        .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
}

/// Deepest rule that contains `path` — a folder follows the folder above unless it has its own choice.
func owner(_ path: String, _ rules: [Rule]) -> Rule? {
    rules.filter { path == $0.path || path.hasPrefix($0.path + "/") }.max { $0.path.count < $1.path.count }
}

enum Engine {
    static let keys: [URLResourceKey] = [.isRegularFileKey, .ubiquitousItemDownloadingStatusKey, .contentModificationDateKey,
                                         .contentAccessDateKey, .ubiquitousItemIsUploadingKey, .ubiquitousItemIsUploadedKey, .fileSizeKey]
    struct Result { var lines: [String] = []; var freed: Int64 = 0, local: Int64 = 0, total: Int64 = 0; var actions = 0 }

    // ponytail: full metadata walk each pass; switch to FSEvents if huge drives make passes slow.
    static func pass(roots: [String], rules: [Rule], delay: TimeInterval, reserve: Int64) -> Result {
        var r = Result()
        let cutoff = Date().addingTimeInterval(-delay)
        let free = (try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? 0
        var budget = free - reserve // downloads finish later, so spend a running budget
        for root in roots {
            guard let e = fm.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: keys,
                                        options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
                r.lines.append("Lost access to \(root)"); continue
            }
            for case let u as URL in e {
                guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true,
                      let st = v.ubiquitousItemDownloadingStatus else { continue }
                let size = Int64(v.fileSize ?? 0), name = u.lastPathComponent
                var local = st != .notDownloaded
                r.total += size
                switch owner(u.path, rules)?.mode {
                case .cloud?:
                    let last = max(v.contentModificationDate ?? .distantPast, v.contentAccessDate ?? .distantPast)
                    // Only evict files safely in the cloud and untouched for the chosen delay.
                    guard local, last < cutoff, v.ubiquitousItemIsUploading != true, v.ubiquitousItemIsUploaded != false else { break }
                    r.actions += 1
                    if act(u, "evict", fm.evictUbiquitousItem) { local = false; r.freed += size; r.lines.append("Removed download: \(name)") }
                    else { r.lines.append("Couldn't remove download: \(name)") }
                case .keep?:
                    guard !local else { break }
                    r.actions += 1
                    if budget - size <= 0 { r.lines.append("Not enough free space for \(name)") }
                    else if act(u, "materialize", fm.startDownloadingUbiquitousItem) { budget -= size; r.lines.append("Downloading: \(name)") }
                    else { r.lines.append("Couldn't download: \(name)") }
                case nil: break
                }
                if local { r.local += size }
            }
        }
        return r
    }

    /// FileManager API first; fall back to fileproviderctl for providers that don't honour it.
    static func act(_ u: URL, _ verb: String, _ api: (URL) throws -> Void) -> Bool {
        if (try? api(u)) != nil { return true }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/fileproviderctl")
        p.arguments = [verb, u.path]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}

@MainActor final class Store: ObservableObject {
    let d = UserDefaults.standard
    @Published var roots: [String] { didSet { d.set(roots, forKey: "roots"); Task { await run() } } }
    @Published var rules: [Rule] { didSet { d.set(try? JSONEncoder().encode(rules), forKey: "rules") } }
    @Published var paused: Bool { didSet { d.set(paused, forKey: "paused") } }
    @Published var delay: Int { didSet { d.set(delay, forKey: "delay") } }
    @Published var reserveGB: Int { didSet { d.set(reserveGB, forKey: "reserve") } }
    @Published var freed: Int64 { didSet { d.set(freed, forKey: "freed") } }
    @Published var hidden: [String] { didSet { d.set(hidden, forKey: "hidden") } }
    @Published var lastChecked: Date?
    @Published var log: [String] = []
    @Published var busy = false
    @Published var local: Int64 = 0
    @Published var total: Int64 = 0
    @Published var changed = 0
    @Published var loginItem = SMAppService.mainApp.status == .enabled
    let providers = findProviders()
    private var timer: Timer?, again = false, windows: [String: NSWindow] = [:]

    init() {
        roots = d.stringArray(forKey: "roots") ?? []
        rules = d.data(forKey: "rules").flatMap { try? JSONDecoder().decode([Rule].self, from: $0) } ?? []
        paused = d.bool(forKey: "paused")
        delay = d.object(forKey: "delay") as? Int ?? 3600
        reserveGB = d.object(forKey: "reserve") as? Int ?? 10
        freed = Int64(d.integer(forKey: "freed"))
        hidden = d.stringArray(forKey: "hidden") ?? []
        timer = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.run() }
        }
        Task { @MainActor in d.bool(forKey: "onboarded") ? await run() : show("Welcome to Stratus", Welcome(s: self)) }
        if ProcessInfo.processInfo.environment["STRATUS_PANEL_WINDOW"] != nil { show("Panel", Panel(s: self)) } // screenshot aid
    }

    func show<V: View>(_ title: String, _ view: V) {
        let w = windows[title] ?? {
            let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = title; w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: view); w.center()
            windows[title] = w; return w
        }()
        NSApp.activate(ignoringOtherApps: true); w.makeKeyAndOrderFront(nil)
    }

    func finishWelcome(_ picked: Set<String>, login: Bool) {
        if login { setLogin(true) }
        d.set(true, forKey: "onboarded")
        windows["Welcome to Stratus"]?.close()
        roots = providers.map(\.path).filter(picked.contains)
    }

    /// The folder's own choice, or the one it follows from a folder above.
    func mode(_ path: String) -> (mode: Mode?, inherited: Bool) {
        if let r = rules.first(where: { $0.path == path }) { return (r.mode, false) }
        return (owner(path, rules)?.mode, true)
    }

    func set(_ path: String, _ m: Mode?) {
        rules.removeAll { $0.path == path }
        if let m { rules.append(.init(path: path, mode: m)) }
        Task { await run() }
    }

    func run() async {
        if busy { again = true; return }
        guard !roots.isEmpty else { local = 0; total = 0; return }
        busy = true
        let roots = roots, rules = paused ? [] : rules, delay = TimeInterval(delay), reserve = Int64(reserveGB) << 30
        let r = await Task.detached(priority: .utility) { Engine.pass(roots: roots, rules: rules, delay: delay, reserve: reserve) }.value
        freed += r.freed; lastChecked = Date(); local = r.local; total = r.total; changed = r.actions
        let t = Date().formatted(date: .abbreviated, time: .shortened)
        log = Array((r.lines.reversed().map { "\(t)  \($0)" } + log).prefix(300))
        busy = false
        if again { again = false; await run() }
    }

    func label(_ path: String) -> String {
        providers.first { $0.path == path }?.name ?? URL(fileURLWithPath: path).lastPathComponent
    }

    /// Drive name plus the path inside it, e.g. "Google Drive · me@x.com/My Drive/Photos".
    func pretty(_ path: String) -> String {
        if let p = providers.first(where: { path == $0.path || path.hasPrefix($0.path + "/") }) { return p.name + path.dropFirst(p.path.count) }
        return path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }

    func addOther() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.directoryURL = providers.first?.url
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let u = panel.url else { return }
        let path = u.resolvingSymlinksInPath().path
        let inCloud = providers.contains { path == $0.path || path.hasPrefix($0.path + "/") }
            || (try? u.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true
        if !inCloud { log.insert("Not stored in the cloud: \(path)", at: 0); return }
        if roots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return } // already covered
        roots.append(path)
    }

    func setLogin(_ on: Bool) {
        do { try on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }
        catch { log.insert("Open at login failed: \(error.localizedDescription)", at: 0) }
        loginItem = SMAppService.mainApp.status == .enabled
    }
}

// MARK: - Menu bar panel

struct Panel: View {
    @ObservedObject var s: Store
    var status: (icon: String, color: Color, text: String) {
        if s.busy { return ("arrow.triangle.2.circlepath", .blue, "Checking folders…") }
        if s.paused { return ("pause.circle.fill", .orange, "Paused. Your choices are kept.") }
        if s.rules.isEmpty { return ("checkmark.circle.fill", .green, "Pick Keep Downloaded or Cloud Only on any folder") }
        if s.changed > 0 { return ("clock.fill", .blue, "Updated \(s.changed) files") }
        return ("checkmark.circle.fill", .green, "Everything matches your choices")
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "icloud.fill").font(.system(size: 28)).foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Stratus").font(.title3.bold())
                    Text(s.busy && s.total == 0 ? "Measuring folders…" : "\(bytes(s.local)) of \(bytes(s.total)) on this Mac").foregroundStyle(.secondary)
                }
                Spacer()
                Button { s.paused.toggle(); Task { await s.run() } } label: { Image(systemName: s.paused ? "play.fill" : "pause.fill") }
                    .help(s.paused ? "Resume" : "Pause: leave every folder as it is for now").foregroundStyle(.secondary)
                Button { s.show("Stratus Settings", SettingsView(s: s)) } label: { Image(systemName: "gearshape.fill") }
                    .help("Open Settings").foregroundStyle(.secondary)
            }.buttonStyle(.borderless).font(.title3).padding(14)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if s.roots.isEmpty {
                        Text("No drives yet. Choose some in Settings › Folders.").foregroundStyle(.secondary).padding()
                    }
                    if !s.roots.isEmpty && s.roots.allSatisfy(s.hidden.contains) { Text("Every folder is hidden from the menu bar.").foregroundStyle(.secondary).padding() }
                    ForEach(s.roots.filter { !s.hidden.contains($0) }, id: \.self) { FolderRow(s: s, url: URL(fileURLWithPath: $0), name: s.label($0), depth: 0) }
                }.padding(.vertical, 6)
            }.frame(height: 400)
            Divider()
            HStack(spacing: 8) {
                Image(systemName: status.icon).foregroundStyle(status.color)
                Text(status.text).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("Apply Now") { Task { await s.run() } }.disabled(s.busy)
                    .help("Check every folder now and remove downloads that are waiting")
            }.padding(12)
        }.frame(width: 400)
    }
}

struct FolderRow: View {
    @ObservedObject var s: Store
    let url: URL, name: String, depth: Int
    @State private var open = false
    @State private var kids: [URL]?
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { open.toggle(); if open, kids == nil { kids = subfolders(url) } } label: {
                    Image(systemName: "chevron.right").rotationEffect(.degrees(open ? 90 : 0)).frame(width: 14)
                }.buttonStyle(.plain).foregroundStyle(.secondary)
                Image(systemName: depth == 0 ? "icloud.fill" : "folder.fill").foregroundStyle(.blue)
                Text(name).lineLimit(1).truncationMode(.middle)
                Spacer()
                ModeMenu(s: s, path: url.path)
            }
            .padding(.leading, CGFloat(depth) * 16 + 10).padding(.trailing, 12).padding(.vertical, 5)
            if open, let kids {
                ForEach(kids, id: \.self) { FolderRow(s: s, url: $0, name: $0.lastPathComponent, depth: depth + 1) }
            }
        }
    }
}

struct ModeMenu: View {
    @ObservedObject var s: Store
    let path: String
    var body: some View {
        let m = s.mode(path)
        Menu {
            Button { s.set(path, nil) } label: { Label("Automatic", systemImage: "cloud") }
            ForEach(Mode.allCases, id: \.self) { mode in Button { s.set(path, mode) } label: { Label(mode.rawValue, systemImage: mode.icon) } }
        } label: {
            Label(m.mode?.rawValue ?? "Auto", systemImage: m.mode?.icon ?? "cloud")
        }
        .menuStyle(.borderlessButton).fixedSize().opacity(m.inherited && m.mode != nil ? 0.55 : 1)
        .help(m.inherited && m.mode != nil ? "Follows the folder above"
              : m.mode == .keep ? "Always on this Mac, even offline."
              : m.mode == .cloud ? "Stays in the cloud. Downloads are removed to save space." : "Automatic: macOS decides")
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var s: Store
    var body: some View {
        TabView {
            Form {
                Section { Toggle("Open Stratus at login", isOn: Binding(get: { s.loginItem }, set: s.setLogin)) }
                Section { Toggle("Pause Stratus", isOn: $s.paused) } footer: {
                    Text("While paused, nothing is removed or downloaded. Your choices are kept.")
                }
                Section {
                    Picker("Remove downloads", selection: $s.delay) {
                        Text("Right away").tag(0); Text("After 5 minutes").tag(300); Text("After 1 hour").tag(3600)
                        Text("After 1 day").tag(86400); Text("After 1 week").tag(604800)
                    }
                } header: { Text("Cloud Only folders") } footer: {
                    Text("Opening a Cloud Only file downloads it. Stratus removes that download once you haven't used it for this long. Files still uploading are never removed.")
                }
                Section { Stepper("Always leave \(s.reserveGB) GB free", value: $s.reserveGB, in: 1...500) } header: {
                    Text("Keep Downloaded folders")
                } footer: { Text("Downloads wait if they would leave less free space than this.") }
                Section {
                    LabeledContent("Space freed so far", value: bytes(s.freed))
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                }
            }.formStyle(.grouped).toggleStyle(.switch).tabItem { Text("General") }
            Form {
                Section {
                    ForEach(s.roots, id: \.self) { root in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 10) {
                                Image(systemName: "icloud.fill").foregroundStyle(.blue)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(s.label(root))
                                    Text(root.replacingOccurrences(of: NSHomeDirectory(), with: "~")).font(.caption)
                                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                }
                                Spacer()
                                ModeMenu(s: s, path: root)
                                Button("Remove") { s.roots.removeAll { $0 == root } }
                            }
                            Toggle("Show in menu bar", isOn: Binding(get: { !s.hidden.contains(root) },
                                                                    set: { on in on ? s.hidden.removeAll { $0 == root } : s.hidden.append(root) }))
                                .toggleStyle(.checkbox).padding(.leading, 26)
                        }
                    }
                    Menu("Add Folder…") {
                        ForEach(s.providers.filter { !s.roots.contains($0.path) }, id: \.self) { p in Button(p.name) { s.roots.append(p.path) } }
                        Divider()
                        Button("Other Folder…") { s.addOther() }
                    }.fixedSize()
                } header: { Text("Folders Stratus can manage") } footer: {
                    Text("Add iCloud Drive, Google Drive, OneDrive, Dropbox, or any folder stored in them. A folder hidden from the menu bar is still managed in the background.")
                }
                Section {
                    if s.rules.isEmpty { Text("No choices yet. Every folder is Automatic.").foregroundStyle(.secondary) }
                    ForEach(s.rules, id: \.path) { r in
                        HStack { Text(s.pretty(r.path)).lineLimit(1).truncationMode(.middle); Spacer(); ModeMenu(s: s, path: r.path) }
                    }
                } header: { Text("Your choices") }
            }.formStyle(.grouped).tabItem { Text("Folders") }
            Form {
                Section {
                    if s.log.isEmpty { Text("Nothing yet. Downloads Stratus removes or fetches show up here.").foregroundStyle(.secondary) }
                    ForEach(Array(s.log.prefix(200).enumerated()), id: \.offset) { Text($0.element).font(.callout) }
                } header: { Text("Recent activity") } footer: {
                    if let t = s.lastChecked { Text("Last checked \(t.formatted(date: .omitted, time: .shortened)).") }
                }
            }.formStyle(.grouped).tabItem { Text("Activity") }
        }.frame(width: 520, height: 560)
    }
}

// MARK: - Welcome

struct Welcome: View {
    @ObservedObject var s: Store
    @State private var picked: Set<String> = []
    @State private var login = true
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "icloud.fill").font(.system(size: 52)).foregroundStyle(.blue)
            Text("Welcome to Stratus").font(.title.bold())
            Text("Choose what stays on this Mac. Stratus only changes which files are downloaded. It never deletes anything.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 8) {
                if s.providers.isEmpty { Text("No cloud drives found yet. You can add them later in Settings.").foregroundStyle(.secondary) }
                ForEach(s.providers, id: \.self) { p in
                    Toggle(p.name, isOn: Binding(get: { picked.contains(p.path) },
                                                 set: { if $0 { picked.insert(p.path) } else { picked.remove(p.path) } }))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            Toggle("Open Stratus at login", isOn: $login).frame(maxWidth: .infinity, alignment: .leading)
            Button("Get Started") { s.finishWelcome(picked, login: login) }
                .keyboardShortcut(.defaultAction).controlSize(.large).buttonStyle(.borderedProminent)
            Text("Then click the cloud in the menu bar and pick Keep Downloaded or Cloud Only on any folder.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(28).frame(width: 440)
        .onAppear { picked = Set(s.providers.map(\.path)) }
    }
}

@main struct Stratus: App {
    @StateObject var store = Store()
    var body: some Scene {
        MenuBarExtra { Panel(s: store) } label: {
            Image(systemName: store.paused ? "pause.circle" : store.busy ? "arrow.triangle.2.circlepath.icloud" : "icloud")
        }.menuBarExtraStyle(.window)
    }
}
