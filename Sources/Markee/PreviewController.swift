import SwiftUI
import WebKit
import UniformTypeIdentifiers
import MarkeeKit

/// Discrete zoom rungs, browser-style. Zoom commands only ever land the
/// page on one of these values.
let zoomSteps: [Double] = [0.5, 0.67, 0.8, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

enum ZoomDirection {
    case `in`, out
}

/// Step `current` one rung along `zoomSteps`. Off-ladder inputs snap to the
/// nearest rung first; the result is clamped at the array bounds.
func nextZoom(from current: Double, direction: ZoomDirection) -> Double {
    let nearest = zoomSteps.indices.min(by: {
        abs(zoomSteps[$0] - current) < abs(zoomSteps[$1] - current)
    }) ?? 0
    switch direction {
    case .in:
        return zoomSteps[min(nearest + 1, zoomSteps.count - 1)]
    case .out:
        return zoomSteps[max(nearest - 1, 0)]
    }
}

struct OutlineEntry: Identifiable, Hashable {
    let id: String        // heading slug / anchor
    let level: Int        // 1..6
    let title: String
    let line: Int?        // 0-indexed source line; nil if JS didn't supply one
}

@MainActor
final class PreviewController: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate {
    enum SidebarMode { case outline, files }
    @Published var sidebarMode: SidebarMode = .outline {
        didSet { if sidebarMode == .files && oldValue != .files { workspace.refreshIfStale() } }
    }

    @Published var outline: [OutlineEntry] = []
    @Published var errorBanner: String? = nil {
        didSet {
            guard let errorBanner, errorBanner != oldValue else { return }
            announce(errorBanner)
        }
    }
    @Published var showOutline: Bool = false
    @Published var currentHeadingID: String? = nil
    @Published var showFindBar: Bool = false
    @Published var findQuery: String = ""
    @Published var findNotFound: Bool = false
    @Published var findCurrent: Int = 0
    @Published var findTotal: Int = 0   // -1 = total unknown (fallback path)
    @Published var pinState = WindowPinState()
    @Published var docWords: Int = 0
    @Published var docMinutes: Int = 0
    @Published var statsPillVisible: Bool = false
    private var statsHideWork: DispatchWorkItem?
    @Published var showSearchPalette: Bool = false
    @Published var searchQuery: String = "" { didSet { scheduleSearch() } }
    @Published var searchResults: [WorkspaceSearch.Result] = [] { didSet { searchSelection = 0 } }
    @Published private(set) var searchSelection: Int = 0
    private var searchWork: DispatchWorkItem?
    private let searchQueue = DispatchQueue(label: "com.markee.search", qos: .userInitiated)

    let webView: MarkeeWebView
    let bundleHandler: BundleSchemeHandler
    let docHandler: DocSchemeHandler

    @Published private(set) var fileURL: URL
    let workspace: WorkspaceModel
    private(set) var watcher: FileWatcher?
    private var lastGoodSource: String = ""
    private var templateLoaded = false
    private var pendingRender: String?
    /// What the live page last rendered; nil once the page is fresh or a
    /// render failed, so the next one always goes through.
    private var lastRendered: RenderInputs?
    /// The wiki index the live page holds; nil for a fresh page (or after a
    /// failed render), so the next render sends it in full. Renders omit it
    /// while unchanged: it can run to ~0.5 MB at the walk's file cap.
    private var pageWikiIndex: [String: String]?

    private struct RenderInputs: Equatable {
        let source: String
        let fileName: String
        let docBase: String
        let wikiIndex: [String: String]
    }
    private var didApplyInitialPin = false
    private var indexPopulated = false
    // Applies pinState to the NSWindow; mutate pinState first, then call update.
    private lazy var pinController = WindowPinController(
        windowProvider: { [weak self] in self?.webView.window })

    /// - Parameters:
    ///   - webRoot: override for the bundle's `web/` directory (tests only —
    ///     the xctest host bundle has none).
    ///   - appBundleURL: the bundle whose files are never Quick-Editable
    ///     (tests only; the xctest host isn't the app).
    ///   - suddenTermination: tests only; observes the disable/enable calls.
    ///   - workspaceClock: tests only; the workspace walk's freshness clock.
    init(fileURL: URL, webRoot: URL? = nil, appBundleURL: URL = Bundle.main.bundleURL,
         suddenTermination: SuddenTerminationGuard = SuddenTerminationGuard(),
         workspaceClock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.fileURL = fileURL
        self.documentURL = fileURL.standardizedFileURL
        self.suddenTermination = suddenTermination
        self.bundleHandler = webRoot.map(BundleSchemeHandler.init(webRoot:)) ?? BundleSchemeHandler()
        self.workspace = WorkspaceModel(documentURL: fileURL, now: workspaceClock)
        self.docHandler = DocSchemeHandler(docRoot: workspace.root)

        let config = WKWebViewConfiguration()
        let prefs = WKPreferences()
        let pagePrefs = WKWebpagePreferences()
        pagePrefs.allowsContentJavaScript = true
        config.defaultWebpagePreferences = pagePrefs
        config.preferences = prefs

        let userContent = WKUserContentController()
        config.userContentController = userContent

        // Register both scheme handlers BEFORE creating the webView
        config.setURLSchemeHandler(bundleHandler, forURLScheme: BundleSchemeHandler.scheme)
        config.setURLSchemeHandler(docHandler, forURLScheme: DocSchemeHandler.scheme)

        self.webView = MarkeeWebView(frame: .zero, configuration: config)
        self.history = NavigationHistory(initial: fileURL)
        self.appBundleURL = appBundleURL
        super.init()

        if SettingsStore.shared.defaultFloatOnTop {
            self.pinState.floatOnTop = true
        }

        self.webView.controller = self
        Self.live.add(self)
        self.workspace.onIndexUpdated = { [weak self] in self?.reRenderForIndexIfNeeded() }

        userContent.add(WeakScriptMessageHandler(target: self), name: "markee")
        self.webView.navigationDelegate = self
        self.webView.allowsBackForwardNavigationGestures = false

        loadTemplate()
        startWatching()
        loadFromDisk(reason: "initial")
        registerCommands()
        UsageTracker.shared.recordDocumentOpened(fileURL)
    }

    // MARK: - Menu command routing

    /// Menu commands are posted to every window over NotificationCenter; only
    /// the key window's controller acts, and that guard lives here once. The
    /// two `broadcasts` deliberately reach every window (each re-applies the
    /// shared zoom / settings to its own page).
    private func registerCommands() {
        let keyWindowCommands: [(Notification.Name, (PreviewController) -> Void)] = [
            (.toggleOutline, { $0.toggleOutline() }),
            (.exportHTML, { $0.exportHTML() }),
            (.exportPDF, { $0.exportPDF() }),
            (.printPreview, { $0.printPreview() }),
            (.openInEditor, { $0.openInEditor(atLine: $0.currentHeadingLine()) }),
            (.quickEdit, { $0.performQuickEditCommand() }),
            (.findInPreview, { $0.showFindBar = true }),
            (.useSelectionForFind, { $0.useSelectionForFind() }),
            (.findNext, { $0.findNextOrReveal(backwards: false) }),
            (.findPrevious, { $0.findNextOrReveal(backwards: true) }),
            (.zoomIn, { $0.changeZoom { nextZoom(from: $0, direction: .in) } }),
            (.zoomOut, { $0.changeZoom { nextZoom(from: $0, direction: .out) } }),
            (.zoomReset, { $0.changeZoom { _ in 1.0 } }),
            (.reloadFile, { $0.reload() }),
            (.copyMarkdownSource, { $0.copyMarkdownSource() }),
            (.copyReflowedMarkdown, { $0.copyReflowedMarkdown() }),
            (.copyRenderedText, { $0.copyRenderedText() }),
            (.revealInFinder, { $0.revealInFinder() }),
            (.toggleFloatOnTop, { $0.updatePin { $0.toggleFloatOnTop() } }),
            (.toggleAllSpaces, { $0.updatePin { $0.toggleAllSpaces() } }),
            (.toggleFollowActive, { $0.updatePin { $0.toggleFollowActive() } }),
            (.toggleGhostMode, { $0.updatePin { $0.toggleGhostMode() } }),
            (.navigateBack, { $0.goBack() }),
            (.navigateForward, { $0.goForward() }),
            (.openFolder, { $0.chooseWorkspaceFolder() }),
            (.searchPalette, { $0.openSearchPalette() }),
        ]
        let broadcasts: [(Notification.Name, (PreviewController) -> Void)] = [
            (.zoomDidChange, { $0.applyZoom() }),
            (.settingsDidChange, { $0.applySettings() }),
        ]
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, keyWindowOnly: Bool, _ action: @escaping (PreviewController) -> Void) {
            // Block observers aren't removed by removeObserver(self): keep the
            // tokens for deinit, and capture weakly so they don't retain us.
            observerTokens.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !keyWindowOnly || self.webView.window?.isKeyWindow == true else { return }
                    action(self)
                }
            })
        }
        for (name, action) in keyWindowCommands { observe(name, keyWindowOnly: true, action) }
        for (name, action) in broadcasts { observe(name, keyWindowOnly: false, action) }
    }
    private var observerTokens: [NSObjectProtocol] = []

    /// Navigate the current window to a file picked in the tree.
    func openFromTree(_ url: URL) {
        pushAndNavigate(to: url, fragment: "")
    }

    private func chooseWorkspaceFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Set Workspace"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard canSetWorkspaceRoot(url) else {
            errorBanner = "\(fileURL.lastPathComponent) isn't inside \(url.lastPathComponent) — choose a folder that contains it."
            return
        }
        guard setWorkspaceRoot(url) else { return }
        sidebarMode = .files
        showOutline = true
    }

    /// Whether `folder` contains the open document, the one requirement for a
    /// workspace root.
    func canSetWorkspaceRoot(_ folder: URL) -> Bool {
        let rootPath = folder.standardizedFileURL.path
        return fileURL.standardizedFileURL.path.hasPrefix(rootPath == "/" ? "/" : rootPath + "/")
    }

    /// Re-root the workspace at `folder`, which must contain the open document
    /// (its `<base href>` and the sandbox are both relative to the root).
    /// Re-renders now with an empty wiki index, then again once the new index
    /// lands, so links never resolve against the previous root. False (and
    /// nothing changes) if the user keeps an unsaved Quick Edit.
    @discardableResult
    func setWorkspaceRoot(_ folder: URL) -> Bool {
        guard canSetWorkspaceRoot(folder), confirmDiscardQuickEdit() else { return false }
        workspace.setRoot(folder)
        docHandler.setDocRoot(workspace.root)
        indexPopulated = false
        loadFromDisk(reason: "open-folder")
        return true
    }

    /// Not private only so tests can open the palette (the ⌘P command).
    func openSearchPalette() {
        workspace.refreshIfStale()
        showSearchPalette = true
    }

    private func scheduleSearch() {
        searchWork?.cancel()
        let query = searchQuery
        let files = workspace.markdownFiles
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else {
            searchResults = []; return
        }
        let work = DispatchWorkItem { [weak self] in
            let results = WorkspaceSearch.search(query: query, files: files)
            DispatchQueue.main.async {
                // A slower, older search must not overwrite newer results (Return
                // would then open the wrong file), nor repopulate a closed palette.
                guard let self, self.showSearchPalette, self.searchQuery == query else { return }
                self.searchResults = results
            }
        }
        searchWork = work
        searchQueue.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    func moveSearchSelection(by delta: Int) {
        searchSelection = WorkspaceSearch.movedSelection(searchSelection, by: delta, count: searchResults.count)
    }

    func chooseSelectedSearchResult() {
        guard searchResults.indices.contains(searchSelection) else { return }
        chooseSearchResult(searchResults[searchSelection])
    }

    /// `navigate` asks about an open edit only once the target reads; Keep
    /// Editing leaves the palette open with the query intact.
    func chooseSearchResult(_ result: WorkspaceSearch.Result) {
        guard pushAndNavigate(to: result.url, fragment: "") != .keptEditing else { return }
        showSearchPalette = false
        searchQuery = ""
        searchResults = []
    }

    deinit {
        watcher?.cancel()
        observerTokens.forEach(NotificationCenter.default.removeObserver)
    }

    /// Re-render the current document the first time the workspace index
    /// populates, so wiki-links in the initially-shown doc resolve. Guarded so
    /// later refreshes (Files tab / palette open) never re-render what the user
    /// is reading.
    private func reRenderForIndexIfNeeded() {
        guard !indexPopulated, !workspace.wikiIndex.isEmpty else { return }
        indexPopulated = true
        // Not a disk change, so no notice: the re-render that closes the edit
        // carries the index.
        if quickEdit.open { return }
        loadFromDisk(reason: "index-ready")
    }

    // MARK: - Template load

    private func loadTemplate() {
        // Load via the bundle scheme so relative <link>/<script> resolve correctly
        var components = URLComponents()
        components.scheme = BundleSchemeHandler.scheme
        components.host = "app"
        components.path = "/template.html"
        guard let url = components.url else { return }
        expectsTemplateLoad = true
        webView.load(URLRequest(url: url))
    }

    /// Set only by `loadTemplate`. Any other main-frame load of the template
    /// (a document's `<meta http-equiv=refresh>`, `location.reload()`) would
    /// wipe the page and, via the `ready` recovery, re-render the same
    /// document and re-arm itself.
    private var expectsTemplateLoad = false

    // MARK: - File watching

    private func startWatching() {
        watcher?.cancel()
        // A replaced watcher's callbacks can already be queued on main.
        watchGeneration += 1
        let generation = watchGeneration
        let name = fileURL.lastPathComponent
        watcher = FileWatcher(url: fileURL, onMissing: { [weak self] in
            guard let self, self.watchGeneration == generation else { return }
            // Cleared by the next successful load if the file comes back.
            self.errorBanner = Self.missingBanner(name)
        }, onChange: { [weak self] in
            guard let self, self.watchGeneration == generation else { return }
            let ownWrite = self.consumeSelfWrite()
            defer { self.onWatcherChange?(ownWrite) }
            if self.quickEdit.open {
                if !ownWrite { self.noticeDiskChangeDuringEdit() }
                return
            }
            // A touch, an xattr write or the event for our own Quick Edit
            // save (already rendered) leaves nothing new to show.
            let rendered = self.loadFromDisk(reason: "fs-change", skipIfUnchanged: true)
            if rendered && !ownWrite { UsageTracker.shared.recordRerender() }
        })
    }

    private var watchGeneration = 0

    private static func missingBanner(_ name: String) -> String {
        "\(name) was moved or deleted. Markee will reload it if it reappears."
    }

    /// Bytes Markee itself last wrote (task toggle, Quick Edit save): the
    /// watcher event they cause re-renders but isn't a "re-render watched",
    /// and raises no "disk changed" notice during an open edit.
    private var lastSelfWrite: Data?

    /// Whether the file still holds exactly the bytes Markee last wrote.
    /// One comparison per write: any later event is an outside change.
    private func consumeSelfWrite() -> Bool {
        guard let written = lastSelfWrite else { return false }
        lastSelfWrite = nil
        return (try? Data(contentsOf: fileURL.resolvingSymlinksInPath())) == written
    }

    @discardableResult
    private func loadFromDisk(reason: String, skipIfUnchanged: Bool = false) -> Bool {
        refreshCanQuickEdit()
        guard let source = readCurrentFile() else { return false }
        self.errorBanner = nil
        self.lastGoodSource = source
        return render(source: source, skipIfUnchanged: skipIfUnchanged)
    }

    /// Read the open file (encoding-tolerant), or show why not and return nil.
    private func readCurrentFile() -> String? {
        do {
            return try readFileWithFallback(at: fileURL)
        } catch {
            errorBanner = "Couldn't read \(fileURL.lastPathComponent): \(error.localizedDescription)"
            return nil
        }
    }

    /// Call `window.markee.<function>(args…)` if the page exposes it. Every
    /// argument is JSON-encoded, so no string or payload can break out of the
    /// call expression.
    private func callJS(_ function: String, _ args: Any...,
                        completion: (@MainActor @Sendable (Any?, Error?) -> Void)? = nil) {
        onJSCall?(function, args)
        if jsResult != nil || jsError != nil {
            completion?(jsResult?(function) ?? nil, jsError?(function))
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: args, options: [.fragmentsAllowed]),
              let list = String(data: data, encoding: .utf8) else { return }
        let argList = String(list.dropFirst().dropLast())   // strip the array brackets
        let fn = "window.markee && window.markee.\(function)"
        webView.evaluateJavaScript("(\(fn)) ? \(fn)(\(argList)) : null;", completionHandler: completion)
    }

    // MARK: - Render

    /// Returns false only when `skipIfUnchanged` found the page already
    /// showing exactly these inputs.
    @discardableResult
    private func render(source: String, skipIfUnchanged: Bool = false) -> Bool {
        if !templateLoaded {
            pendingRender = source
            return true
        }
        adoptRootIfOutside()
        let inputs = RenderInputs(source: source, fileName: fileURL.lastPathComponent,
                                  docBase: WorkspaceModel.docBase(for: fileURL, root: workspace.root),
                                  wikiIndex: workspace.wikiIndex)
        if skipIfUnchanged, inputs == lastRendered, !pendingNavigated, pendingScrollTo.isEmpty {
            return false
        }
        lastRendered = inputs
        var payload: [String: Any] = [
            "source": inputs.source,
            "fileName": inputs.fileName,
            "docBase": inputs.docBase,
            "readOnly": false
        ]
        if inputs.wikiIndex != pageWikiIndex {
            payload["wikiIndex"] = inputs.wikiIndex
            pageWikiIndex = inputs.wikiIndex
        }
        if pendingNavigated {
            payload["navigated"] = true
            pendingNavigated = false
        }
        if !pendingScrollTo.isEmpty {
            payload["scrollTo"] = pendingScrollTo
            pendingScrollTo = ""
        }
        callJS("render", payload) { [weak self] _, err in
            if let err {
                self?.lastRendered = nil
                self?.pageWikiIndex = nil
                self?.errorBanner = "Render error: \(err.localizedDescription)"
            }
        }
        return true
    }

    /// The root must contain the shown file: its `<base href>`, wiki-links and
    /// the `markee-doc` sandbox are relative to it. A file outside it (moved
    /// out of the workspace, or reached by Back/Forward after such a move)
    /// re-infers the root as a freshly opened window would. Only a render
    /// does this, so a page held by an open Quick Edit keeps the root its
    /// links were built against until the edit closes.
    private func adoptRootIfOutside() {
        guard !WorkspaceModel.contains(fileURL, root: workspace.root) else { return }
        workspace.setRoot(WorkspaceModel.inferRoot(for: fileURL))
        docHandler.setDocRoot(workspace.root)
        indexPopulated = false
    }

    // MARK: - Commands

    private func toggleOutline() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
            showOutline.toggle()
        }
    }

    /// ⌘G / ⇧⌘G — with no query yet, just reveal the find bar (like ⌘F);
    /// otherwise step through matches with the last query, bar visible or not.
    /// macOS WKWebView has no find UI: the FindBar drives the JS engine
    /// (window.markee.find), which paints matches with the CSS Custom Highlight
    /// API and reports the counter back over the bridge.
    private func findNextOrReveal(backwards: Bool) {
        if findQuery.isEmpty {
            showFindBar = true
        } else {
            runFind(backwards: backwards)
        }
    }

    /// ⌘R — manually re-read and re-render the file. Same path the file
    /// watcher drives; a fallback for the rare save the watcher misses.
    func reload() {
        guard confirmDiscardQuickEdit() else { return }
        if !templateLoaded && !recentContentCrashes.isEmpty {
            recentContentCrashes = []
            reloadTemplateAndRerender()
            return
        }
        loadFromDisk(reason: "manual")
    }

    /// Write arbitrary text to the general pasteboard and confirm via the
    /// in-page toast. Backs the code-block copy button and heading copy-link
    /// (JS posts {kind: "copyText", text, note}).
    func copyTextToPasteboard(_ text: String, note: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        callJS("toast", note)
    }

    /// Reveal the word-count pill, then fade it after a few idle seconds. Each
    /// new render resets the timer so it stays visible during active editing.
    private func showStatsPillBriefly() {
        statsHideWork?.cancel()
        statsPillVisible = true
        let work = DispatchWorkItem { [weak self] in
            self?.statsPillVisible = false
        }
        statsHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }

    /// ⌘⇧C — copy the file's raw Markdown to the clipboard. Reads fresh from
    /// disk via the renderer's read path so the clipboard never holds a stale
    /// snapshot. Public so MarkeeWebView's context menu can call it directly.
    func copyMarkdownSource() {
        guard let source = readCurrentFile() else { return }
        setPasteboardString(source)
    }

    /// Shared pasteboard writer for the copy actions.
    private func setPasteboardString(_ s: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(s, forType: .string)
    }

    /// ⌥⌘C — copy the file's Markdown with soft-wrapped paragraphs unwrapped
    /// (syntax preserved). Reads fresh from disk, reflows in JS. Public so
    /// MarkeeWebView's context menu can call it directly.
    func copyReflowedMarkdown() {
        guard let source = readCurrentFile() else { return }
        callJS("reflow", source) { [weak self] result, error in
            guard let self else { return }
            if let text = result as? String, error == nil {
                self.setPasteboardString(text)
            } else {
                self.errorBanner = "Couldn't reflow Markdown."
            }
        }
    }

    /// ⌥⇧⌘C — copy the rendered content as flowing plain text (syntax stripped).
    /// Reads the live DOM. Public so MarkeeWebView's context menu can call it.
    func copyRenderedText() {
        callJS("renderedText") { [weak self] result, error in
            guard let self else { return }
            if let text = result as? String, error == nil {
                self.setPasteboardString(text)
            } else {
                self.errorBanner = "Couldn't copy rendered text."
            }
        }
    }

    /// ⌘⇧R — reveal the current file in Finder. Public so MarkeeWebView's
    /// context menu can call it directly.
    func revealInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
    }

    /// The banner appears without taking focus, so VoiceOver would never
    /// read it on its own.
    private func announce(_ text: String) {
        if let onAnnounce { onAnnounce(text); return }
        guard let window = webView.window ?? NSApp.mainWindow else { return }
        NSAccessibility.post(element: window, notification: .announcementRequested,
                             userInfo: [.announcement: text,
                                        .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// ⌘E — Use Selection for Find: seed the find bar (and the shared find
    /// pasteboard, so other apps' ⌘G sees it too) from the page's selection.
    func useSelectionForFind() {
        callJS("selectedText") { [weak self] result, _ in
            self?.seedFind(fromSelection: result as? String ?? "")
        }
    }

    func seedFind(fromSelection selection: String) {
        let text = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        findPasteboard.clearContents()
        findPasteboard.setString(text, forType: .string)
        // A mounted FindBar searches on its own query change; a fresh one
        // doesn't (onChange never fires for the initial value), nor does an
        // unchanged query (a re-render may have cleared its highlights).
        let barSearches = showFindBar && findQuery != text
        findQuery = text
        showFindBar = true
        if !barSearches { runFind(backwards: false) }
    }

    func findNext() { runFind(backwards: false) }
    func findPrevious() { runFind(backwards: true) }

    func closeFind() {
        showFindBar = false
        findNotFound = false
        findCurrent = 0
        findTotal = 0
        callJS("clearFind")
    }

    private func runFind(backwards: Bool) {
        guard !findQuery.isEmpty else {
            findNotFound = false; findCurrent = 0; findTotal = 0
            callJS("clearFind")
            return
        }
        callJS("find", findQuery, ["backwards": backwards])
    }

    // MARK: - Zoom

    /// UserDefaults key for the single, global zoom level (shared across all
    /// windows and remembered across launches).
    private static let zoomDefaultsKey = "MarkeeZoomLevel"

    private static var storedZoom: Double {
        get { UserDefaults.standard.object(forKey: zoomDefaultsKey) as? Double ?? 1.0 }
        set { UserDefaults.standard.set(newValue, forKey: zoomDefaultsKey) }
    }

    /// Compute + persist a new zoom level, then broadcast so every open
    /// window re-applies it (the zoom command itself is key-window only).
    private func changeZoom(_ transform: (Double) -> Double) {
        Self.storedZoom = transform(Self.storedZoom)
        NotificationCenter.default.post(name: .zoomDidChange, object: nil)
    }

    /// Push the stored zoom level into this window's WebView.
    private func applyZoom() {
        callJS("setZoom", Self.storedZoom)
    }

    /// Push current settings into this window's WebView. Mirrors applyZoom():
    /// a no-op until JS is ready, and re-run from the `ready` handler so a window
    /// opened after a change still receives it.
    private func applySettings() {
        callJS("applySettings", SettingsStore.shared.payload())
    }

    /// Apply the pin state seeded in init (e.g. from MarkeeDefaultFloatOnTop) to
    /// the NSWindow once it exists. Seeding `pinState` alone only drives the menu
    /// checkmark; the window level is owned by `pinController`, which needs the
    /// attached window. `configureWindow` calls this on first attach (and every
    /// becomeKey), so it's guarded to run exactly once — and only after the window
    /// is available, so an early nil-window call doesn't mark it done prematurely.
    func applyInitialPinStateIfNeeded() {
        guard !didApplyInitialPin, webView.window != nil else { return }
        didApplyInitialPin = true
        pinController.update(pinState)
    }

    // MARK: - Window pinning

    /// Mutate the pin state, then apply it to the window.
    private func updatePin(_ change: (inout WindowPinState) -> Void) {
        change(&pinState)
        pinController.update(pinState)
    }

    /// Looks up the source line of the currently-active heading, if any.
    func currentHeadingLine() -> Int? {
        guard let id = currentHeadingID else { return nil }
        return outline.first(where: { $0.id == id })?.line
    }

    /// Launch the user's external editor at `line` (0-indexed) in the current file.
    /// Pass `nil` to open without a line target.
    func openInEditor(atLine line: Int?) {
        EditorLauncher.open(file: fileURL, line: line) { [weak self] result in
            if case .failure(let err) = result { self?.errorBanner = err.message }
        }
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        receiveBridgeMessage(name: message.name, isMainFrame: message.frameInfo.isMainFrame,
                             frameURL: message.frameInfo.request.url, body: message.body)
    }

    /// The bridge's trust check, taking the sending frame as plain values so
    /// tests never fabricate WebKit objects (a hand-made WKFrameInfo crashes
    /// in its dealloc on macOS 26). Only the template's own main frame may
    /// drive the bridge (task write-back, clipboard, navigation) — never an
    /// iframe or a foreign page.
    func receiveBridgeMessage(name: String, isMainFrame: Bool, frameURL: URL?, body: Any) {
        guard name == "markee",
              isMainFrame,
              frameURL.map(NavigationPolicy.isTemplate) == true,
              let decoded = BridgeMessage(body: body) else { return }
        handle(decoded)
    }

    private func handle(_ message: BridgeMessage) {
        switch message {
        case .ready:
            if templateLoaded {
                // Something reloaded the template behind our back: the fresh
                // page is blank and holds no edit (it never posts editState).
                quickEdit = QuickEditState()
                pendingRender = sourceForFreshPage()
            }
            templateLoaded = true
            lastRendered = nil
            pageWikiIndex = nil
            if let pending = pendingRender {
                pendingRender = nil
                render(source: pending)
            }
            // Load-bearing: a window opened after another window changed zoom
            // never received that .zoomDidChange broadcast, and a broadcast
            // that arrived before this page's JS was ready was a silent no-op.
            // Re-reading the persisted level here covers both cases.
            applyZoom()
            applySettings()
        case .outline(let items):
            outline = items
        case .error(let text):
            // The next load clears the banner, so it must not be skipped.
            lastRendered = nil
            errorBanner = text
        case .taskToggle(let line, let checked):
            toggleTask(atLine: line, checked: checked)
        case .scrollSection(let id):
            if id != currentHeadingID { currentHeadingID = id }
        case .copyText(let text, let note):
            copyTextToPasteboard(text, note: note)
        case .docStats(let words, let minutes):
            docWords = words
            docMinutes = minutes
            showStatsPillBriefly()
        case .findResult(let current, let total):
            findCurrent = current
            findTotal = total
            findNotFound = (total == 0 && current == 0)
        case .navigate(let path, let fragment, let newWindow):
            handleNavigate(path: path, fragment: fragment, newWindow: newWindow)
        case .blockEdit(let start, let end, let original, let replacement):
            // A save that arrives after the edit closed (a repeated ⌘↩ racing
            // the first save's resolve) would apply the same edit twice.
            guard quickEdit.open else { return }
            saveBlockEdit(start: start, end: end, original: original, replacement: replacement)
        case .editState(let open, let dirty, let focused):
            updateQuickEditState(QuickEditState(open: open, dirty: dirty, focused: focused))
        case .contextBlock(let label, let editable, let line):
            lastContextBlock = QuickEditContextBlock(label: label, editable: editable, line: line)
        case .discardRequest:
            guard quickEdit.open else { return }
            discardQuickEditOnEscape()
        }
    }

    /// Flip a single `[ ]`/`[x]` bracket on the given 0-indexed line in the file.
    /// Re-reads the file first and bails unless the line is still a task item
    /// identical (mark aside) to that line of `lastGoodSource`, the text last
    /// sent to the page (its `data-line`s come from it, give or take one
    /// render in flight) — the only protection against clobbering a
    /// concurrent edit in another editor, and the one that matters while a
    /// Quick Edit pauses re-renders and leaves those lines stale. A drift bail
    /// re-renders from disk so the checkbox the click already flipped snaps
    /// back; while a Quick Edit is open only that box is reset and the page's
    /// notice raised, and closing the edit re-renders. Refusals where nothing on disk changed
    /// (permissions, encoding, a failed write) never raise that notice.
    private func toggleTask(atLine line: Int, checked: Bool) {
        defer { refreshCanQuickEdit() }
        let rendered = lastGoodSource
        switch writeBack({ TaskToggle.toggledText($0, matching: rendered, line: line, checked: checked) }) {
        case .ok:
            // The page flipped the box itself, so it no longer shows the last
            // render: the watcher's event must render even if the bytes match.
            lastRendered = nil
            if checked { UsageTracker.shared.recordBoxChecked() }
        case .drifted:
            if quickEdit.open { noticeDiskChangeDuringEdit() }
            undoTaskClick(line: line, checked: checked, reason: "task-toggle-bail")
        case .encoding:
            undoTaskClick(line: line, checked: checked, reason: "task-toggle-encoding")
        case .readOnly:
            undoTaskClick(line: line, checked: checked, reason: "task-toggle-read-only")
            errorBanner = "Can't toggle task: \(fileURL.lastPathComponent) is read-only."
        case .missing:
            undoTaskClick(line: line, checked: checked, reason: "task-toggle-missing")
            errorBanner = "Can't toggle task: \(fileURL.lastPathComponent) was moved or deleted."
        case .failed(let error):
            undoTaskClick(line: line, checked: checked, reason: "task-toggle-failed")
            errorBanner = "Failed to toggle task: \(error.localizedDescription)"
        }
    }

    /// Snap a refused click's checkbox back. With an edit open a re-render
    /// would take the edit with it, so only the box with the `data-line` the
    /// click posted is reset.
    private func undoTaskClick(line: Int, checked: Bool, reason: String) {
        if quickEdit.open {
            callJS("setTaskChecked", line, !checked)
        } else {
            loadFromDisk(reason: reason)
        }
    }

    private enum WriteBackOutcome {
        case ok, drifted, readOnly, missing, encoding
        case failed(Error)
    }

    /// The one write path into the user's file (task toggle, Quick Edit save):
    /// re-checks writability, re-reads, applies `transform` (nil = the text
    /// drifted), re-encodes in the detected encoding/BOM and writes through
    /// symlinks, keeping xattrs, mode and hard links. `beforeWrite` runs only once the write is certain to
    /// be attempted.
    private func writeBack(beforeWrite: () -> Void = {},
                           _ transform: (String) -> String?) -> WriteBackOutcome {
        // Write through symlinks: replacing the link itself would turn it
        // into a regular file and leave the real target unchanged.
        let target = fileURL.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: target.path) else { return .missing }
        // Replacing the file would succeed even for a read-only file in a
        // writable folder, so permissions are re-checked rather than left to the write.
        guard isFileWritable else { return .readOnly }
        do {
            let decoded = try readDecodedFile(at: target)
            guard let newText = transform(decoded.text) else { return .drifted }
            guard let data = decoded.encode(newText) else { return .encoding }
            beforeWrite()
            try writeFile(data, target)
            lastSelfWrite = data
            return .ok
        } catch {
            return .failed(error)
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel); return
        }
        let decision = NavigationPolicy.decide(
            url: url,
            isMainFrame: navigationAction.targetFrame?.isMainFrame ?? true,
            isLinkActivated: navigationAction.navigationType == .linkActivated)
        switch decision {
        case .allow:
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            if isMainFrame, NavigationPolicy.isTemplate(url), !expectsTemplateLoad,
               !NavigationPolicy.isSameDocument(url, webView.url) {
                break
            }
            if isMainFrame { expectsTemplateLoad = false }
            decisionHandler(.allow); return
        case .cancel:
            break
        case .openExternally(let external):
            NSWorkspace.shared.open(external)
        case .openWorkspaceFile(let path):
            openWorkspaceFile(path: path)
        case .blockedScheme(let scheme):
            self.errorBanner = "Blocked link with unsupported scheme: \(scheme)"
        }
        decisionHandler(.cancel)
    }

    /// A clicked link to a non-Markdown file inside the workspace: open viewable
    /// types in their default app, reveal anything else in Finder.
    private func openWorkspaceFile(path: String) {
        guard let target = resolveSandboxed(root: workspace.root, requestPath: path) else {
            errorBanner = "Link points outside the workspace folder."
            return
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir) else {
            errorBanner = "File not found: \(target.lastPathComponent)"
            return
        }
        if isDir.boolValue { return }
        if NavigationPolicy.isSafeToOpen(target) {
            NSWorkspace.shared.open(target)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([target])
        }
    }

    /// The template is the only page the main frame may hold, so a commit of
    /// anything else means the policy above was bypassed: restore the preview.
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard let url = webView.url, !NavigationPolicy.isTemplate(url) else { return }
        reloadTemplateAndRerender()
    }

    /// WebContent crashed or was killed (memory pressure): the page is gone and
    /// later renders would silently no-op, so rebuild it — but a document that
    /// crashes it every time must not reload forever.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        let now = Date()
        recentContentCrashes = recentContentCrashes.filter { now.timeIntervalSince($0) < 60 } + [now]
        guard recentContentCrashes.count <= Self.maxContentCrashesPerMinute else {
            templateLoaded = false        // page is dead; ⌘R rebuilds it
            quickEdit = QuickEditState()  // its text died with the page
            errorBanner = "The preview keeps crashing on \(fileURL.lastPathComponent). Press ⌘R to try again."
            return
        }
        reloadTemplateAndRerender()
    }
    private static let maxContentCrashesPerMinute = 3
    private var recentContentCrashes: [Date] = []

    private func reloadTemplateAndRerender() {
        templateLoaded = false
        // The fresh page has no edit and never posts editState open:false.
        quickEdit = QuickEditState()
        pendingRender = sourceForFreshPage()
        loadTemplate()
    }

    /// The file may have changed while the old page was dead or paused (the
    /// watcher's renders went nowhere), so a fresh page shows what's on disk now.
    private func sourceForFreshPage() -> String? {
        if let fresh = readCurrentFile() {
            lastGoodSource = fresh
            return fresh
        }
        return lastGoodSource.isEmpty ? nil : lastGoodSource
    }

    // MARK: - In-window navigation

    private(set) var history: NavigationHistory
    private var pendingScrollTo: String = ""
    private var pendingNavigated: Bool = false

    /// Resolve a markee-doc path within the workspace root and either open a new
    /// window or navigate the current one. Out-of-root paths are rejected.
    private func handleNavigate(path rawPath: String, fragment: String, newWindow: Bool) {
        // JS sends `URL.pathname`, which is still percent-encoded.
        let path = rawPath.removingPercentEncoding ?? rawPath
        guard resolveSandboxed(root: workspace.root, requestPath: path) != nil else {
            errorBanner = "Link points outside the workspace folder."
            return
        }
        // Address the file through the (unresolved) workspace root rather than
        // the symlink-resolved sandbox result, so docBase, the file-tree
        // highlight and history dedupe keep matching when the root itself is
        // reached through a symlink.
        let target = workspace.root.appendingPathComponent(
            String(path.drop(while: { $0 == "/" }))).standardizedFileURL
        guard MarkdownFile.hasMarkdownExtension(target) else {
            openWorkspaceFile(path: path)
            return
        }
        guard FileManager.default.fileExists(atPath: target.path) else {
            errorBanner = "File not found: \(target.lastPathComponent)"
            return
        }
        if newWindow {
            NSDocumentController.shared.openDocument(
                withContentsOf: target, display: true, completionHandler: { _, _, _ in })
            return
        }
        pushAndNavigate(to: target, fragment: fragment)
    }

    private enum NavigationOutcome { case navigated, unreadable, keptEditing }

    /// A forward navigation (link, tree, search result): record it, then go.
    @discardableResult
    private func pushAndNavigate(to url: URL, fragment: String) -> NavigationOutcome {
        var next = history
        next.push(url)
        return navigate(to: url, fragment: fragment, history: next)
    }

    /// Retarget the window's document identity to `url` and re-render. Used by
    /// link clicks (push) and the back/forward commands (no push). The target
    /// is read first: an unreadable one leaves the window, its history and
    /// any open edit as they were, rather than retitling the old page. Only
    /// then is the user asked about an open edit, and only after that are
    /// history, `fileURL` and the watcher committed. Callers pass the new
    /// history as a value and never ask themselves.
    @discardableResult
    private func navigate(to url: URL, fragment: String, history next: NavigationHistory) -> NavigationOutcome {
        let firstRead: String
        do {
            firstRead = try readFileWithFallback(at: url)
        } catch {
            errorBanner = "Couldn't read \(url.lastPathComponent): \(error.localizedDescription)"
            return .unreadable
        }
        guard confirmDiscardQuickEdit() else { return .keptEditing }
        history = next
        self.fileURL = url
        lastSelfWrite = nil
        self.pendingScrollTo = fragment
        self.pendingNavigated = true
        // Keep AppKit's window proxy honest with the navigated document.
        webView.window?.representedURL = url
        startWatching()                       // cancels old watcher, watches new file
        // Read again now the watcher is armed: the discard alert can stay up
        // while the target is saved, and the new watcher never sees that.
        let source = (try? readFileWithFallback(at: url)) ?? firstRead
        UsageTracker.shared.recordDocumentOpened(url)
        refreshCanQuickEdit()
        errorBanner = nil
        lastGoodSource = source
        render(source: source)
        objectWillChange.send()               // refresh history-button enablement
        return .navigated
    }

    // MARK: - Following a renamed document

    /// The window's NSDocument file as SwiftUI last reported it. `fileURL` is
    /// what the window shows; the two differ after in-window navigation.
    private(set) var documentURL: URL
    /// Tests only: 0 decides at once.
    var renameFollowDelay: TimeInterval = 0.3
    /// Tests only: the file-system queries behind the follow decision.
    var renameFileSystem = RenameFollow.FileSystem.live
    private var pendingRenameFollow: (from: URL, work: DispatchWorkItem)?

    /// SwiftUI reported the document at a new URL (a rename or move). The
    /// window follows only if it was showing that document; the decision waits
    /// a moment so an atomic save's old path can reappear first.
    func documentMoved(to newURL: URL) {
        let moved = newURL.standardizedFileURL
        let previous = documentURL
        documentURL = moved
        if RenameFollow.samePath(moved, previous) { return }
        let pending = pendingRenameFollow
        pending?.work.cancel()
        pendingRenameFollow = nil
        let from: URL
        if RenameFollow.samePath(fileURL, previous) {
            from = previous
        } else if let pending, RenameFollow.samePath(fileURL, pending.from) {
            from = pending.from
        } else {
            return
        }
        let decide = { [weak self] in
            guard let self else { return }
            self.pendingRenameFollow = nil
            guard RenameFollow.samePath(self.fileURL, from), RenameFollow.samePath(self.documentURL, moved),
                  RenameFollow.shouldFollow(from: from, to: moved, fs: self.renameFileSystem) else { return }
            self.retarget(from: from, to: moved)
        }
        guard renameFollowDelay > 0 else { decide(); return }
        let work = DispatchWorkItem(block: decide)
        pendingRenameFollow = (from, work)
        DispatchQueue.main.asyncAfter(deadline: .now() + renameFollowDelay, execute: work)
    }

    /// Show the same document at its new path. Never `navigate`: no discard
    /// prompt, history push, scroll reset or "documents previewed" count, and
    /// an open Quick Edit stays open (its save then writes to the new path).
    private func retarget(from old: URL, to moved: URL) {
        let oldName = fileURL.lastPathComponent
        let url = respelledThroughRoot(moved)
        history = history.replacing(old, with: url)
        fileURL = url
        lastSelfWrite = nil
        webView.window?.representedURL = url
        startWatching()
        if errorBanner == Self.missingBanner(oldName) { errorBanner = nil }
        refreshCanQuickEdit()
        objectWillChange.send()
        // Same bytes, so not a re-render watched; with an edit open the page
        // keeps the edit and nothing re-renders.
        if !quickEdit.open { loadFromDisk(reason: "renamed") }
    }

    /// A file still under the workspace root is re-spelled through the root
    /// (docBase and the tree compare raw paths). One moved out of it keeps
    /// its URL; the next render re-infers the root (`adoptRootIfOutside`).
    private func respelledThroughRoot(_ moved: URL) -> URL {
        let rootPath = workspace.root.resolvingSymlinksInPath().standardizedFileURL.path
        let filePath = RenameFollow.pathKey(moved)
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        guard filePath.hasPrefix(prefix) else { return moved }
        workspace.rebuild()
        return workspace.root.appendingPathComponent(String(filePath.dropFirst(prefix.count))).standardizedFileURL
    }

    var canGoBack: Bool { history.canGoBack }
    var canGoForward: Bool { history.canGoForward }

    func goBack() {
        var next = history
        guard let url = next.back() else { return }
        navigate(to: url, fragment: "", history: next)
    }
    func goForward() {
        var next = history
        guard let url = next.forward() else { return }
        navigate(to: url, fragment: "", history: next)
    }

    // MARK: - Quick Edit

    @Published private(set) var quickEdit = QuickEditState() {
        didSet { suddenTermination.setHeld(quickEdit.needsDiscardConfirmation) }
    }
    private let suddenTermination: SuddenTerminationGuard
    @Published private(set) var canQuickEdit = false
    /// The main-menu item (⌘↩'s only route) stays enabled while an edit is
    /// open, so one refused for permissions can still be saved once fixed.
    var quickEditMenuEnabled: Bool { canQuickEdit || quickEdit.open }
    /// Tests only: observes every handled watcher event, after it is handled,
    /// with whether it was Markee's own write.
    var onWatcherChange: ((Bool) -> Void)?
    /// Tests only: observes every `callJS`.
    var onJSCall: ((String, [Any]) -> Void)?
    /// Tests only: answers `callJS` in place of the page.
    var jsResult: ((String) -> Any?)?
    /// Tests only: fails `callJS` in place of the page (nil: no error).
    var jsError: ((String) -> Error?)?
    /// Tests only: replaces the VoiceOver announcement.
    var onAnnounce: ((String) -> Void)?
    /// The system find pasteboard ⌘E writes; a private one in tests.
    var findPasteboard = NSPasteboard(name: .find)
    /// Tests only: the write primitive behind `writeBack`.
    var writeFile: (Data, URL) throws -> Void = writePreservingMetadata
    private(set) var lastContextBlock: QuickEditContextBlock?
    /// Every open window's controller, for the quit check. Weak: no removal.
    static let live = NSHashTable<PreviewController>.weakObjects()
    /// Tests only: replaces the discard alert.
    var discardPrompt: (() -> Bool)?

    /// One prompt per window with an unsaved Quick Edit; Keep Editing in any
    /// of them stops at that window and returns false.
    static func confirmDiscardAllQuickEdits() -> Bool {
        live.allObjects.allSatisfy { $0.confirmDiscardQuickEdit() }
    }

    /// Before leaving the document: true to proceed. Asks only when the open
    /// edit has unsaved changes; Discard closes it here so a nested guard on
    /// the same path doesn't ask twice.
    func confirmDiscardQuickEdit() -> Bool {
        guard quickEdit.needsDiscardConfirmation else {
            // A clean edit closes silently; closing it here too keeps the
            // page's own editState(open: false) from rendering a second time
            // after the navigation or reload that follows.
            if quickEdit.open {
                quickEdit = QuickEditState()
                callJS("cancelQuickEdit")
            }
            return true
        }
        guard askToDiscard() else { return false }
        // Cleared first so the page's closing editState doesn't re-render on
        // top of the navigation or reload that follows.
        quickEdit = QuickEditState()
        callJS("cancelQuickEdit")
        return true
    }

    /// Esc in the editor: a clean edit closes at once; a dirty one asks first,
    /// like close/navigate/quit, and Keep Editing hands the keyboard back.
    /// Cleared before the page closes, so the reload here is the only one;
    /// it brings in any disk change paused while the edit was open.
    private func discardQuickEditOnEscape() {
        guard !askingToDiscard else { return }
        if quickEdit.needsDiscardConfirmation, !askToDiscard() {
            callJS("focusQuickEdit")
            return
        }
        quickEdit = QuickEditState()
        callJS("cancelQuickEdit")
        loadFromDisk(reason: "quick-edit-discarded")
    }

    /// Set while the discard prompt is up, so an Esc that reaches the page
    /// before the alert takes focus can't stack a second prompt.
    private var askingToDiscard = false

    private func askToDiscard() -> Bool {
        guard !askingToDiscard else { return false }
        askingToDiscard = true
        defer { askingToDiscard = false }
        webView.window?.makeKeyAndOrderFront(nil)
        if let discardPrompt { return discardPrompt() }
        return Self.runDiscardAlert(fileName: fileURL.lastPathComponent)
    }

    static let discardResponse = NSApplication.ModalResponse.alertSecondButtonReturn

    /// Keep Editing is the Return default; Discard is destructive and takes ⌘D.
    static func makeDiscardAlert(fileName: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Discard your unsaved edit?"
        alert.informativeText = "Your changes to \u{201C}\(fileName)\u{201D} haven\u{2019}t been saved and will be lost."
        alert.addButton(withTitle: "Keep Editing")
        let discard = alert.addButton(withTitle: "Discard Changes")
        discard.hasDestructiveAction = true
        discard.keyEquivalent = "d"
        discard.keyEquivalentModifierMask = .command
        return alert
    }

    private static func runDiscardAlert(fileName: String) -> Bool {
        let alert = makeDiscardAlert(fileName: fileName)
        // A button takes one key equivalent and Return is Keep Editing's;
        // NSAlert binds Esc only to a button titled "Cancel", so map it here.
        let escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            switch DiscardAlertKey.decide(keyCode: event.keyCode, isARepeat: event.isARepeat,
                                          inAlert: event.window === alert.window) {
            case .passThrough: return event
            case .swallow: return nil
            case .stop(let response):
                NSApp.stopModal(withCode: response)
                return nil
            }
        }
        defer { escape.map(NSEvent.removeMonitor) }
        return alert.runModal() == discardResponse
    }

    enum DiscardAlertKey: Equatable {
        case passThrough
        case swallow
        case stop(NSApplication.ModalResponse)

        /// Esc means Keep Editing; the held Esc that raised the alert must
        /// not dismiss it.
        static func decide(keyCode: UInt16, isARepeat: Bool, inAlert: Bool) -> DiscardAlertKey {
            guard keyCode == 53, inAlert else { return .passThrough }
            return isARepeat ? .swallow : .stop(.alertFirstButtonReturn)
        }
    }

    /// The block under the right-click, consumed by the menu it opened.
    func takeContextBlock() -> QuickEditContextBlock? {
        defer { lastContextBlock = nil }
        return lastContextBlock
    }

    func beginQuickEditFromContextMenu() {
        guard isFileWritable else { return }
        callJS("beginQuickEdit", lastGoodSource, "context")
    }

    private lazy var closeGuard = WindowCloseGuard { [weak self] in
        self?.confirmDiscardQuickEdit() ?? true
    }

    func guardClose(of window: NSWindow) {
        closeGuard.install(on: window)
    }

    private var quickEditNoticedDiskChange = false

    /// Writable on disk (file, and its folder unless hard linked), and not the
    /// read-only bundled support doc (opened from the signed app bundle,
    /// which the `readOnly` payload flag doesn't cover).
    var isFileWritable: Bool {
        let target = fileURL.resolvingSymlinksInPath()
        let bundlePath = appBundleURL.resolvingSymlinksInPath().path
        guard !target.path.hasPrefix(bundlePath == "/" ? "/" : bundlePath + "/") else { return false }
        // Unless the file is rewritten in place, the write swaps in a file
        // made beside it, so the folder must be writable too.
        let fm = FileManager.default
        return fm.isWritableFile(atPath: target.path)
            && (rewritesInPlace(target) || fm.isWritableFile(atPath: target.deletingLastPathComponent().path))
    }

    private let appBundleURL: URL

    /// Mirrors `isFileWritable` for the menu's enablement (SwiftUI can't
    /// observe the file system): refreshed on every load and after each write.
    private func refreshCanQuickEdit() {
        let writable = isFileWritable
        if canQuickEdit != writable { canQuickEdit = writable }
    }

    /// ⌘↩ — start an edit, save the open one, or focus it, by state.
    func performQuickEditCommand() {
        switch QuickEditState.command(for: quickEdit, writable: isFileWritable) {
        case .begin: callJS("beginQuickEdit", lastGoodSource, "auto")
        case .save: callJS("saveQuickEdit")
        case .focus: callJS("focusQuickEdit")
        case nil: break
        }
    }

    private func updateQuickEditState(_ new: QuickEditState) {
        let wasOpen = quickEdit.open
        quickEdit = new
        if new.open && !wasOpen { quickEditNoticedDiskChange = false }
        if wasOpen && !new.open { loadFromDisk(reason: "quick-edit-closed") }
    }

    /// Re-renders pause while an edit is open; the page shows a notice instead,
    /// and closing the edit re-renders from disk.
    private func noticeDiskChangeDuringEdit() {
        guard !quickEditNoticedDiskChange else { return }
        quickEditNoticedDiskChange = true
        callJS("noticeQuickEdit", "disk-changed")
    }

    /// Replace the edited block's lines, but only if they still read what the
    /// edit opened with — same re-read-then-write rule as `toggleTask`. The
    /// page gets `{ok, reason}`: "conflict" (lines changed; the edit is
    /// refused), "encoding" (the file's encoding can't hold the new text) or
    /// "write" (read/write failed); the last two leave the edit retryable.
    private func saveBlockEdit(start: Int, end: Int, original: String, replacement: String) {
        defer { refreshCanQuickEdit() }
        let previous = quickEdit
        let outcome = writeBack(beforeWrite: {
            // Cleared before the write so the watcher's event for our own write
            // is an ordinary (skipped: rendered below) change, not an outside
            // change during the edit.
            quickEdit = QuickEditState()
        }, {
            BlockEdit.replacing($0, start: start, end: end, expected: original, with: replacement)
        })
        switch outcome {
        case .ok:
            callJS("resolveQuickEdit", ["ok": true])
            loadFromDisk(reason: "quick-edit")
        case .drifted:
            callJS("resolveQuickEdit", ["ok": false, "reason": "conflict"])
        case .encoding:
            callJS("resolveQuickEdit", ["ok": false, "reason": "encoding"])
        case .readOnly:
            callJS("resolveQuickEdit", ["ok": false, "reason": "write"])
            errorBanner = "Can't save: \(fileURL.lastPathComponent) is read-only."
        case .missing:
            callJS("resolveQuickEdit", ["ok": false, "reason": "write"])
            errorBanner = "Can't save: \(fileURL.lastPathComponent) was moved or deleted."
        case .failed(let error):
            // The page keeps the edit open, and won't re-post open:true.
            quickEdit = previous
            callJS("resolveQuickEdit", ["ok": false, "reason": "write"])
            errorBanner = "Failed to save edit: \(error.localizedDescription)"
        }
    }

    /// Scroll the WebView to a given heading id.
    func scrollToHeading(_ id: String) {
        callJS("scrollToHeading", id)
    }
}
