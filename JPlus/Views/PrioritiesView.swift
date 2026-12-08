import SwiftUI

/// The team's daily priorities, kept as one Confluence page per day under a
/// shared folder (a `yyyy-MM` folder per month, a `yyyy-MM-dd` page per
/// day). The main pane opens on the last three days, with earlier days loaded
/// below them on request; the day list on the right holds every day.
/// Standup shows the same way, from one page with a dated section per day.
struct PrioritiesView: View {
    let source: PrioritiesSource
    let onOpenIssue: (String) -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.openURL) private var openURL
    /// Link to (or id of) the root folder, or the page, per account.
    @AppStorage private var folderInput: String
    @AppStorage private var showsDayListColumn: Bool
    #if os(iOS)
    /// On iPhone and iPad the day list is a sheet, opened only when asked for.
    @State private var showsDayListSheet = false
    private let usesDayListSheet = true
    #else
    private let usesDayListSheet = false
    #endif

    private var showsDayList: Bool {
        get {
            #if os(iOS)
            return showsDayListSheet
            #else
            return showsDayListColumn
            #endif
        }
        nonmutating set {
            #if os(iOS)
            showsDayListSheet = newValue
            #else
            showsDayListColumn = newValue
            #endif
        }
    }
    @State private var model = PrioritiesModel()
    @State private var drafts = PriorityDrafts()
    @State private var isChoosingFolder = false
    @State private var folderDraft = ""
    /// Looking for the team's folder by name, when none is set.
    @State private var isFindingFolder = false
    /// The search ran and found nothing to use; the user picks instead.
    @State private var findFailureMessage: String?
    @State private var isPickingNewDay = false
    @State private var newDayDate = Date()
    @State private var copiesOpenItems = false
    /// Where a new priority is being typed: under the one Return was pressed in.
    @State private var newItemSpot: NewItemSpot?
    /// The item swiped open to show its actions, on iOS.
    @State private var swipedOpenID: String?
    /// What's typed in the search field.
    @State private var searchText = ""
    @FocusState private var isSearchFocused: Bool
    /// The search result picked, shown in its day with the matches still
    /// highlighted, until the search changes or Back to Results.
    @State private var revealed: RevealedResult?
    /// Which way search results run by day.
    @AppStorage("prioritiesSearchOrder") private var searchOrder = PrioritySearchOrder.newestFirst

    init(source: PrioritiesSource = .folder, onOpenIssue: @escaping (String) -> Void) {
        self.source = source
        self.onOpenIssue = onOpenIssue
        _folderInput = AppStorage(wrappedValue: "", source.locationKey)
        _showsDayListColumn = AppStorage(wrappedValue: true, source.showsDayListKey)
    }

    /// The folder's id, or for Standup the page's.
    private var folderID: String? { source.locationID(from: folderInput) }
    private var search: PrioritySearch { PrioritySearch(searchText) }

    /// Whether the day list is out, as a column on the Mac or a sheet on iOS.
    private var isDayListOpen: Bool { showsDayList && folderID != nil }

    var body: some View {
        content
            .navigationTitle(source.title)
            #if os(macOS)
            // The Mac always puts a toolbar search field at the toolbar's
            // trailing end, which is over the day list while that's open, so
            // the field ran across both panes. While the list is open, the
            // field at its top stands in. This one hangs off a background so
            // that taking it away doesn't rebuild the days.
            .background {
                if !isDayListOpen {
                    Color.clear
                        .searchable(text: $searchText, prompt: source.searchPrompt)
                        .searchFocused($isSearchFocused)
                }
            }
            #else
            .searchable(text: $searchText, prompt: source.searchPrompt)
            .searchFocused($isSearchFocused)
            #endif
            .onChange(of: searchText) { revealed = nil }
            // Every day is read for search when one starts.
            .task(id: search.isEmpty) {
                if !search.isEmpty { await model.loadSearchDays() }
            }
            .adaptiveInspector(isPresented: Binding(get: { isDayListOpen }, set: { showsDayList = $0 })) {
                VStack(spacing: 0) {
                    #if os(macOS)
                    DayListSearchField(text: $searchText, prompt: source.searchPrompt, isFocused: $isSearchFocused)
                    #endif
                    PriorityDayList(model: model, source: source)
                        .lockedWhileSaving(model.saving != nil)
                }
                .inspectorColumnWidth(min: 180, ideal: 220, max: 320)
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("New Day", systemImage: "calendar.badge.plus") {
                        newDayDate = Date()
                        copiesOpenItems = false
                        isPickingNewDay = true
                    }
                    .help(source.newDayHelp)
                    .disabled(!model.canCreateDays || model.saving != nil)
                    .popover(isPresented: $isPickingNewDay, arrowEdge: .bottom) { newDayPicker }
                    Button(showsDayList ? "Hide Days" : "Show Days", systemImage: usesDayListSheet ? "calendar" : "sidebar.right") {
                        showsDayList.toggle()
                    }
                    .help(showsDayList ? "Hide the list of days" : "Show the list of days")
                    .disabled(folderID == nil)
                }
                ToolbarItemGroup(placement: .secondaryAction) {
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.reload() } }
                        .keyboardShortcut("r", modifiers: .command)
                        .disabled(folderID == nil || model.saving != nil)
                    Button(source.isFolder ? "Choose Folder…" : "Choose Page…",
                           systemImage: source.isFolder ? "folder.badge.gearshape" : "doc.badge.gearshape") {
                        folderDraft = folderInput
                        isChoosingFolder = true
                    }
                    .disabled(model.saving != nil)
                    .popover(isPresented: $isChoosingFolder, arrowEdge: .bottom) { folderChooser }
                    if let url = folderWebURL {
                        Button("Open in Confluence", systemImage: "safari") { openURL(url) }
                        .keyboardShortcut("o", modifiers: [.command, .shift])
                        .help("Open the \(source.title) \(source.isFolder ? "folder" : "page") in Confluence (⇧⌘O)")
                    }
                }
            }
            .onChange(of: model.selectedID) {
                // Picking a day from the sheet shows it.
                if usesDayListSheet { showsDayList = false }
                // So does picking one while searching, with the matches highlighted.
                if !search.isEmpty, let id = model.selectedID, id != revealed?.dayID {
                    revealed = RevealedResult(dayID: id, itemID: nil)
                }
            }
            .loadTask(id: folderID) {
                guard let client = session.client else { return }
                if let folderID {
                    if source.isFolder {
                        await model.load(client: client, folderID: folderID)
                    } else {
                        await model.load(client: client, sectionedPageID: folderID)
                    }
                } else {
                    await findFolder(using: client)
                }
            }
            .opensIssueLinksInApp(onOpenIssue)
    }

    /// The loaded folder's (or page's) own link, or the saved link if it is one.
    private var folderWebURL: URL? {
        if let folder = model.folder, let client = session.client { return folder.webURL(on: client.credentials.siteURL) }
        if let page = model.sectionedPage { return page.webURL }
        let saved = folderInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return saved.hasPrefix("http") ? URL(string: saved) : nil
    }

    /// Looks for "Mobile App(s)" → "Daily Priorities" on the site (or the
    /// one page with Standup's title) and uses it when there's exactly one;
    /// otherwise asks the user to choose.
    private func findFolder(using client: JiraClient) async {
        isFindingFolder = true
        findFailureMessage = nil
        defer { isFindingFolder = false }
        do {
            if case .sections(let page) = source {
                if let found = try await PriorityNaming.findPage(titled: page.confluenceTitle, using: client) {
                    folderInput = found.webURL(on: client.credentials.siteURL).absoluteString
                } else {
                    findFailureMessage = "No single \"\(page.confluenceTitle)\" page was found on \(client.credentials.siteHost)."
                }
            } else if let folder = try await PriorityNaming.findFolder(using: client) {
                folderInput = folder.webURL(on: client.credentials.siteURL).absoluteString
            } else {
                findFailureMessage = "No \"\(PriorityNaming.folderTitle)\" folder was found inside a \"\(PriorityNaming.parentFolderTitle)s\" folder on \(client.credentials.siteHost)."
            }
        } catch where error.isCancellation {
            return
        } catch {
            findFailureMessage = "Couldn't search \(client.credentials.siteHost) for the folder. \(error.localizedDescription)"
        }
    }

    @ViewBuilder
    private var content: some View {
        if folderID == nil, isFindingFolder {
            ProgressView(source.isFolder ? "Finding the team's Daily Priorities folder…" : "Finding the \(source.title) page…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if folderID == nil {
            ScaledContentUnavailableView {
                Label(source.isFolder ? "Choose a Daily Priorities Folder" : "Choose a \(source.title) Page", systemImage: source.systemImage)
            } description: {
                Text((findFailureMessage.map { $0 + " " } ?? "") + (source.isFolder
                    ? "Paste the link to the Confluence folder that holds the team's daily lists. Each month gets a folder inside it and each day a page."
                    : "Paste the link to the Confluence page that holds the team's \(source.title.lowercased()). Each day gets a section on it, under a heading with the date."))
            } actions: {
                Button(source.isFolder ? "Choose Folder…" : "Choose Page…") {
                    folderDraft = folderInput
                    isChoosingFolder = true
                }
                Button("Search Again") {
                    if let client = session.client { Task { await findFolder(using: client) } }
                }
            }
        } else if let message = model.errorMessage, model.index.isEmpty, !model.canCreateDays {
            ScaledContentUnavailableView {
                Label("Couldn't Load \(source.isFolder ? "Priorities" : source.title)", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { Task { await model.reload() } }
            }
        } else if model.isLoading && !model.hasLoaded {
            ProgressView("Loading \(source.isFolder ? "priorities" : source.title.lowercased())…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.index.isEmpty {
            ScaledContentUnavailableView {
                Label("No Days Yet", systemImage: source.systemImage)
            } description: {
                Text(source.isFolder ? "Start today's page to list the team's priorities." : "Start today to list the team's \(source.itemsName).")
            } actions: {
                Button("New Day…") {
                    newDayDate = Date()
                    isPickingNewDay = true
                }
            }
        } else if !search.isEmpty, revealed == nil {
            PrioritySearchResults(model: model, search: search, text: searchText, order: $searchOrder, source: source, onOpen: openResult)
        } else {
            days
        }
    }

    /// Shows a search result in its day, scrolled to it, with the matches
    /// still highlighted.
    private func openResult(_ item: PriorityItem, in day: PriorityDay) {
        model.showFound(day.id)
        revealed = RevealedResult(dayID: day.id, itemID: item.id)
        isSearchFocused = false
    }

    // MARK: - Days

    private var days: some View {
        PriorityPane(model: model, drafts: drafts, swipedOpenID: $swipedOpenID, revealID: revealed?.itemID) {
            #if os(macOS)
            // All built at once. A lazy stack built a whole day as it
            // scrolled into view and measured days again as they came and
            // went, so scrolling stalled at each day and the scroller jumped.
            VStack(alignment: .leading, spacing: 28) {
                dayStack
            }
            #else
            // Lazy, so only the days on screen or near it are built and
            // laid out. A day far off screen is let go and built afresh
            // when it comes back, which is why what's being typed in one
            // lives in `drafts`.
            LazyVStack(alignment: .leading, spacing: 28) {
                dayStack
            }
            #endif
        }
    }

    @ViewBuilder
    private var dayStack: some View {
        if revealed != nil {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                Text("Highlighting “\(searchText.trimmingCharacters(in: .whitespaces))”").foregroundStyle(.secondary)
                Button("Back to Results") { revealed = nil }
                    .linkButtonStyle()
            }
            .scaledFont(.callout)
        }
        if let message = model.errorMessage {
            PriorityErrorLabel(message: message)
        }
        if model.undatedItemCount > 0, let page = model.sectionedPage {
            let count = model.undatedItemCount
            HStack(spacing: 8) {
                PriorityErrorLabel(message: "\(count) \(count == 1 ? source.itemName : source.itemsName) on the page \(count == 1 ? "isn't" : "aren't") under a date heading, so \(count == 1 ? "it doesn't" : "they don't") show here.")
                Button("Open in Confluence") { openURL(page.webURL) }
                    .linkButtonStyle()
            }
        }
        if model.todayRef == nil {
            HStack(spacing: 8) {
                Image(systemName: "sun.max").foregroundStyle(.secondary)
                Text(source.isFolder ? "There's no page for today yet." : "Today isn't on the page yet.").foregroundStyle(.secondary)
                Button("Start Today") {
                    Task { await model.createDay(Date()) }
                }
                .disabled(model.isCreatingDay)
            }
            .scaledFont(.callout)
        }
        ForEach(model.shownDays) { day in
            daySection(day, isSelected: day.id == model.selectedID)
            // Sets the top day apart from the earlier ones under it.
            if day.id == model.selectedID, model.shownIDs.count > 1 {
                SquigglyDivider(title: "Earlier days")
            }
        }
        if let loading = model.shownIDs.first(where: model.loadingPageIDs.contains),
           let ref = model.index.first(where: { $0.id == loading }) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Loading \(ref.title)…").foregroundStyle(.secondary)
            }
            .scaledFont(.callout)
        }
        previousDayButton
    }

    @ViewBuilder
    private var previousDayButton: some View {
        if let previous = model.previousRef {
            Button {
                Task { await model.loadPrevious() }
            } label: {
                Label("Load Previous Day (\(longDate(previous.day)))", systemImage: "arrow.down.circle")
            }
            .buttonStyle(.borderless)
            .disabled(!model.loadingPageIDs.isEmpty)
            .help("Show \(previous.title) below")
        } else if !model.shownIDs.isEmpty {
            Text("No earlier days.")
                .scaledFont(.callout)
                .foregroundStyle(.tertiary)
        }
    }

    private func daySection(_ day: PriorityDay, isSelected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            dayHeader(day)
            PriorityItemList(day: day, model: model,
                             emptyText: isSelected ? "Nothing listed yet." : "No \(source.itemsName) were listed.",
                             canAdd: isSelected, itemName: source.itemName, newItemSpot: $newItemSpot, swipedOpenID: $swipedOpenID,
                             highlight: revealed == nil ? nil : search, revealedItemID: revealed?.itemID)
        }
    }

    #if os(iOS)
    /// Reminders' section header: the day in bold (Today in the accent
    /// color), its date beneath, the count and a menu on the right.
    private func dayHeader(_ day: PriorityDay) -> some View {
        let isToday = Calendar.current.isDateInToday(day.day)
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(dayLabel(day.day))
                    .scaledFont(.title2.bold())
                    .foregroundStyle(isToday ? Color.accentColor : .primary)
                Text(headerDate(day.day))
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if !day.items.isEmpty {
                Text(day.openCount == 0 ? "All done" : "\(day.items.count - day.openCount) of \(day.items.count)")
                    .scaledFont(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            Menu {
                Button("Open in Confluence", systemImage: "safari") { openURL(day.webURL) }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .scaledFont(.title3)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("More for \(day.title)")
        }
    }

    /// The date under a day's name, without repeating a weekday it already shows.
    private func headerDate(_ day: Date) -> String {
        let calendar = Calendar.current
        let named = calendar.isDateInToday(day) || calendar.isDateInYesterday(day) || calendar.isDateInTomorrow(day)
        if !named, calendar.isDate(day, equalTo: Date(), toGranularity: .year) {
            return day.formatted(.dateTime.month(.wide).day())
        }
        return named ? longDate(day) : day.formatted(.dateTime.month(.wide).day().year())
    }
    #else
    private func dayHeader(_ day: PriorityDay) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(dayLabel(day.day))
                .scaledFont(.title3.weight(.semibold))
            Text(longDate(day.day))
                .scaledFont(.callout)
                .foregroundStyle(.secondary)
            if !day.items.isEmpty {
                Text("\(day.items.count - day.openCount) of \(day.items.count) done")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary.opacity(0.6), in: Capsule())
            }
            Spacer(minLength: 8)
            Button("Open in Confluence", systemImage: "arrow.up.right.square") { openURL(day.webURL) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Open \(day.title) in Confluence")
        }
    }
    #endif

    // MARK: - New day

    private var newDayPicker: some View {
        let existing = model.ref(for: newDayDate)
        let source = model.dayBefore(newDayDate)
        return VStack(alignment: .leading, spacing: 12) {
            Text("New Day")
                .scaledFont(.headline)
            DatePicker("Date", selection: $newDayDate, displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()
            if let existing {
                HStack(spacing: 6) {
                    Label("\(existing.title) already exists.", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                    Button("Open It") {
                        isPickingNewDay = false
                        Task { await model.select(existing.id) }
                    }
                    .linkButtonStyle()
                }
                .scaledFont(.callout)
            } else if let source {
                Toggle("Copy unfinished items from \(longDate(source.day))", isOn: $copiesOpenItems)
                    .scaledFont(.callout)
            }
            HStack {
                Spacer()
                Button("Cancel") { isPickingNewDay = false }
                Button("Create \(PriorityNaming.dayTitle(for: newDayDate))") {
                    let date = newDayDate
                    let copyFrom = copiesOpenItems ? source : nil
                    isPickingNewDay = false
                    Task { await model.createDay(date, copyingFrom: copyFrom) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(existing != nil || model.isCreatingDay)
            }
        }
        .padding(16)
        .frame(width: 300)
    }

    // MARK: - Folder

    private var folderChooser: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(source.isFolder ? "Daily Priorities Folder" : "\(source.title) Page")
                .scaledFont(.headline)
            Text(source.isFolder ? "Paste the Confluence folder's link, e.g. …/wiki/spaces/VPE1/folder/123456."
                                 : "Paste the Confluence page's link, e.g. …/wiki/spaces/VPE1/pages/123456.")
                .scaledFont(.callout)
                .foregroundStyle(.secondary)
            TextField(source.isFolder ? "Folder link" : "Page link", text: $folderDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit(saveFolder)
            HStack {
                Spacer()
                Button("Cancel") { isChoosingFolder = false }
                Button(source.isFolder ? "Use Folder" : "Use Page", action: saveFolder)
                    .keyboardShortcut(.defaultAction)
                    .disabled(source.locationID(from: folderDraft) == nil)
            }
        }
        .padding(16)
        .frame(width: 420)
    }

    private func saveFolder() {
        guard source.locationID(from: folderDraft) != nil else { return }
        folderInput = folderDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        isChoosingFolder = false
    }
}

/// Where a priorities screen's days are: the pages under the Daily
/// Priorities folder, or the dated sections of one page (Standup).
enum PrioritiesSource: Hashable {
    case folder
    case sections(ChecklistPage)

    var isFolder: Bool { self == .folder }

    var title: String {
        switch self {
        case .folder: "Daily Priorities"
        case .sections(let page): page.confluenceTitle
        }
    }

    var systemImage: String {
        switch self {
        case .folder: "checklist"
        case .sections(let page): page.systemImage
        }
    }

    var searchPrompt: String {
        switch self {
        case .folder: "Search Priorities"
        case .sections(let page): "Search \(page.confluenceTitle)"
        }
    }

    var newDayHelp: String {
        switch self {
        case .folder: "Start a day's priorities"
        case .sections(let page): "Start a day's \(page.confluenceTitle.lowercased())"
        }
    }

    /// What one item is called: "priority", "topic".
    var itemName: String {
        switch self {
        case .folder: "priority"
        case .sections(let page): page.itemName
        }
    }

    var itemsName: String {
        switch self {
        case .folder: "priorities"
        case .sections(let page): page.itemName + "s"
        }
    }

    /// Where the folder's or page's link is kept, per account.
    var locationKey: String {
        switch self {
        case .folder: "prioritiesFolderURL"
        case .sections(let page): page.storageKey
        }
    }

    var showsDayListKey: String {
        switch self {
        case .folder: "prioritiesShowsDayList"
        case .sections(let page): "\(page.rawValue)ShowsDayList"
        }
    }

    /// The folder's id (or page's) in a link, or a bare id.
    func locationID(from input: String) -> String? {
        switch self {
        case .folder: PriorityNaming.folderID(from: input)
        case .sections: PriorityNaming.pageID(from: input)
        }
    }
}

/// "Today", "Yesterday", "Tomorrow", or the weekday.
private func dayLabel(_ day: Date) -> String {
    let calendar = Calendar.current
    if calendar.isDateInToday(day) { return "Today" }
    if calendar.isDateInYesterday(day) { return "Yesterday" }
    if calendar.isDateInTomorrow(day) { return "Tomorrow" }
    return day.formatted(.dateTime.weekday(.wide))
}

/// "Wednesday, October 7", with the year when it isn't this year.
private func longDate(_ day: Date) -> String {
    if Calendar.current.isDate(day, equalTo: Date(), toGranularity: .year) {
        return day.formatted(.dateTime.weekday(.wide).month(.wide).day())
    }
    return day.formatted(.dateTime.weekday(.wide).month(.wide).day().year())
}

/// Where a new priority is being typed: under the item Return was pressed in.
struct NewItemSpot: Equatable {
    let pageID: String
    let afterID: String
}

/// A search result picked to see in its day: the day, and the item when
/// one was picked rather than the day from the list.
struct RevealedResult: Equatable {
    let dayID: String
    let itemID: String?
}

/// The scrolling pane priorities show in, up to a readable width. A change
/// saving locks it until it's saved, with what's saving shown at the
/// bottom; a field already being typed in keeps its focus, so nothing typed
/// is lost. Daily Priorities, Standup and Product Questions all show in one.
struct PriorityPane<Content: View>: View {
    let model: PrioritiesModel
    let drafts: PriorityDrafts
    /// The item swiped open to show its actions, on iOS.
    @Binding var swipedOpenID: String?
    /// The item to scroll to: a search result picked to see in its day.
    var revealID: String? = nil
    @ViewBuilder let content: Content

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                content
                    .frame(maxWidth: 820, alignment: .leading)
                    .padding(24)
                    // The scroll view only spans its content's width, so the
                    // content fills the pane to keep the scroller at its edge.
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: revealID, initial: true) {
                guard let revealID else { return }
                // Once the day it's in has been laid out.
                DispatchQueue.main.async { proxy.scrollTo(revealID, anchor: .center) }
            }
            .environment(drafts)
            .modifier(PriorityPhotoPickers(model: model, drafts: drafts))
            .lockedWhileSaving(model.saving != nil)
            .overlay(alignment: .bottom) {
                ZStack {
                    if let save = model.saving {
                        PrioritySavingBar(save: save, waiting: model.savesWaiting)
                            .padding(20)
                            .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.15), value: model.saving != nil)
            }
            #if os(iOS)
            // Scrolling closes a row swiped open, as in Mail.
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, _ in
                if swipedOpenID != nil { swipedOpenID = nil }
            }
            .environment(\.revealInPriorities) { id in
                withAnimation { proxy.scrollTo(id, anchor: .bottom) }
            }
            #endif
        }
    }
}

