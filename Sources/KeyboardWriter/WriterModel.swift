import AppKit
import WriterCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class WriterModel: ObservableObject {
    enum Phase: Equatable {
        case setup
        case preparing
        case flashing
        case finished
        case failed(String)
    }

    /// Where the firmware comes from.
    enum Source: Equatable, Sendable {
        /// A CI firmware .zip, or a folder of .uf2 files.
        case file(URL)
        /// A build published by the config repo, downloaded when flashing starts.
        case build(Build)
    }

    let targets: Targets
    /// The config repo whose builds are offered, as "owner/name".
    private(set) var repo = UserDefaults.standard.string(forKey: "repo") ?? Builds.defaultRepo

    @Published private(set) var keyboard: Keyboard
    /// Names of the devices to flash (all of them unless some are clicked off).
    @Published private(set) var selected: Set<String>
    /// Turned on by itself when the firmware has a settings reset due (and
    /// off again when it no longer has), but the person has the last word.
    @Published var reset = false { didSet { resetIsForBuild = false } }
    private var resetIsForBuild = false
    @Published var source: Source? { didSet { checkResets() } }
    /// The reset tags the chosen build contains that a selected device hasn't had.
    @Published private(set) var resetsDue: [ResetTag] = []
    private var resetTags: [ResetTag] = []
    /// Whether a build contains a reset tag's commit ("<tag>...<build>"), as
    /// GitHub answered; that never changes, so it is remembered between launches.
    private var contained = UserDefaults.standard.dictionary(forKey: "contained") as? [String: Bool] ?? [:] {
        didSet { UserDefaults.standard.set(contained, forKey: "contained") }
    }
    private var resetCheck: Task<Void, Never>?
    /// The config repo's builds, newest first (empty until they have loaded).
    @Published private(set) var builds: [Build] = []
    /// Why the list may be missing newer builds (from GitHub's releases page,
    /// or the last list that loaded), or why there is no list.
    @Published private(set) var buildsProblem: String?
    @Published private(set) var loadingBuilds = false
    /// Whether the list offers branches' builds as well as main's. Remembered
    /// between launches; changing it picks the newest build it shows.
    @Published var showBranches = UserDefaults.standard.object(forKey: "showBranches") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(showBranches, forKey: "showBranches")
            pickNewestBuild()
        }
    }
    /// The builds the list offers, newest first.
    var shownBuilds: [Build] { Builds.shown(builds, branches: showBranches) }

    @Published private(set) var phase: Phase = .setup
    @Published private(set) var plan: [Step] = []
    @Published private(set) var current = 0
    @Published private(set) var status: StepStatus = .waiting

    /// A newer release of this app, when there is one.
    @Published private(set) var update: AppRelease?
    @Published private(set) var updating = false
    @Published private(set) var updateProblem: String?

    private var roots = Drives.volumes
    private(set) var pretendDrives = false
    private var task: Task<Void, Never>?
    private var startWhenShown = false
    /// False once the person (or smoke.sh) has said which firmware to use.
    private var sourceIsDefault = true
    /// When the list of builds was last asked for.
    private var buildsAsked = Date.distantPast

    init() {
        targets = CommandLine.arguments.contains("--volumes") ? .pretend : Self.loadTargets()
        keyboard = targets.keyboards[0]
        selected = Set(targets.keyboards[0].devices.map(\.name))
        readArguments()
        if sourceIsDefault { loadBuilds() }
        checkForUpdate()
    }

    /// targets.json is copied into the .app by build.sh; from `swift run` it is read from the repo.
    private static func loadTargets() -> Targets {
        let inRepo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("targets.json")
        let url = Bundle.main.url(forResource: "targets", withExtension: "json") ?? inRepo
        do {
            return try Targets.load(from: url)
        } catch {
            fatalError("Can't read \(url.path): \(error)")
        }
    }

    /// For smoke.sh: start already set up, against pretend drives.
    private func readArguments() {
        var arguments = CommandLine.arguments.dropFirst().makeIterator()
        while let argument = arguments.next() {
            switch argument {
            case "--keyboard":
                if let id = arguments.next(), let match = targets.keyboards.first(where: { $0.id == id }) {
                    choose(match)
                }
            case "--firmware":
                if let path = arguments.next() {
                    use(.file(URL(fileURLWithPath: path)))
                }
            case "--repo":
                if let name = arguments.next() { repo = name }
            case "--leave-out":
                if let name = arguments.next() { selected.remove(name) }
            case "--reset": reset = true
            case "--start": startWhenShown = true
            case "--volumes":
                if let path = arguments.next() {
                    let folder = URL(fileURLWithPath: path).resolvingSymlinksInPath()
                    guard !Drives.volumes.contains(where: { $0.resolvingSymlinksInPath().path == folder.path }) else {
                        fatalError("--volumes is for pretend drives, not the real \(folder.path)")
                    }
                    roots = [folder]
                    pretendDrives = true
                }
            default: break
            }
        }
    }

    // MARK: Setting up

    func choose(_ keyboard: Keyboard) {
        self.keyboard = keyboard
        selected = Set(keyboard.devices.map(\.name))
        checkResets()
    }

    func toggle(_ device: Device) {
        if selected.contains(device.name) {
            selected.remove(device.name)
        } else {
            selected.insert(device.name)
        }
        checkResets()
    }

    var canStart: Bool { source != nil && !selected.isEmpty && !updating }

    func use(_ source: Source) {
        self.source = source
        sourceIsDefault = false
    }

    /// Asks the config repo for its builds and reset tags. Until the person
    /// chooses something themselves, the newest build shown is the one used.
    /// A refresh also moves on to the newest build, unless a file was chosen.
    func loadBuilds(refresh: Bool = false) {
        guard !loadingBuilds else { return }
        loadingBuilds = true
        buildsAsked = Date()
        let repo = repo
        let sourceBefore = source
        Task {
            defer { loadingBuilds = false }
            do {
                let list = try await Builds.list(repo: repo)
                builds = list.builds
                buildsProblem = list.note
                // Without them nothing is due, as before there were any.
                if let tags = try? await Builds.resetTags(repo: repo) { resetTags = tags }
                checkResets()
                // Not over a choice made, or a flash started, while it loaded.
                guard phase == .setup, source == sourceBefore else { return }
                if sourceIsDefault, let build = shownBuilds.first {
                    source = .build(build)
                } else if refresh {
                    pickNewestBuild()
                }
            } catch {
                buildsProblem = error.localizedDescription
            }
        }
    }

    /// The refresh button, and Flash Something Else.
    func refresh() {
        loadBuilds(refresh: true)
        checkForUpdate()
    }

    /// Switching back to the app looks for new builds too, but leaves a chosen
    /// one chosen. Not more than every ten minutes: GitHub allows 60 requests
    /// an hour without a login, shared by everything on the network, and the
    /// list takes two or more.
    func becameActive() {
        guard phase == .setup, !pretendDrives, Date().timeIntervalSince(buildsAsked) > 600 else { return }
        loadBuilds()
    }

    /// The newest shown build, unless the firmware is a file.
    private func pickNewestBuild() {
        if case .file? = source, !sourceIsDefault { return }
        if let build = shownBuilds.first { source = .build(build) }
    }

    // MARK: Settings resets due

    /// The reset tags a device has had, remembered between launches.
    private func resetsDone(_ device: Device) -> Set<String> {
        let done = UserDefaults.standard.dictionary(forKey: "resetsDone") as? [String: [String]] ?? [:]
        return Set(done["\(keyboard.id)/\(device.name)"] ?? [])
    }

    private func recordResets(_ tags: [ResetTag], for devices: [Device]) {
        guard !tags.isEmpty else { return }
        var done = UserDefaults.standard.dictionary(forKey: "resetsDone") as? [String: [String]] ?? [:]
        for device in devices {
            let key = "\(keyboard.id)/\(device.name)"
            done[key] = Array(Set(done[key] ?? []).union(tags.map(\.name))).sorted()
        }
        UserDefaults.standard.set(done, forKey: "resetsDone")
    }

    /// Works out `resetsDue` for the chosen build, asking GitHub whether its
    /// history has each tag a selected device hasn't had.
    private func checkResets() {
        resetCheck?.cancel()
        let devices = keyboard.devices.filter { selected.contains($0.name) }
        let tags = resetTags.filter { tag in devices.contains { !resetsDone($0).contains(tag.name) } }
        guard case .build(let build)? = source, let commit = build.commit, !tags.isEmpty else {
            return showResets([])
        }
        let repo = repo
        resetCheck = Task {
            var due: [ResetTag] = []
            for tag in tags {
                let key = "\(tag.commit)...\(commit)"
                if contained[key] == nil {
                    // A failed check counts as not due, and is asked again next time.
                    guard let answer = try? await Builds.contains(tag.commit, build: commit, repo: repo) else { continue }
                    contained[key] = answer
                }
                if contained[key] == true { due.append(tag) }
            }
            guard !Task.isCancelled else { return }
            showResets(due)
        }
    }

    private func showResets(_ due: [ResetTag]) {
        let changed = due != resetsDue
        resetsDue = due
        if !due.isEmpty {
            // Only when it changes, so turning it off sticks.
            if changed {
                reset = true
                resetIsForBuild = true
            }
        } else if resetIsForBuild {
            reset = false
        }
    }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.message = "Choose the firmware .zip from a build, or a folder of .uf2 files"
        panel.allowedContentTypes = [.zip, .folder]
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            use(.file(url))
        }
    }

    // MARK: Updating the app

    /// The running app, when it is a released build in a folder it can replace itself in.
    private var updatableBundle: URL? {
        let bundle = Bundle.main.bundleURL
        guard !pretendDrives,
            bundle.pathExtension == "app",
            let version = runningVersion, !version.isLocalBuild,
            FileManager.default.isWritableFile(atPath: bundle.deletingLastPathComponent().path)
        else { return nil }
        return bundle
    }

    private var runningVersion: AppVersion? {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap(AppVersion.init)
    }

    /// Asks GitHub for a newer release, at launch and with each refresh of the builds;
    /// a failed check leaves things as they were.
    func checkForUpdate() {
        guard updatableBundle != nil, !updating, let running = runningVersion else { return }
        Task {
            if let newer = try? await AppUpdates.newer(than: running) { update = newer }
        }
    }

    func installUpdate() {
        guard let update, !updating, phase == .setup,
            let bundle = updatableBundle, let identifier = Bundle.main.bundleIdentifier
        else { return }
        updating = true
        updateProblem = nil
        Task {
            do {
                try await Task.detached {
                    try await AppUpdates.install(update, replacing: bundle, bundleIdentifier: identifier)
                }.value
                try AppUpdates.relaunch(bundle)
                NSApp.terminate(nil)
            } catch {
                updateProblem = error.localizedDescription
                updating = false
            }
        }
    }

    // MARK: Flashing

    var step: Step? { plan.indices.contains(current) ? plan[current] : nil }

    func shown() {
        if startWhenShown {
            startWhenShown = false
            start()
        }
    }

    func start() {
        guard let source, canStart else { return }
        let keyboard = keyboard, selected = selected, reset = reset
        resetsFlashed = reset ? resetsDue : []
        plan = []
        current = 0
        phase = .preparing
        task = Task {
            do {
                // Downloading and unzipping take a while, so keep them off the main thread.
                let plan = try await Task.detached { () async throws -> [Step] in
                    let firmware: URL
                    switch source {
                    case .file(let url): firmware = url
                    case .build(let build): firmware = try await Builds.download(build)
                    }
                    return try Firmware.plan(
                        keyboard: keyboard, only: selected, reset: reset, files: Firmware.unpack(firmware))
                }.value
                guard !Task.isCancelled else { return }
                self.plan = plan
                await run(from: 0)
            } catch {
                fail(error)
            }
        }
    }

    /// After a failure: carry on from the step that failed.
    func retry() {
        guard step != nil else { return start() }
        task = Task { await run(from: current) }
    }

    func stop() {
        task?.cancel()
        task = nil
        plan = []
        current = 0
        phase = .setup
    }

    /// From the finished view: back to the start, with the newest builds.
    func flashSomethingElse() {
        stop()
        // Pretend drives (tests) have no use for the real builds.
        if !pretendDrives { refresh() }
    }

    /// The reset tags the flash under way clears, recorded once it finishes.
    private var resetsFlashed: [ResetTag] = []

    private func run(from first: Int) async {
        phase = .flashing
        do {
            for index in plan.indices.dropFirst(first) {
                current = index
                status = .waiting
                try await flash(
                    plan[index], roots: roots, boards: targets.boards,
                    // With pretend drives, leave any real keyboard on USB alone.
                    ports: pretendDrives ? nil : USBSerialPorts()
                ) { [weak self] status in
                    await self?.update(status)
                }
            }
            // Pretend drives (tests) leave this Mac's record alone.
            if !pretendDrives {
                recordResets(resetsFlashed, for: plan.filter { $0.kind == .settingsReset }.map(\.device))
            }
            phase = .finished
        } catch is CancellationError {
            // stop() has already gone back to the start
        } catch {
            fail(error)
        }
    }

    private func update(_ status: StepStatus) {
        self.status = status
    }

    private func fail(_ error: Error) {
        guard !Task.isCancelled else { return }
        phase = .failed(error.localizedDescription)
    }

    // MARK: For the views

    enum DeviceProgress {
        case off, waiting, next, done
    }

    func progress(of device: Device) -> DeviceProgress {
        let steps = plan.filter { $0.device == device }
        guard let last = steps.last else { return .off }
        if phase == .finished || last.id < current { return .done }
        return steps.contains { $0.id == current } ? .next : .waiting
    }

    func boardLabel(_ board: String) -> String { targets.boards[board]?.label ?? board }
}