extension View {
    /// Ticket links on this site open in the app; anything else goes to the browser.
    func opensIssueLinksInApp(_ onOpenIssue: @escaping (String) -> Void) -> some View {
        modifier(IssueLinkOpener(onOpenIssue: onOpenIssue))
    }
}

/// Hands down one link action for as long as the screen is up. A new action
/// each time the screen's body ran changed the environment, so every row,
/// comment and day that reads `openURL` was built again with every change to
/// the page: a tick, a save, comments loading.
private struct IssueLinkOpener: ViewModifier {
    let onOpenIssue: (String) -> Void

    @Environment(SessionStore.self) private var session
    @State private var opener = Opener()

    func body(content: Content) -> some View {
        opener.session = session
        opener.onOpenIssue = onOpenIssue
        return content.environment(\.openURL, opener.action)
    }

    /// What the action reads when a link is clicked; `body` keeps it current.
    private final class Opener {
        var session: SessionStore?
        var onOpenIssue: (String) -> Void = { _ in }
        private(set) lazy var action = OpenURLAction { [weak self] url in
            guard let self, url.host() == session?.client?.credentials.siteURL.host(),
                  let key = IssueKey.parse(url.absoluteString) else { return .systemAction }
            onOpenIssue(key)
            return .handled
        }
    }
}

/// A page's priorities, each edited in place, with the row Return opens
/// under one for the next, and at the end, when `canAdd`, the field for a
/// new one.
struct PriorityItemList: View {
    let day: PriorityDay
    let model: PrioritiesModel
    /// Shown when the page has none.
    let emptyText: String
    let canAdd: Bool
    /// What one is called where a new one is typed.
    var itemName = "priority"
    /// Where a new one is being typed, on whichever page it is.
    @Binding var newItemSpot: NewItemSpot?
    /// The item swiped open to show its actions, on iOS.
    @Binding var swipedOpenID: String?
    /// The search whose matches are highlighted, while a result is shown.
    var highlight: PrioritySearch? = nil
    /// The search result picked, which is marked.
    var revealedItemID: String? = nil

    #if os(iOS)
    /// Rows carry their own padding and separator, as in Reminders.
    private static let rowSpacing: CGFloat = 0
    #else
    private static let rowSpacing: CGFloat = 6
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if day.items.isEmpty {
                Text(emptyText)
                    .scaledFont(.callout)
                    .foregroundStyle(.secondary)
            } else {
                let photos = day.photos
                VStack(alignment: .leading, spacing: Self.rowSpacing) {
                    ForEach(day.items) { item in
                        let spot = NewItemSpot(pageID: day.pageID, afterID: item.id)
                        let hasComments = model.hasComments(item, in: day)
                        let uploads = model.photoUploads[item.id] ?? []
                        PriorityItemRow(
                            item: item,
                            day: day,
                            threads: model.threads(on: item, in: day),
                            hasComments: hasComments,
                            canMoveToToday: model.canMoveToToday(from: day),
                            photos: photos[item.id] ?? [],
                            uploads: uploads,
                            canAddPhotos: day.document.canAddPhotos(toItem: item.id),
                            isBusy: model.busyItemIDs.contains(item.id) || !uploads.isEmpty,
                            highlight: highlight,
                            isRevealed: item.id == revealedItemID,
                            model: model,
                            swipedOpenID: $swipedOpenID,
                            onReturn: { newItemSpot = spot }
                        )
                        .equatable()
                        // For scrolling to a search result.
                        .id(item.id)
                        if newItemSpot == spot {
                            NewPriorityRow(itemName: itemName) { text in
                                // The next one starts under the one just added.
                                newItemSpot = model.add(text, to: day, after: item.id)
                                    .map { NewItemSpot(pageID: day.pageID, afterID: $0) }
                            } onEnd: { text in
                                #if os(iOS)
                                // On iOS, as in Reminders there, leaving it keeps what was typed.
                                model.add(text, to: day, after: item.id)
                                #endif
                                if newItemSpot == spot { newItemSpot = nil }
                            }
                        }
                    }
                }
            }
            if canAdd {
                AddPriorityField(day: day, model: model, itemName: itemName)
            }
        }
    }
}

/// A load or save error, above the priorities.
struct PriorityErrorLabel: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .scaledFont(.callout)
            .foregroundStyle(.orange)
            .textSelection(.enabled)
    }
}

#if os(macOS)
/// The search field at the top of the day list, standing in for the
/// toolbar's while the list is open. Same text, so a search carries over
/// when the list opens or closes.
private struct DayListSearchField: View {
    @Binding var text: String
    let prompt: String
    var isFocused: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .focused(isFocused)
                // Esc clears it, as in the toolbar's field.
                .onExitCommand { text = "" }
            if !text.isEmpty {
                Button {
                    text = ""
                    isFocused.wrappedValue = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.quaternary, in: Capsule())
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }
}
#endif

/// Every day under the folder, newest first and grouped by month, shown
/// on the right. Picking one shows it on its own in the main pane; its menu
/// opens it in Confluence or archives its page (for Standup, takes its
/// section off the page), asking first unless the day is blank.
private struct PriorityDayList: View {
    let model: PrioritiesModel
    let source: PrioritiesSource

    @Environment(SessionStore.self) private var session
    @Environment(\.openURL) private var openURL
    /// A page with something on it, waiting for the user to confirm archiving it.
    @State private var pendingArchive: PendingArchive?

    private struct PendingArchive {
        let ref: PriorityDayRef
        /// The page as it was read just now.
        let page: PriorityDay
    }

    private var months: [(key: String, value: [PriorityDayRef])] {
        Dictionary(grouping: model.index) { PriorityNaming.monthTitle(for: $0.day) }
            .sorted { $0.key > $1.key }
    }

    var body: some View {
        // The days end above the box, so none scroll behind it.
        VStack(spacing: 0) {
            dayList
            Divider()
            LaterDayEntry(model: model, source: source)
        }
        .confirmationDialog(
            dialogTitle,
            isPresented: Binding(get: { pendingArchive != nil }, set: { if !$0 { pendingArchive = nil } }),
            titleVisibility: .visible,
            presenting: pendingArchive
        ) { pending in
            if pending.ref.isSection {
                Button("Delete Day", role: .destructive) {
                    Task { await model.archiveDay(pending.ref) }
                }
            } else {
                Button("Archive Page") {
                    Task { await model.archiveDay(pending.ref) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text(contents(of: pending.page) + (pending.ref.isSection
                ? " Deleting takes its section off the \(source.title) page; the page's history in Confluence keeps it."
                : " Archiving moves it to the space's archive in Confluence, where it can be restored."))
        }
    }

    /// The days, newest first, grouped by month.
    private var dayList: some View {
        List(selection: Binding(
            get: { model.selectedID },
            set: { id in if let id { Task { await model.select(id) } } }
        )) {
            ForEach(months, id: \.key) { _, days in
                Section {
                    ForEach(days) { ref in
                        HStack(spacing: 6) {
                            Text(ref.day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))
                            Spacer(minLength: 4)
                            if model.archivingPageIDs.contains(ref.id) {
                                ProgressView().controlSize(.mini)
                            } else if ref.title == model.todayTitle {
                                Text("Today")
                                    .scaledFont(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .tag(ref.id)
                        .help(ref.title)
                        .contextMenu {
                            if let client = session.client {
                                Button("Open in Confluence", systemImage: "safari") {
                                    openURL(ref.webURL(on: client.credentials.siteURL))
                                }
                            }
                            Divider()
                            Button(ref.isSection ? "Delete Day" : "Archive Page", systemImage: ref.isSection ? "trash" : "archivebox") {
                                Task { await archive(ref) }
                            }
                            .disabled(model.archivingPageIDs.contains(ref.id))
                        }
                    }
                } header: {
                    ScaledSectionHeader(title: Text(days[0].day.formatted(.dateTime.month(.wide).year())))
                }
            }
        }
        .overlay {
            if model.isLoading && model.index.isEmpty {
                ProgressView()
            }
        }
    }

    /// Reads the page again, so what's on it now decides: a blank page goes
    /// straight away, and one with anything on it asks first.
    private func archive(_ ref: PriorityDayRef) async {
        guard let page = await model.currentPage(of: ref) else { return }
        if page.document.isBlank {
            await model.archiveDay(ref)
        } else {
            pendingArchive = PendingArchive(ref: ref, page: page)
        }
    }

    private var dialogTitle: String {
        let date = pendingArchive.map { $0.ref.day.formatted(.dateTime.weekday(.wide).month(.wide).day().year()) } ?? "this day"
        return pendingArchive?.ref.isSection == true ? "Delete \(date)?" : "Archive the page for \(date)?"
    }

    /// What a page that isn't blank has on it, for the warning.
    private func contents(of page: PriorityDay) -> String {
        let count = page.items.count
        guard count > 0 else { return page.section == nil ? "The page isn't empty." : "The day isn't empty." }
        let listed = "It lists \(count) \(count == 1 ? source.itemName : source.itemsName)"
        return page.openCount == 0 ? "\(listed), all done." : "\(listed), \(page.openCount) not done."
    }
}

/// At the bottom of the day list: a priority (or topic) for a day still to
/// come, picked from a calendar of later days. It starts that day when
/// there's none yet; what's on screen stays, and Show opens the day.
/// Folded away to its title until opened; open or folded, it stays so.
private struct LaterDayEntry: View {
    let model: PrioritiesModel
    let source: PrioritiesSource

    @AppStorage("laterDayEntryExpanded") private var isExpanded = false
    @State private var date = LaterDayEntry.nextWorkday()
    @State private var text = ""
    @State private var isAdding = false
    /// The day the last one went to, until another day is picked.
    @State private var addedTo: Date?
    @FocusState private var isFocused: Bool

    /// The first day it can go to: tomorrow.
    private static var tomorrow: Date {
        let calendar = Calendar.current
        return calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: Date()))!
    }

    /// Tomorrow, or Monday from a Friday or the weekend.
    private static func nextWorkday() -> Date {
        let calendar = Calendar.current
        var day = tomorrow
        while calendar.isDateInWeekend(day) { day = calendar.date(byAdding: .day, value: 1, to: day)! }
        return day
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: toggle) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .scaledFont(.caption.weight(.semibold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    Text("Add to a Later Day")
                        .scaledFont(.subheadline.weight(.semibold))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isExpanded ? "Hide" : "Add a \(source.itemName) to a day still to come, starting that day if it hasn't been")
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            if isExpanded {
                form
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, isExpanded ? 12 : 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(!model.canCreateDays)
    }

    /// Opens it with the cursor in the field, or folds it away.
    private func toggle() {
        withAnimation(.easeOut(duration: 0.15)) { isExpanded.toggle() }
        if isExpanded {
            DispatchQueue.main.async { isFocused = true }
        } else {
            isFocused = false
        }
    }

    /// The day and the field, while it's open.
    private var form: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                DatePicker("Day", selection: $date, in: Self.tomorrow..., displayedComponents: .date)
                    .labelsHidden()
                    .datePickerStyle(.compact)
                    .onChange(of: date) { addedTo = nil }
                Text(date.formatted(.dateTime.weekday(.wide)))
                    .scaledFont(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .foregroundStyle(isFocused ? Color.accentColor : .secondary)
                TextField("Add a \(source.itemName)…", text: $text)
                    .textFieldStyle(.plain)
                    .focused($isFocused)
                    .linksPastedAddresses(in: $text)
                    .onSubmit(add)
                    .disabled(isAdding)
                if isAdding {
                    ProgressView().controlSize(.mini)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.controlBackground))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(isFocused ? 0.45 : 0.22)))
            if let addedTo {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("Added to \(addedTo.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))")
                        .foregroundStyle(.secondary)
                    Button("Show") { show(addedTo) }
                        .linkButtonStyle()
                }
                .scaledFont(.caption)
            }
        }
    }

    /// Return: adds it, keeping what was typed if it didn't save.
    private func add() {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty, !isAdding else { return }
        let day = date
        isAdding = true
        Task {
            let saved = await model.add(typed, toDay: day)
            isAdding = false
            guard saved else { return }
            if text.trimmingCharacters(in: .whitespacesAndNewlines) == typed { text = "" }
            addedTo = day
            isFocused = true
        }
    }

    private func show(_ day: Date) {
        guard let ref = model.ref(for: day) else { return }
        Task { await model.select(ref.id) }
    }
}

/// The priorities a search found, under the day each is on, with what it
/// matched highlighted. Days run newest or oldest first; picking a result
/// shows it in its day. Until every day has been read, it looks through
/// the days already loaded.
private struct PrioritySearchResults: View {
    let model: PrioritiesModel
    let search: PrioritySearch
    /// The search as typed.
    let text: String
    @Binding var order: PrioritySearchOrder
    let source: PrioritiesSource
    let onOpen: (PriorityItem, PriorityDay) -> Void

    var body: some View {
        let results = search.results(in: model.searchableDays, order: order)
        let count = results.reduce(0) { $0 + $1.items.count }
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header(count: count, days: results.count)
                if let message = model.searchError {
                    PriorityErrorLabel(message: message)
                }
                ForEach(results) { match in
                    section(match)
                }
            }
            .frame(maxWidth: 820, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .overlay {
            if results.isEmpty, !model.isLoadingSearch {
                ScaledContentUnavailableView {
                    Label("No Results", systemImage: "magnifyingglass")
                } description: {
                    Text("No \(source.itemsName) match “\(text.trimmingCharacters(in: .whitespaces))”.")
                }
            }
        }
    }

    private func header(count: Int, days: Int) -> some View {
        HStack(spacing: 8) {
            if count > 0 {
                Text("\(count) \(count == 1 ? source.itemName : source.itemsName) on \(days) \(days == 1 ? "day" : "days")")
                    .foregroundStyle(.secondary)
            }
            if model.isLoadingSearch {
                ProgressView().controlSize(.small)
                Text("Searching every day…").foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Picker("Sort", selection: $order) {
                ForEach(PrioritySearchOrder.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
            .help("Which way the days run")
        }
        .scaledFont(.callout)
    }

    private func section(_ match: PrioritySearchMatch) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // The date, and Today or Yesterday when it's one of those.
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(longDate(match.day.day))
                    .scaledFont(.headline)
                let label = dayLabel(match.day.day)
                if label != match.day.day.formatted(.dateTime.weekday(.wide)) {
                    Text(label)
                        .scaledFont(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                ForEach(match.items) { item in
                    PrioritySearchResultRow(item: item, search: search) { onOpen(item, match.day) }
                }
            }
        }
    }
}

/// One priority a search found: its check (which only shows) and its text
/// with the matches highlighted. Clicking it shows it in its day.
private struct PrioritySearchResultRow: View {
    let item: PriorityItem
    let search: PrioritySearch
    let onOpen: () -> Void

    @Environment(\.textSizeScale) private var textScale
    @Environment(\.appFont) private var appFont
    @State private var isHovered = false

    #if os(iOS)
    private static let openSymbol = "circle"
    private static let doneSymbol = "largecircle.fill.circle"
    #else
    private static let openSymbol = "square"
    private static let doneSymbol = "checkmark.square.fill"
    #endif

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .firstTextBaseline, spacing: PriorityItemRow.lineSpacing) {
                Image(systemName: item.isDone ? Self.doneSymbol : Self.openSymbol)
                    .foregroundStyle(item.isDone ? Color.accentColor : .secondary)
                    .frame(width: PriorityItemRow.checkWidth)
                Text(search.highlighting(ADFInline.attributedString(item.content, textScale: textScale, font: appFont)))
                    .strikethrough(item.isDone && PriorityItemRow.strikesDone)
                    .foregroundStyle(item.isDone ? .secondary : .primary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(isHovered ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Show it in its day")
        // The padding is only for the highlight; keep the row in line with the day above.
        .padding(.horizontal, -6)
    }
}

extension PrioritySearch {
    /// `text` with every stretch the search matches highlighted, as a find
    /// in a document shows them.
    func highlighting(_ text: AttributedString) -> AttributedString {
        var text = text
        for term in terms {
            var start = text.startIndex
            while let range = text[start...].range(of: term, options: Self.options) {
                text[range].backgroundColor = Self.highlightColor
                start = range.upperBound
            }
        }
        return text
    }

    static let highlightColor = Color.yellow.opacity(0.45)
}

private extension View {
    /// While a change saves, washes the view out and lets no click or tap
    /// through to it. The wash is always there, clear and letting clicks
    /// through until a save starts: turning off the view's own hit testing,
    /// or adding a wash over it, made AppKit take its scroll view or list out
    /// of the window and put it back at the start and end of every save.
    func lockedWhileSaving(_ isLocked: Bool) -> some View {
        overlay {
            Rectangle()
                .fill(.background.opacity(isLocked ? 0.55 : 0))
                .allowsHitTesting(isLocked)
                .animation(.easeOut(duration: 0.15), value: isLocked)
        }
    }
}

/// What's saving while the days are locked, on one line: the item as it
/// will read once saved (its check and text), and how many more changes
/// are waiting behind it.
private struct PrioritySavingBar: View {
    let save: PrioritySave
    let waiting: Int

    #if os(iOS)
    private static let openSymbol = "circle"
    private static let doneSymbol = "largecircle.fill.circle"
    #else
    private static let openSymbol = "square"
    private static let doneSymbol = "checkmark.square.fill"
    #endif

    private var title: String {
        switch save.change {
        case .saving: "Saving"
        case .adding: "Adding"
        case .deleting: "Deleting"
        case .moving: "Moving to Today"
        case .addingPhoto: "Adding Photo to"
        case .removingPhoto: "Removing Photo from"
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(title)
                .fontWeight(.semibold)
                .fixedSize()
            Image(systemName: save.isDone ? Self.doneSymbol : Self.openSymbol)
                .foregroundStyle(save.isDone ? Color.accentColor : .secondary)
            Text(save.text)
                .lineLimit(1)
                .strikethrough(save.change == .deleting || (save.isDone && PriorityItemRow.strikesDone))
                .foregroundStyle(save.change == .deleting || save.isDone ? .secondary : .primary)
            if waiting > 0 {
                Text("+\(waiting) more")
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .scaledFont(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.quaternary))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
        .accessibilityElement(children: .combine)
    }
}

/// Where a comment is being typed under an item: a new thread on it, or a
/// reply in one of its threads.
enum CommentSpot: Hashable {
    case newThread
    case reply(threadID: String)
}

/// What's being typed in the days and not yet saved. The screen keeps it
/// rather than the days: on iOS the list lets go of a day far off screen
/// and builds it afresh when it's back, so it would otherwise be lost.
@Observable
final class PriorityDrafts {
    /// The new priority in the add field.
    var newPriority = ""
    /// The comment box open on each item, by item id.
    var composing: [String: CommentSpot] = [:]
    /// What's typed in each comment box, by the box's id.
    var comments: [String: String] = [:]
    /// The item photos are being picked for, while a picker is open.
    var photoPick: PriorityPhotoPick?
    /// A photo's file, open in Quick Look.
    var previewURL: URL?
}

/// Photos being picked for an item: from files, or on iOS from the photo
/// library or the camera.
struct PriorityPhotoPick: Equatable {
    enum Source: Equatable {
        case files, library, camera
    }

    let item: PriorityItem
    let day: PriorityDay
    let source: Source
}

/// One checkbox line, edited as in Reminders: a click or tap edits it (one
/// on a link opens the link), the change saves when you're done, and Return
/// saves it and starts a new priority below. On the Mac the caret goes where
/// the click landed, and the row is highlighted under the pointer and while
/// its menu is open. On iOS it looks like a reminder (a round check, and a
/// hairline beneath), and swiping it left shows Comment, Edit and Delete.
/// Comments on it in Confluence show beneath its text, where they can be
/// replied to, and while it has any its text can't be edited, since they
/// hang on that text. Add Comment starts a thread on its text.
private struct PriorityItemRow: View {
    let item: PriorityItem
    let day: PriorityDay
    /// Its open comment threads, oldest first.
    let threads: [PriorityCommentThread]
    /// It has open comments (or may, until they load), so it isn't edited.
    let hasComments: Bool
    /// Today has a page and this item is on another day.
    let canMoveToToday: Bool
    /// Its photos, from the page, and those still uploading.
    let photos: [PriorityPhoto]
    let uploads: [PriorityPhotoUpload]
    /// It can have photos added: it isn't indented, nor has items indented under it.
    let canAddPhotos: Bool
    let isBusy: Bool
    /// The search whose matches are highlighted in its text, if any.
    let highlight: PrioritySearch?
    /// It's the search result picked, so it's marked.
    let isRevealed: Bool
    let model: PrioritiesModel
    /// The item swiped open to show its actions (iOS); one at a time.
    @Binding var swipedOpenID: String?
    /// Return was pressed in an edit: start a new priority below.
    let onReturn: () -> Void

    @State private var isEditing = false
    @State private var draft = ""
    @FocusState private var isFocused: Bool
    @Environment(PriorityDrafts.self) private var drafts
    /// The comment box opened since this row was built, which takes the
    /// focus; one that's only built again, with its day, doesn't.
    @State private var openedBox: CommentSpot?
    @Environment(\.textSizeScale) private var textScale
    @Environment(\.appFont) private var appFont
    @Environment(\.openURL) private var openURL
    /// The current click landed on a link, so it opens that instead of editing.
    @State private var clickedLink = false
    /// Images are being dragged over it, to drop under it as photos.
    @State private var isDropTargeted = false
    #if os(macOS)
    /// Where in the text the click that started editing landed, for the caret.
    @State private var editClick: CGPoint?
    @State private var isHovered = false
    /// The menu opened on this row, while it's open.
    @State private var openMenu: ObjectIdentifier?
    #endif

    #if os(iOS)
    private static let openSymbol = "circle"
    private static let doneSymbol = "checkmark.circle"
    #else
    private static let openSymbol = "square"
    private static let doneSymbol = "checkmark.square"
    #endif

    var body: some View {
        #if os(iOS)
        VStack(alignment: .leading, spacing: 0) {
            line
                .contextMenu { menu }
                .padding(.vertical, 10)
                .padding(.horizontal, isEditing ? 10 : 0)
                .background {
                    if isEditing { PriorityEditFill(cornerRadius: 10) }
                }
                .overlay {
                    if isEditing { PriorityEditBorder(cornerRadius: 10) }
                }
                .padding(.horizontal, isEditing ? -10 : 0)
            Divider()
                .padding(.leading, Self.checkWidth + 12)
                .opacity(isEditing ? 0 : 1)
        }
        .background(!isEditing && (isRevealed || isDropTargeted) ? Color.accentColor.opacity(0.12) : .clear)
        .onDrop(of: ScreenshotImport.acceptedTypes, isTargeted: $isDropTargeted, perform: dropPhotos)
        .modifier(SwipeToRevealActions(
            isOpen: Binding(
                get: { swipedOpenID == item.id },
                set: { open in
                    if open { swipedOpenID = item.id } else if swipedOpenID == item.id { swipedOpenID = nil }
                }
            ),
            // Not while typing a comment, where a sideways drag selects text.
            isEnabled: !isEditing && composing == nil,
            actions: swipeActions
        ))
        #else
        let hPad: CGFloat = isEditing ? 8 : 6
        let vPad: CGFloat = isEditing ? 5 : 3
        line
            .padding(.horizontal, hPad)
            .padding(.vertical, vPad)
            .background {
                if isEditing {
                    PriorityEditFill(cornerRadius: 7)
                } else {
                    RoundedRectangle(cornerRadius: 6).fill(rowFill)
                }
            }
            .overlay {
                if isEditing { PriorityEditBorder(cornerRadius: 7) }
            }
            .contentShape(Rectangle())
            .contextMenu { menu }
            .onDrop(of: ScreenshotImport.acceptedTypes, isTargeted: $isDropTargeted, perform: dropPhotos)
            .onHover { isHovered = $0 }
            // A right-click opens the menu under the pointer, so on this row
            // when it's hovered; it stays highlighted until that menu closes.
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { note in
                if isHovered, openMenu == nil, let menu = note.object as? NSMenu { openMenu = ObjectIdentifier(menu) }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { note in
                if let menu = note.object as? NSMenu, ObjectIdentifier(menu) == openMenu { openMenu = nil }
            }
            // The padding is only for the highlight; keep the row in line with the rest.
            .padding(.horizontal, -hPad)
            .padding(.vertical, -vPad)
            .zIndex(isEditing ? 1 : 0)
        #endif
    }

    #if os(macOS)
    /// Tinted when it's the search result picked; otherwise lit under the
    /// pointer and while its menu is open.
    private var rowFill: Color {
        if isRevealed || isDropTargeted { return Color.accentColor.opacity(0.14) }
        return isHovered || openMenu != nil ? Color.primary.opacity(0.06) : .clear
    }
    #endif

    #if os(iOS)
    /// Comment needs text to hang on, and an item with comments can't be edited.
    private var swipeActions: [SwipeAction] {
        var actions: [SwipeAction] = []
        if item.canBeCommentedOn {
            actions.append(SwipeAction(title: "Comment", tint: .blue, action: beginComment))
        }
        if !hasComments {
            actions.append(SwipeAction(title: "Edit", tint: .green, action: beginEdit))
        }
        actions.append(SwipeAction(title: "Delete", tint: .red) { model.remove(item, from: day) })
        return actions
    }
    #endif

    /// The check and text on one line, and the comments under the text.
    /// The comments stay out of that line's stack: in it, lining the check
    /// up with the text's first baseline searched them for one too, and the
    /// stack measured them again at every width it tried, so each change to
    /// the page laid out every comment several times over.
    private var line: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: Self.lineSpacing) {
                    check
                    text
                    if isBusy {
                        ProgressView().controlSize(.mini)
                    }
                }
                if isEditing {
                    PriorityEditHint(badge: "Editing", hints: [("↩", "save & next"), ("Esc", "done")])
                        .padding(.leading, Self.checkWidth + Self.lineSpacing)
                }
            }
            if !photos.isEmpty || !uploads.isEmpty {
                PriorityPhotoStrip(photos: photos, uploads: uploads, item: item, day: day, model: model, canRemove: !isBusy)
                    // Faded with a finished item, as its text is.
                    .opacity(item.isDone ? 0.5 : 1)
                    .padding(.leading, Self.checkWidth + Self.lineSpacing)
            }
            if !threads.isEmpty || composing == .newThread {
                PriorityComments(threads: threads, item: item, day: day, model: model,
                                 composing: Binding(get: { composing }, set: { setComposing($0) }), focusing: openedBox)
                    // Faded with a finished item, as its text is, but not
                    // while a comment is being typed.
                    .opacity(item.isDone && composing == nil ? 0.5 : 1)
                    .padding(.leading, Self.checkWidth + Self.lineSpacing)
            }
        }
    }

    @ViewBuilder
    private var menu: some View {
        #if os(macOS)
        Button("Edit", systemImage: "pencil", action: beginEdit)
            .disabled(hasComments || composing == .newThread)
        addCommentButton
        Button("Add Photo…", systemImage: "photo.badge.plus") { pickPhotos(from: .files) }
            .disabled(!canAddPhotos || isBusy)
        Button("Paste Photo", systemImage: "doc.on.clipboard", action: pastePhoto)
            .disabled(!canAddPhotos || isBusy)
        if canMoveToToday {
            moveToTodayButton
        }
        Button("Delete", systemImage: "trash", role: .destructive) {
            model.remove(item, from: day)
        }
        #else
        Button("Edit…", systemImage: "pencil", action: beginEdit)
            .disabled(hasComments || composing == .newThread)
        addCommentButton
        Menu("Add Photo", systemImage: "photo.badge.plus") {
            Button("Photo Library", systemImage: "photo.on.rectangle") { pickPhotos(from: .library) }
            if PriorityCameraPicker.isAvailable {
                Button("Take Photo", systemImage: "camera") { pickPhotos(from: .camera) }
            }
            Button("Choose File", systemImage: "folder") { pickPhotos(from: .files) }
            Button("Paste", systemImage: "doc.on.clipboard", action: pastePhoto)
        }
        .disabled(!canAddPhotos || isBusy)
        Button(item.isDone ? "Mark Not Done" : "Mark Done", systemImage: item.isDone ? Self.openSymbol : Self.doneSymbol) {
            model.setDone(!item.isDone, item: item, in: day)
        }
        if canMoveToToday {
            moveToTodayButton
        }
        Button("Copy Text", systemImage: "doc.on.doc") {
            Clipboard.copy(item.plainText)
        }
        Divider()
        Button("Delete", systemImage: "trash", role: .destructive) {
            model.remove(item, from: day)
        }
        #endif
    }

    private var addCommentButton: some View {
        Button("Add Comment…", systemImage: "plus.bubble", action: beginComment)
            .disabled(!item.canBeCommentedOn)
    }

    /// Not for an item with comments, which stay on its page (unless today
    /// is a section of the same page), nor one still saving, which may be
    /// partway through a move already.
    private var moveToTodayButton: some View {
        Button("Move to Today", systemImage: "arrow.uturn.forward") {
            Task { await model.moveToToday(item, from: day) }
        }
        .disabled((hasComments && day.section == nil) || isBusy)
    }

    /// The item's text, or the field editing it.
    @ViewBuilder
    private var text: some View {
        if isEditing {
            TextField("Priority", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...6)
                .focused($isFocused)
                .linksPastedAddresses(in: $draft)
                #if os(macOS)
                .onSubmit(submitEdit)
                // There's nothing to cancel: what's typed is kept, as in Reminders.
                .onEscape(perform: commitEdit)
                .onChange(of: isFocused) { if isFocused { placeCaret() } else { commitEdit() } }
                .endsEditingOnClickOutside(isFocused: isFocused, text: draft)
                #else
                .onChange(of: draft) { old, new in
                    guard isReturnKeystroke(from: old, to: new) else { return }
                    draft = old
                    submitEdit()
                }
                .onEscape { isEditing = false }
                .onChange(of: isFocused) { if !isFocused { commitEdit() } }
                // Return starts a new priority below; the checkmark saves.
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        DoneEditingButton(action: commitEdit)
                    }
                }
                #endif
                .onDisappear(perform: commitEdit)
        } else {
            Text(highlighted(ADFInline.attributedString(item.content, textScale: textScale, font: appFont)))
                .strikethrough(item.isDone && Self.strikesDone)
                .foregroundStyle(item.isDone ? .secondary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                #if os(macOS)
                // Anywhere the row highlights but the check, not just on the text.
                .clickable(outTo: Self.clickOutsets)
                // Also the click that brings the window forward, as in a text
                // view (and as the check already does); otherwise one from
                // another app only activated the window.
                .allowsWindowActivationEvents()
                #else
                .contentShape(Rectangle())
                #endif
                .help(hasComments ? "Commented on in Confluence, so it can't be edited here" : "")
                // One click edits, as in Reminders. It runs alongside link
                // handling so links still open, and a link click doesn't edit.
                .environment(\.openURL, OpenURLAction { url in
                    clickedLink = true
                    openURL(url)
                    return .handled
                })
                .simultaneousGesture(SpatialTapGesture().onEnded { tap in
                    // A link opens during the same click; look once it has.
                    DispatchQueue.main.async {
                        if !clickedLink { tapped(at: tap.location) }
                        clickedLink = false
                    }
                })
        }
    }

    #if os(iOS)
    /// Width of the check column, which the add row and comments line up with.
    static let checkWidth: CGFloat = 26
    static let lineSpacing: CGFloat = 12
    /// Reminders greys finished items without striking them through.
    static let strikesDone = false

    /// Reminders' round check: an empty ring, filled when done.
    private var check: some View {
        Button {
            model.setDone(!item.isDone, item: item, in: day)
        } label: {
            Image(systemName: item.isDone ? "largecircle.fill.circle" : "circle")
                .scaledFont(.title3.weight(.light))
                .foregroundStyle(item.isDone ? Color.accentColor : Color.secondary.opacity(0.6))
                .frame(width: Self.checkWidth)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .accessibilityLabel(item.plainText)
        .accessibilityValue(item.isDone ? "Done" : "Not done")
        .accessibilityAddTraits(.isToggle)
    }
    #else
    /// Width of the check column (the checkbox's own), which the add row
    /// and comments line up with.
    static let checkWidth: CGFloat = 16
    static let lineSpacing: CGFloat = 8
    static let strikesDone = true
    /// How far past the text a click still edits: across the gap to the
    /// check, and out to the edges of the row's highlight (its padding in
    /// `body`). Without it a click at the edge of a highlighted row, or
    /// just before the text, did nothing.
    static let clickOutsets = EdgeInsets(top: 3, leading: lineSpacing, bottom: 3, trailing: 6)

    private var check: some View {
        Toggle("", isOn: Binding(
            get: { item.isDone },
            set: { model.setDone($0, item: item, in: day) }
        ))
        .toggleStyle(.drawnCheckbox)
        .labelsHidden()
        .frame(width: Self.checkWidth)
        .disabled(isBusy)
        .accessibilityLabel(item.plainText)
    }
    #endif

    /// The text with the search's matches highlighted, while there's a search.
    private func highlighted(_ text: AttributedString) -> AttributedString {
        highlight.map { $0.highlighting(text) } ?? text
    }

    /// Opens a picker for photos to put under it.
    private func pickPhotos(from source: PriorityPhotoPick.Source) {
        drafts.photoPick = PriorityPhotoPick(item: item, day: day, source: source)
    }

    /// Puts the image on the clipboard under it.
    private func pastePhoto() {
        guard let shot = ScreenshotImport.loadFromPasteboard() else {
            return model.reportPhotoProblem("The clipboard doesn't have an image.")
        }
        Task { await model.addPhotos([(shot.data, shot.filename)], to: item, in: day) }
    }

    /// Puts images dropped on it under it, when it can have photos.
    private func dropPhotos(_ providers: [NSItemProvider]) -> Bool {
        guard canAddPhotos, !isBusy else { return false }
        Task {
            var images: [(data: Data, filename: String)] = []
            for provider in providers {
                if let shot = await ScreenshotImport.load(from: [provider]) { images.append((shot.data, shot.filename)) }
            }
            await model.addPhotos(images, skipped: providers.count - images.count, to: item, in: day)
        }
        return true
    }

    private func beginEdit() {
        // New text would drop the highlight its comments hang on, or the
        // one a comment being typed will.
        guard !hasComments, composing != .newThread else { return }
        draft = item.editableText
        isEditing = true
        isFocused = true
    }

    /// Opens the box for a new comment, saving an edit first so the
    /// comment hangs on the text as it now reads.
    private func beginComment() {
        commitEdit()
        setComposing(.newThread)
    }

    /// The comment box open on it, if one is, kept in the drafts so it
    /// stays open when the row is built again.
    private var composing: CommentSpot? { drafts.composing[item.id] }

    /// Opens a comment box, which takes the focus, or closes it with nil.
    private func setComposing(_ spot: CommentSpot?) {
        drafts.composing[item.id] = spot
        openedBox = spot
    }

    private func tapped(at location: CGPoint) {
        #if os(macOS)
        editClick = location
        beginEdit()
        #else
        // A tap while a row is swiped open only closes it, as in Mail.
        if swipedOpenID != nil {
            swipedOpenID = nil
        } else {
            beginEdit()
        }
        #endif
    }

    /// Return: save, and start a new priority below unless it was emptied.
    private func submitEdit() {
        let isBlank = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        commitEdit()
        if !isBlank { onReturn() }
    }

    #if os(macOS)
    /// Puts the caret where the click that started editing landed, or at the
    /// end, instead of selecting everything as a text field does on focus.
    private func placeCaret() {
        let click = editClick
        editClick = nil
        whenEditing(draft) { window, editor in
            var index = (editor.string as NSString).length
            if let click, editor.string == item.plainText {
                // The click was measured from the text's top-left corner; find
                // that corner in the field, which shows the same text.
                let start = window.convertFromScreen(editor.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil))
                let point = NSPoint(x: start.minX + click.x, y: start.maxY - click.y)
                index = editor.characterIndexForInsertion(at: editor.convert(point, from: nil))
            } else if let click {
                // Its links are written out in the field, so find the spot in
                // the text that was clicked, laid out as the field would.
                index = item.editableOffset(forPlainOffset: insertionIndex(in: item.plainText, at: click, laidOutLike: editor))
            }
            editor.setSelectedRange(NSRange(location: index, length: 0))
        }
    }
    #endif

    private func commitEdit() {
        guard isEditing else { return }
        isEditing = false
        if draft != item.editableText {
            model.setText(draft, item: item, in: day)
        }
    }
}

/// A row is built again only when what it shows has changed. The closure it's
/// handed and its freshly filtered threads never compared equal, so any change
/// to a page built every row on the screen again. Its day matters only for
/// which page (or section) its edits go to.
extension PriorityItemRow: Equatable {
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.item == b.item && a.day.id == b.day.id && a.threads == b.threads && a.hasComments == b.hasComments
            && a.canMoveToToday == b.canMoveToToday && a.isBusy == b.isBusy
            && a.photos == b.photos && a.uploads == b.uploads && a.canAddPhotos == b.canAddPhotos
            && a.highlight == b.highlight && a.isRevealed == b.isRevealed
    }
}

/// An item's comment threads from Confluence, under its text: each comment
/// with its replies indented beside a line, as on the issue page. Reply opens
/// a box at the end of the thread; the comment can also open in Confluence.
/// A new thread's box comes after the others.
private struct PriorityComments: View {
    let threads: [PriorityCommentThread]
    let item: PriorityItem
    let day: PriorityDay
    let model: PrioritiesModel
    /// Where a comment box is open, if one is.
    @Binding var composing: CommentSpot?
    /// The box just opened, which takes the focus.
    let focusing: CommentSpot?

    @Environment(\.openURL) private var openURL
    @Environment(PriorityDrafts.self) private var drafts

    private static let avatarSize: CGFloat = 22
    private static let replyAvatarSize: CGFloat = 18
    private static let spacing: CGFloat = 8
    /// Where a comment's text starts, past its avatar.
    private static let textInset = avatarSize + spacing

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(threads) { thread in
                let isReplying = composing == .reply(threadID: thread.id)
                VStack(alignment: .leading, spacing: 8) {
                    comment(thread.root, avatarSize: Self.avatarSize)
                    if !thread.replies.isEmpty || isReplying {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(thread.replies) { comment($0, avatarSize: Self.replyAvatarSize) }
                            if isReplying {
                                PriorityCommentComposer(
                                    placeholder: replyPlaceholder(thread), postTitle: "Reply",
                                    avatarSize: Self.replyAvatarSize, revealID: "reply-\(thread.id)",
                                    takesFocus: focusing == .reply(threadID: thread.id)
                                ) { text in
                                    try await model.reply(text, to: thread, in: day)
                                } onEnd: { composing = nil }
                            }
                        }
                        // The line runs down from the middle of the comment's
                        // avatar; replies start under its text.
                        .padding(.leading, Self.textInset - Self.avatarSize / 2 + 1)
                        .overlay(alignment: .leading) {
                            Rectangle().fill(.quaternary).frame(width: 2)
                        }
                        .padding(.leading, Self.avatarSize / 2 - 1)
                    }
                    if !isReplying {
                        HStack(spacing: 14) {
                            Button("Reply", systemImage: "arrowshape.turn.up.left") { composing = .reply(threadID: thread.id) }
                                .help("Reply in this thread")
                            if let url = thread.root.webURL(on: model.siteURL) {
                                Button("Open in Confluence", systemImage: "arrow.up.forward.square") { openURL(url) }
                                    .help("Open this comment on its page in Confluence")
                            }
                        }
                        .buttonStyle(.borderless)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, Self.textInset)
                    }
                }
            }
            if composing == .newThread {
                PriorityCommentComposer(
                    placeholder: "Add a comment…", postTitle: "Comment",
                    avatarSize: Self.avatarSize, revealID: "comment-\(item.id)",
                    takesFocus: focusing == .newThread
                ) { text in
                    try await model.comment(text, on: item, in: day)
                } onEnd: { composing = nil }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private func replyPlaceholder(_ thread: PriorityCommentThread) -> String {
        guard let name = thread.root.authorID.flatMap({ model.people[$0] })?.displayName else { return "Reply…" }
        return "Reply to \(name)…"
    }

    private func comment(_ comment: ConfluenceComment, avatarSize: CGFloat) -> some View {
        let author = comment.authorID.flatMap { model.people[$0] }
        return HStack(alignment: .top, spacing: Self.spacing) {
            AvatarView(user: author, size: avatarSize)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(author?.displayName ?? "Unknown").fontWeight(.medium)
                    if let date = comment.date {
                        Text(date, format: .relative(presentation: .named))
                            .foregroundStyle(.secondary)
                            .help(date.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                if let document = comment.document {
                    // Its images are attached to it, and open in the pane's Quick Look.
                    ADFView(node: document)
                        .environment(\.adfConfluenceFiles, model.files(of: comment) { [drafts] in drafts.previewURL = $0 })
                }
            }
            .scaledFont(.callout)
        }
        // Next to a reply box on iOS, the text was otherwise cut to one line.
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The box for a new comment or a reply, as on the issue page. It takes
/// plain text, with issue keys and links made into cards and links. ⌘↩
/// posts; posting or Cancel closes it.
private struct PriorityCommentComposer: View {
    let placeholder: String
    /// The post button's title.
    let postTitle: String
    let avatarSize: CGFloat
    /// Its id: in the scroll view, where iOS scrolls it above the keyboard,
    /// and in the drafts.
    let revealID: String
    /// It was just opened, rather than built again with its day.
    let takesFocus: Bool
    /// Throws when it wasn't posted, so the box keeps the text.
    let post: (String) async throws -> Void
    let onEnd: () -> Void

    @Environment(SessionStore.self) private var session
    @Environment(PriorityDrafts.self) private var drafts
    #if os(iOS)
    @Environment(\.revealInPriorities) private var reveal
    #endif
    @State private var isPosting = false
    @State private var error: String?
    @FocusState private var isFocused: Bool

    /// What's typed, kept in the drafts so it outlasts the box being built again.
    private var draft: String {
        get { drafts.comments[revealID] ?? "" }
        nonmutating set { drafts.comments[revealID] = newValue.isEmpty ? nil : newValue }
    }

    private var canPost: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isPosting }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            AvatarView(user: session.currentUser, size: avatarSize)
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: Binding(get: { draft }, set: { draft = $0 }))
                        .scrollContentBackground(.hidden)
                        .focused($isFocused)
                        .linksPastedAddresses(in: Binding(get: { draft }, set: { draft = $0 }))
                        .disabled(isPosting)
                    if draft.isEmpty {
                        Text(placeholder)
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }
                .scaledFont(.callout)
                .frame(height: 64)
                .padding(6)
                .background(Color.textBackground, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(isFocused ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary)))

                HStack(spacing: 8) {
                    Button(postTitle) { Task { await send() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canPost)
                        .keyboardShortcut(isFocused ? KeyboardShortcut(.return, modifiers: .command) : nil)
                        .help("Post (⌘↩)")
                    Button("Cancel") {
                        draft = ""
                        onEnd()
                    }
                    .disabled(isPosting)
                    if isPosting { ProgressView().controlSize(.small) }
                }
                .controlSize(.small)
                if let error { ErrorLabel(message: error) }
            }
        }
        .id(revealID)
        .onAppear { if takesFocus { isFocused = true } }
        #if os(iOS)
        // iOS keeps only the caret above the keyboard; bring up the buttons too.
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
            if isFocused { reveal(revealID) }
        }
        #endif
    }

    private func send() async {
        guard canPost else { return }
        isPosting = true
        error = nil
        do {
            try await post(draft)
            draft = ""
            onEnd()
        } catch {
            self.error = "Couldn't post: \(error.localizedDescription)"
        }
        isPosting = false
    }
}

#if os(macOS)
/// The Mac's checkbox drawn by SwiftUI instead of AppKit, which made it the
/// slowest control on a priority row to build and lay out. It looks as
/// AppKit's does: grey until ticked, then the accent color with a white
/// check, grey again while the window is in the background, and faded while
/// disabled. A click that brings the window forward ticks it, as with AppKit's.
struct DrawnCheckboxStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            EmptyView()
        }
        .buttonStyle(DrawnCheckboxButtonStyle(isOn: configuration.isOn))
        .allowsWindowActivationEvents()
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
        }
    }
}

extension ToggleStyle where Self == DrawnCheckboxStyle {
    static var drawnCheckbox: Self { Self() }
}

private struct DrawnCheckboxButtonStyle: ButtonStyle {
    let isOn: Bool

    func makeBody(configuration: Configuration) -> some View {
        DrawnCheckbox(isOn: isOn, isPressed: configuration.isPressed)
    }
}

/// Matched to AppKit's on macOS 26: a 12, 14, 16 or 18 point box by control
/// size, sitting with its middle 5 points above the text's baseline (4 when
/// small), in the same fills.
private struct DrawnCheckbox: View {
    let isOn: Bool
    let isPressed: Bool

    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: side * 0.3, style: .continuous)
        let lift = aboveBaseline
        shape
            .fill(fill)
            .overlay {
                if isOn {
                    Image(systemName: "checkmark")
                        .font(.system(size: side * 0.7, weight: .bold))
                        .foregroundStyle(appearsActive ? Color.white : Color.primary)
                }
            }
            .overlay {
                if isPressed { shape.fill(.black.opacity(0.12)) }
            }
            .frame(width: side, height: side)
            .opacity(isEnabled ? 1 : 0.5)
            .contentShape(Rectangle())
            .alignmentGuide(.firstTextBaseline) { $0.height / 2 + lift }
            .alignmentGuide(.lastTextBaseline) { $0.height / 2 + lift }
    }

    private var side: CGFloat {
        switch controlSize {
        case .mini: 12
        case .small: 14
        case .regular: 16
        default: 18
        }
    }

    private var aboveBaseline: CGFloat {
        switch controlSize {
        case .mini, .small: 4
        default: 5
        }
    }

    private var fill: Color {
        if !isOn { return Color(nsColor: .systemFill) }
        if appearsActive { return .accentColor }
        return colorScheme == .dark ? .white.opacity(0.14) : .black.opacity(0.14)
    }
}

/// Calls `body` once the field showing `text` is being edited. A newly
/// focused field gets the field editor a turn or two of the run loop later,
/// more while rows around it come and go.
private func whenEditing(_ text: String, tries: Int = 5, _ body: @escaping (NSWindow, NSTextView) -> Void) {
    DispatchQueue.main.async {
        if let window = NSApp.keyWindow, let editor = window.firstResponder as? NSTextView, editor.string == text {
            window.layoutIfNeeded()
            body(window, editor)
        } else if tries > 0 {
            whenEditing(text, tries: tries - 1, body)
        }
    }
}

/// Where a click lands in `text` if `editor` showed it, measured from the
/// top-left corner of its first line, for a field that shows other text.
private func insertionIndex(in text: String, at click: CGPoint, laidOutLike editor: NSTextView) -> Int {
    let storage = NSTextStorage(string: text, attributes: editor.typingAttributes)
    let layout = NSLayoutManager()
    storage.addLayoutManager(layout)
    let container = NSTextContainer(size: NSSize(width: editor.textContainer?.size.width ?? editor.bounds.width, height: .greatestFiniteMagnitude))
    container.lineFragmentPadding = editor.textContainer?.lineFragmentPadding ?? 0
    layout.addTextContainer(container)
    var fraction: CGFloat = 0
    let index = layout.characterIndex(for: NSPoint(x: container.lineFragmentPadding + click.x, y: click.y), in: container,
                                      fractionOfDistanceBetweenInsertionPoints: &fraction)
    return index + (fraction > 0.5 ? 1 : 0)
}

private extension View {
    /// Takes clicks out to `insets` around the view without moving it, so
    /// a gesture after this still reports where they land in its own space.
    func clickable(outTo insets: EdgeInsets) -> some View {
        padding(insets)
            .contentShape(Rectangle())
            .padding(EdgeInsets(top: -insets.top, leading: -insets.leading, bottom: -insets.bottom, trailing: -insets.trailing))
    }

    /// While the field is focused, a click anywhere else in the app ends its
    /// edit, as in Reminders; the click still does what it would. `text` is
    /// what the field shows, to know it once it's being edited.
    func endsEditingOnClickOutside(isFocused: Bool, text: String) -> some View {
        modifier(EndsEditingOnClickOutside(isFocused: isFocused, text: text))
    }
}

private struct EndsEditingOnClickOutside: ViewModifier {
    let isFocused: Bool
    let text: String

    @State private var monitor: Any?

    func body(content: Content) -> some View {
        content
            .onChange(of: isFocused, initial: true) { if isFocused { start() } else { stop() } }
            .onDisappear(perform: stop)
    }

    private func start() {
        whenEditing(text) { _, editor in
            guard monitor == nil else { return }
            let field = editor.delegate as? NSView ?? editor
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak field] event in
                // Only while this field is still the one being edited.
                guard let field, let window = field.window,
                      let editor = window.firstResponder as? NSTextView,
                      (editor.delegate as? NSView ?? editor) === field else { return event }
                if event.window === window, field.bounds.contains(field.convert(event.locationInWindow, from: nil)) {
                    return event
                }
                window.makeFirstResponder(nil)
                return event
            }
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

#endif

private extension View {
    /// Pasting a web address over selected text in the field makes that text
    /// a link to it, written `[text](address)` until it's saved.
    func linksPastedAddresses(in text: Binding<String>) -> some View {
        onChange(of: text.wrappedValue) { old, new in
            #if os(macOS)
            guard let paste = ADFNode.linkingPaste(from: old, to: new, pasted: { NSPasteboard.general.string(forType: .string) })
            else { return }
            // Typed into the field, so the caret ends up after the link and
            // Undo goes back to the address as pasted.
            DispatchQueue.main.async {
                guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.string == new else { return }
                editor.insertText(paste.link, replacementRange: NSRange(paste.range, in: new))
            }
            #else
            guard let paste = ADFNode.linkingPaste(from: old, to: new, pasted: { ADFNode.insertedWebAddress(from: old, to: new) })
            else { return }
            text.wrappedValue = new.replacingCharacters(in: paste.range, with: paste.link)
            #endif
        }
    }
}

/// The field at the end of the selected day for a new priority. Return adds
/// it and stays for the next. What's typed sits in the drafts, which only
/// this field reads, so a keystroke updates the field alone instead of
/// every day, item and comment.
private struct AddPriorityField: View {
    let day: PriorityDay
    let model: PrioritiesModel
    /// What one is called: "priority", "question".
    let itemName: String

    @Environment(PriorityDrafts.self) private var drafts
    @FocusState private var isFocused: Bool
    #if os(iOS)
    @Environment(\.revealInPriorities) private var reveal
    private static let revealID = "addField"
    #endif

    private var text: String {
        get { drafts.newPriority }
        nonmutating set { drafts.newPriority = newValue }
    }

    #if os(iOS)
    /// Reminders' "New Reminder" row, typed into in place.
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "plus.circle.fill")
                    .scaledFont(.title3)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: PriorityItemRow.checkWidth)
                // Return adds it and stays for the next; the checkmark in the
                // navigation bar adds it and closes the keyboard.
                TextField("New \(itemName.capitalized)", text: Bindable(drafts).newPriority, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($isFocused)
                    .linksPastedAddresses(in: Bindable(drafts).newPriority)
                    .onChange(of: text) { old, new in
                        guard isReturnKeystroke(from: old, to: new) else { return }
                        text = old
                        add()
                    }
            }
            if isFocused {
                PriorityEditHint(badge: "Adding", hints: [])
                    .padding(.leading, PriorityItemRow.checkWidth + PriorityItemRow.lineSpacing)
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, isFocused ? 10 : 0)
        .background {
            if isFocused { PriorityEditFill(cornerRadius: 10) }
        }
        .overlay {
            if isFocused { PriorityEditBorder(cornerRadius: 10) }
        }
        .padding(.horizontal, isFocused ? -10 : 0)
        .id(Self.revealID)
        // The keyboard doesn't make room as a new priority grows a line, so
        // keep the field's last line in view.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { old, new in
            if isFocused, new > old { reveal(Self.revealID) }
        }
        .toolbar {
            if isFocused {
                ToolbarItem(placement: .confirmationAction) {
                    DoneEditingButton {
                        add(refocus: false)
                        isFocused = false
                    }
                }
            }
        }
    }
    #else
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: "plus")
                    .foregroundStyle(isFocused ? Color.accentColor : .secondary)
                    .frame(width: PriorityItemRow.checkWidth)
                TextField("Add a \(itemName)…", text: Bindable(drafts).newPriority, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .focused($isFocused)
                    .linksPastedAddresses(in: Bindable(drafts).newPriority)
                    .onSubmit { add() }
                    .onEscape { isFocused = false }
            }
            if isFocused {
                PriorityEditHint(badge: "Adding", hints: [("↩", "add"), ("Esc", "done")])
                    .padding(.leading, PriorityItemRow.checkWidth + PriorityItemRow.lineSpacing)
            }
        }
        .padding(.horizontal, isFocused ? 8 : 0)
        .padding(.vertical, isFocused ? 5 : 0)
        .background {
            if isFocused { PriorityEditFill(cornerRadius: 7) }
        }
        .overlay {
            if isFocused { PriorityEditBorder(cornerRadius: 7) }
        }
        .padding(.horizontal, isFocused ? -8 : 0)
        .padding(.vertical, isFocused ? -5 : 0)
        .padding(.top, 2)
        .zIndex(isFocused ? 1 : 0)
    }
    #endif

    /// `refocus` puts the cursor back in the field for the next entry.
    private func add(refocus: Bool = true) {
        guard model.add(text, to: day) != nil else { return }
        text = ""
        if refocus { isFocused = true }
    }
}

/// Elevated, softly tinted surface behind a priority cell while it is being
/// edited, distinct from the flat hover highlight and plain resting row.
private struct PriorityEditFill: View {
    let cornerRadius: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        ZStack {
            shape
                .fill(Color.textBackground)
                .shadow(color: .black.opacity(0.06), radius: 4, y: 1)
            shape.fill(Color.accentColor.opacity(0.045))
        }
    }
}

/// Subtle accent border around an editing priority cell.
private struct PriorityEditBorder: View {
    let cornerRadius: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .strokeBorder(Color.accentColor.opacity(0.40), lineWidth: 1)
            .allowsHitTesting(false)
    }
}

/// A wavy rule across the pane with a label in the middle, like a chat
/// app's "New" marker.
private struct SquigglyDivider: View {
    let title: String

    /// White in dark mode; black in light mode, where white wouldn't show.
    private static let color = Color.primary

    var body: some View {
        HStack(spacing: 12) {
            wave
            Text(title)
                .scaledFont(.callout)
                .foregroundStyle(.secondary)
                .fixedSize()
            wave
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isHeader)
    }

    private var wave: some View {
        Squiggle()
            .stroke(Self.color, style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
            .frame(height: 4)
            .frame(maxWidth: .infinity)
    }
}

/// A sine-like wave across its rect, peak to trough its height, with the
/// wavelength stretched slightly so whole half-waves fill the width.
nonisolated private struct Squiggle: Shape {
    var wavelength: CGFloat = 9

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.width > 0 else { return path }
        let count = max(1, (rect.width / (wavelength / 2)).rounded())
        let half = rect.width / count
        // A quadratic curve peaks halfway to its control point.
        let reach = rect.height
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        for index in 0..<Int(count) {
            let x = rect.minX + CGFloat(index) * half
            let y = index.isMultiple(of: 2) ? rect.midY - reach : rect.midY + reach
            path.addQuadCurve(to: CGPoint(x: x + half, y: rect.midY),
                              control: CGPoint(x: x + half / 2, y: y))
        }
        return path
    }
}

/// Compact inline badge and keyboard hints tucked beneath an active priority editor.
private struct PriorityEditHint: View {
    let badge: String
    let hints: [(key: String, label: String)]

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 3) {
                Image(systemName: "pencil")
                Text(badge)
            }
            .scaledFont(.caption2.weight(.medium))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.accentColor.opacity(0.11), in: Capsule())

            #if os(macOS)
            HStack(spacing: 8) {
                ForEach(Array(hints.enumerated()), id: \.offset) { _, hint in
                    HStack(spacing: 3) {
                        Text(hint.key)
                            .scaledFont(.caption2.weight(.medium))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 3.5))
                            .overlay(RoundedRectangle(cornerRadius: 3.5).strokeBorder(.quaternary))
                        Text(hint.label)
                            .scaledFont(.caption2)
                    }
                }
            }
            .foregroundStyle(.secondary)
            #endif
        }
        .allowsHitTesting(false)
    }
}

/// A priority being typed under another, as after Return in Reminders.
/// Return adds it and starts the next one below; blank text isn't added. On
/// the Mac, Esc or a click elsewhere drops it unsaved; on iOS, leaving it
/// keeps what was typed, as Reminders does there.
private struct NewPriorityRow: View {
    /// What one is called: "priority", "question".
    let itemName: String
    /// Return was pressed with this text.
    let onSubmit: (String) -> Void
    /// The row was left with this text in it.
    let onEnd: (String) -> Void

    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        #if os(iOS)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                line
                PriorityEditHint(badge: "New", hints: [])
                    .padding(.leading, PriorityItemRow.checkWidth + PriorityItemRow.lineSpacing)
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 10)
            .background { PriorityEditFill(cornerRadius: 10) }
            .overlay { PriorityEditBorder(cornerRadius: 10) }
            .padding(.horizontal, -10)
            Divider()
                .padding(.leading, PriorityItemRow.checkWidth + 12)
                .opacity(0)
        }
        #else
        VStack(alignment: .leading, spacing: 5) {
            line
            PriorityEditHint(badge: "New", hints: [("↩", "add & next"), ("Esc", "cancel")])
                .padding(.leading, PriorityItemRow.checkWidth + PriorityItemRow.lineSpacing)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background { PriorityEditFill(cornerRadius: 7) }
        .overlay { PriorityEditBorder(cornerRadius: 7) }
        .padding(.horizontal, -8)
        .padding(.vertical, -5)
        .zIndex(1)
        #endif
    }

    private var line: some View {
        HStack(alignment: Self.alignment, spacing: PriorityItemRow.lineSpacing) {
            #if os(iOS)
            Image(systemName: "circle")
                .scaledFont(.title3.weight(.light))
                .foregroundStyle(Color.secondary.opacity(0.6))
                .frame(width: PriorityItemRow.checkWidth)
            #else
            Toggle("", isOn: .constant(false))
                .toggleStyle(.drawnCheckbox)
                .labelsHidden()
                .disabled(true)
            #endif
            TextField("New \(itemName.capitalized)", text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...6)
                .focused($isFocused)
                .linksPastedAddresses(in: $text)
                #if os(macOS)
                .onSubmit(submit)
                .endsEditingOnClickOutside(isFocused: isFocused, text: text)
                #else
                .onChange(of: text) { old, new in
                    guard isReturnKeystroke(from: old, to: new) else { return }
                    text = old
                    submit()
                }
                .toolbar {
                    if isFocused {
                        ToolbarItem(placement: .confirmationAction) {
                            DoneEditingButton { isFocused = false }
                        }
                    }
                }
                #endif
                .onEscape(perform: end)
                .onChange(of: isFocused) { if !isFocused { end() } }
        }
        // After the Return that made this row has finished with the field it came from.
        .onAppear { DispatchQueue.main.async { isFocused = true } }
        // Let go with its day, far off screen, it's left as when the focus goes.
        .onDisappear(perform: end)
    }

    #if os(iOS)
    /// As in the add row: an empty multi-line field has no first baseline
    /// here, so lining up on it drops the field a line.
    private static let alignment = VerticalAlignment.center
    #else
    private static let alignment = VerticalAlignment.firstTextBaseline
    #endif

    // Each empties the field first, so the focus change that follows doesn't
    // hand the same text on again.
    private func submit() {
        let value = text
        text = ""
        onSubmit(value)
    }

    private func end() {
        let value = text
        text = ""
        onEnd(value)
    }
}


#if os(iOS)
/// Whether an edit is the Return key: one character more, and it's a line
/// break. (Return types one into a multi-line field instead of submitting.)
private func isReturnKeystroke(from old: String, to new: String) -> Bool {
    new.count == old.count + 1 && new.filter(\.isNewline).count == old.filter(\.isNewline).count + 1
}

/// A button behind a row, revealed by swiping it.
private struct SwipeAction {
    let title: String
    let tint: Color
    let action: () -> Void
}

/// Swiping a row left reveals its actions behind it, as in Mail; a swipe
/// back, a tap, scrolling or opening another row closes it.
private struct SwipeToRevealActions: ViewModifier {
    @Binding var isOpen: Bool
    /// Off while the row is being edited, so drags select text.
    let isEnabled: Bool
    /// Left to right, the last at the row's edge.
    let actions: [SwipeAction]

    @State private var offset: CGFloat = 0
    @State private var startOffset: CGFloat = 0
    private static let buttonWidth: CGFloat = 74
    private var openOffset: CGFloat { -Self.buttonWidth * CGFloat(actions.count) }

    func body(content: Content) -> some View {
        content
            .offset(x: offset)
            .background(alignment: .trailing) {
                HStack(spacing: 0) {
                    ForEach(actions, id: \.title) { button($0.title, tint: $0.tint, action: $0.action) }
                }
                .frame(width: max(0, -offset))
                .clipped()
            }
            .gesture(SidewaysPan(isEnabled: isEnabled, allowsRightward: isOpen) {
                startOffset = offset
                isOpen = true
            } onChanged: { translation in
                let target = startOffset + translation
                // Past fully open it stretches, with resistance.
                offset = target < openOffset ? openOffset + (target - openOffset) / 3 : min(0, target)
            } onEnded: { translation, velocity in
                let target = startOffset + translation
                settle(open: velocity < -300 || (velocity < 300 && target < openOffset / 2))
            })
            .onChange(of: isOpen) { if !isOpen { settle(open: false) } }
            .onChange(of: isEnabled) { if !isEnabled { isOpen = false } }
    }

    private func button(_ title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button {
            isOpen = false
            action()
        } label: {
            // The color takes its share of what's revealed; the title keeps its size.
            tint
                .overlay {
                    Text(title)
                        .scaledFont(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .fixedSize()
                }
                .clipped()
        }
        .buttonStyle(.plain)
    }

    private func settle(open: Bool) {
        withAnimation(.snappy) { offset = open ? openOffset : 0 }
        if isOpen != open { isOpen = open }
    }
}

/// A pan that starts only when the finger moves sideways, so the page still
/// scrolls under it; leftward only, unless the row is open.
private struct SidewaysPan: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    let allowsRightward: Bool
    let onBegan: () -> Void
    let onChanged: (_ translation: CGFloat) -> Void
    let onEnded: (_ translation: CGFloat, _ velocity: CGFloat) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        recognizer.isEnabled = isEnabled
        context.coordinator.allowsRightward = allowsRightward
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let translation = recognizer.translation(in: recognizer.view).x
        switch recognizer.state {
        case .began:
            onBegan()
            onChanged(translation)
        case .changed:
            onChanged(translation)
        case .ended, .cancelled:
            onEnded(translation, recognizer.velocity(in: recognizer.view).x)
        default:
            break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var allowsRightward = false

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            return abs(velocity.x) > abs(velocity.y) && (velocity.x < 0 || allowsRightward)
        }
    }
}

/// The checkmark Reminders shows in the navigation bar while you type: it
/// saves, which leaves the keyboard's Return key for line breaks.
private struct DoneEditingButton: View {
    let action: () -> Void

    var body: some View {
        if #available(iOS 26, *) {
            Button(role: .confirm, action: action)
        } else {
            Button("Done", action: action)
                .fontWeight(.semibold)
        }
    }
}

private extension EnvironmentValues {
    /// Scrolls the priorities so the view with this id sits just above the
    /// keyboard, for a field with buttons below it that the keyboard would hide.
    @Entry var revealInPriorities: (String) -> Void = { _ in }
}
#endif
