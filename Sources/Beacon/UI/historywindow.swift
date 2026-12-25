// Draws what historymodel.swift has prepared, and owns the window. Everything that can go wrong
// without a screen is decided there, because views and windows have no tests.
//
// The charts hide the axes of Swift Charts. Labels of different width would move the plots, and
// then a time would no longer stand at the same place in all three.

import AppKit
import Charts
import SwiftUI

// MARK: - Window content

/// Shows the values it was made with. The controller makes a new one after every change, so
/// nothing in here reads or waits.
struct HistoryView: View {
    let overview: OverviewPane
    let content: HistoryFeed.Content
    let range: HistoryRange
    let select: (HistoryRange) -> Void
    let reload: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            overview
            Divider()
            Picker("Range", selection: Binding(get: { range }, set: { select($0) })) {
                ForEach(HistoryRange.allCases) { range in
                    Text(range.title).tag(range)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(10)
            Divider()
            page.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var page: some View {
        switch content {
        case .loading:
            ProgressView()
        case .failed(let message):
            ContentUnavailableView {
                Label("Cannot read the history", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again", action: reload)
            }
        case .ready(let model):
            if model.isEmpty {
                empty(model.range)
            } else {
                filled(model)
            }
        }
    }

    private func empty(_ range: HistoryRange) -> some View {
        ContentUnavailableView {
            Label("No history yet", systemImage: "chart.xyaxis.line")
        } description: {
            Text("There are no readings from the \(range.title.lowercased()). Beacon records while it is running.")
        }
    }

    /// The last picture stays while another range is read. It fades only if that takes a while,
    /// because a short read would flicker.
    private func filled(_ model: HistoryModel) -> some View {
        let isCurrent = model.range == range
        return HistoryPage(model: model)
            .animation(isCurrent ? .default : .default.delay(0.2)) { page in
                page.opacity(isCurrent ? 1 : 0.4)
            }
    }
}

private struct HistoryPage: View {
    let model: HistoryModel

    var body: some View {
        GeometryReader { page in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HistoryTiles(tiles: model.tiles)
                    Text(model.summary.coverage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    HistoryLegend()
                    HistoryCharts(model: model, height: HistoryStyle.layout.chartHeight(inPage: page.size.height))
                    HistoryEvents(rows: model.rows, unlisted: model.unlistedEvents)
                }
                .padding(16)
            }
        }
    }
}

private struct HistoryTiles: View {
    let tiles: [HistoryModel.Tile]

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), alignment: .topLeading)],
                  alignment: .leading, spacing: 12) {
            ForEach(tiles) { tile in
                VStack(alignment: .leading, spacing: 2) {
                    Text(tile.title).font(.caption).foregroundStyle(.secondary)
                    Text(tile.value).font(.title2.weight(.semibold))
                    if !tile.detail.isEmpty {
                        Text(tile.detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

// MARK: - Style

/// Shared by the charts and their legend.
private enum HistoryStyle {
    static let layout = HistoryLayout()

    static let reading = Color.blue
    static let line = StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
    static let band = Color.blue.opacity(0.25)

    /// The shade alone is too pale to be seen by everyone, so each outage also has a solid bar on top.
    static let outage = Color.red
    static let outageShade = Color.red.opacity(0.2)
    static let outageBar: CGFloat = 4

    static let rule = Color.primary.opacity(0.5)
    static let roam = StrokeStyle(lineWidth: 1)
    static let networkChange = StrokeStyle(lineWidth: 1, dash: [3, 3])

    static let grid = Color(nsColor: .separatorColor)
    static let limit = Color(nsColor: .tertiaryLabelColor)
    static let limitLine = StrokeStyle(lineWidth: 1, dash: [6, 4])
}

private struct HistoryLegend: View {
    var body: some View {
        HStack(spacing: 16) {
            entry("Outage", width: 16) {
                HistoryStyle.outageShade.overlay(alignment: .top) {
                    HistoryStyle.outage.frame(height: HistoryStyle.outageBar)
                }
            }
            entry("Roam", width: 4) {
                HistoryUpright().stroke(HistoryStyle.rule, style: HistoryStyle.roam)
            }
            entry("Network change", width: 4) {
                HistoryUpright().stroke(HistoryStyle.rule, style: HistoryStyle.networkChange)
            }
            entry("Weakest signal", width: 16) {
                VStack(spacing: 0) {
                    HistoryStyle.reading.frame(height: 2)
                    HistoryStyle.band.frame(height: 6)
                }
            }
        }
        .fixedSize()
        // It explains marks that VoiceOver does not read. The list of events has them in words.
        .accessibilityHidden(true)
    }

    private func entry<Symbol: View>(_ name: String, width: CGFloat, @ViewBuilder symbol: () -> Symbol) -> some View {
        HStack(spacing: 5) {
            symbol().frame(width: width, height: 12)
            Text(name).font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct HistoryUpright: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        return path
    }
}

// MARK: - Charts

/// All charts above one row of times. The pointer moves one rule in all of them.
private struct HistoryCharts: View {
    let model: HistoryModel
    let height: CGFloat
    /// A place on the time axis from 0 to 1. A time would leave the pointer at every refresh.
    /// This is what `@State` stands for. In the SDK of macOS 27 `@State` is a macro, and the
    /// Command Line Tools have no plugin for it.
    fileprivate var pointer = State<Double?>(initialValue: nil)

    var body: some View {
        let readout = pointer.wrappedValue.map { model.readout(at: $0) }
        VStack(spacing: 14) {
            ForEach(model.metrics) { metric in
                HistoryChart(model: model, metric: metric, readout: readout, height: height)
            }
            HistoryTimes(model: model)
        }
        .overlay { HistoryPointer(place: pointer.projectedValue) }
    }
}

/// Finds the pointer over the charts and everything between them, so that the rule does not
/// vanish on the way from one chart to the next.
private struct HistoryPointer: View {
    @Binding var place: Double?

    var body: some View {
        GeometryReader { area in
            Color.clear
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let point):
                        place = HistoryStyle.layout.place(ofX: point.x, inWidth: area.size.width)
                    case .ended:
                        place = nil
                    }
                }
        }
    }
}

private struct HistoryChart: View {
    let model: HistoryModel
    let metric: HistoryModel.Metric
    let readout: HistoryModel.Readout?
    let height: CGFloat

    var body: some View {
        VStack(spacing: 8) {
            title
            HStack(spacing: HistoryStyle.layout.gap) {
                HistoryLabels(items: numbers, alignment: .trailing)
                    .frame(width: HistoryStyle.layout.numbers)
                HistoryPlot(interval: model.interval, ticks: model.ticks, shades: model.shades,
                            markers: model.markers, metric: metric, height: height)
                    .equatable()
                    .overlay { note }
                    .overlay(alignment: .leading) { rule }
                HistoryLabels(items: names, alignment: .leading)
                    .frame(width: HistoryStyle.layout.names)
            }
            .frame(height: height)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(metric.kind.title)
    }

    private var title: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(metric.kind.title).font(.headline).fixedSize()
            Spacer(minLength: 0)
            Text(readout?.text(metric.kind) ?? "")
                .font(.callout)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }

    @ViewBuilder
    private var note: some View {
        if let note = metric.note {
            Text(note).font(.callout).foregroundStyle(.secondary)
        }
    }

    /// Drawn above the plot and not in it, so that a move of the pointer does not draw the plot again.
    @ViewBuilder
    private var rule: some View {
        if let readout {
            GeometryReader { plot in
                Color.primary
                    .frame(width: 1)
                    .offset(x: plot.size.width * model.position(of: readout.at) - 0.5)
            }
            .allowsHitTesting(false)
        }
    }

    private var numbers: [HistoryLabels.Item] {
        metric.marks.map { .init(position: metric.position(of: $0), text: String(format: "%.0f", $0)) }
    }

    private var names: [HistoryLabels.Item] {
        metric.limits.map { limit in
            .init(position: metric.position(of: limit.value), text: "\(limit.label) \(String(format: "%.0f", limit.value))")
        }
    }
}

/// Texts beside a plot, each at the height of its value.
private struct HistoryLabels: View {
    struct Item: Identifiable {
        /// From 0 at the lower edge to 1 at the upper edge.
        let position: Double
        let text: String

        var id: Double { position }
    }

    let items: [Item]
    let alignment: Alignment

    var body: some View {
        GeometryReader { column in
            ForEach(items) { item in
                Text(item.text)
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .frame(width: column.size.width, alignment: alignment)
                    .position(x: column.size.width / 2, y: column.size.height * (1 - item.position))
            }
        }
        .accessibilityHidden(true)
    }
}

/// The labels of the time axis that all charts share.
private struct HistoryTimes: View {
    let model: HistoryModel

    var body: some View {
        GeometryReader { row in
            ForEach(model.ticks) { tick in
                Text(tick.label)
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .position(x: row.size.width * model.position(of: tick.at), y: row.size.height / 2)
            }
        }
        .frame(height: 12)
        .padding(.leading, HistoryStyle.layout.numbers + HistoryStyle.layout.gap)
        .padding(.trailing, HistoryStyle.layout.names + HistoryStyle.layout.gap)
        .accessibilityHidden(true)
    }
}

/// The marks of one chart, from the back to the front. Equatable, so that SwiftUI draws it again
/// only for new values. Stores only the chart's own slice of the model, so hover moves and
/// overview updates do not deep-compare unrelated state.
private struct HistoryPlot: View, Equatable {
    let interval: DateInterval
    let ticks: [HistoryModel.Tick]
    let shades: [DateInterval]
    let markers: [HistoryModel.Marker]
    let metric: HistoryModel.Metric
    let height: CGFloat

    var body: some View {
        Chart {
            grid
            outages
            limits
            eventMarkers
            band
            lines
        }
        .chartXScale(domain: interval.start...interval.end, range: .plotDimension)
        .chartYScale(domain: metric.domain, range: .plotDimension)
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
    }

    @ChartContentBuilder
    private var grid: some ChartContent {
        ForEach(metric.marks, id: \.self) { mark in
            RuleMark(y: .value("Grid", mark))
                .foregroundStyle(HistoryStyle.grid)
                .lineStyle(StrokeStyle(lineWidth: 1))
                .accessibilityHidden(true)
        }
        ForEach(ticks) { tick in
            RuleMark(x: .value("Grid", tick.at))
                .foregroundStyle(HistoryStyle.grid)
                .lineStyle(StrokeStyle(lineWidth: 1))
                .accessibilityHidden(true)
        }
    }

    @ChartContentBuilder
    private var outages: some ChartContent {
        let low = metric.domain.lowerBound, high = metric.domain.upperBound
        let bar = high - (high - low) * Double(HistoryStyle.outageBar / height)
        ForEach(shades, id: \.start) { shade in
            RectangleMark(xStart: .value("Start", shade.start), xEnd: .value("End", shade.end),
                          yStart: .value("Low", low), yEnd: .value("High", high))
                .foregroundStyle(HistoryStyle.outageShade)
                .accessibilityHidden(true)
            RectangleMark(xStart: .value("Start", shade.start), xEnd: .value("End", shade.end),
                          yStart: .value("Low", bar), yEnd: .value("High", high))
                .foregroundStyle(HistoryStyle.outage)
                .accessibilityHidden(true)
        }
    }

    private var limits: some ChartContent {
        ForEach(metric.limits) { limit in
            RuleMark(y: .value("Limit", limit.value))
                .foregroundStyle(HistoryStyle.limit)
                .lineStyle(HistoryStyle.limitLine)
                .accessibilityHidden(true)
        }
    }

    private var eventMarkers: some ChartContent {
        ForEach(markers) { marker in
            RuleMark(x: .value("Time", marker.at))
                .foregroundStyle(HistoryStyle.rule)
                .lineStyle(marker.kind == .roam ? HistoryStyle.roam : HistoryStyle.networkChange)
                .accessibilityHidden(true)
        }
    }

    /// From the average down to the weakest reading. Only the signal has one.
    private var band: some ChartContent {
        ForEach(metric.kind == .signal ? metric.lines : []) { line in
            ForEach(line.vertices) { vertex in
                AreaMark(x: .value("Time", vertex.at), yStart: .value("Weakest", vertex.low),
                         yEnd: .value("Average", vertex.value), series: .value("Part", "\(line.id)"))
                    .foregroundStyle(HistoryStyle.band)
                    .accessibilityHidden(true)
            }
        }
    }

    /// Without the series, Charts would connect the lines across a gap.
    private var lines: some ChartContent {
        ForEach(metric.lines) { line in
            ForEach(line.vertices) { vertex in
                LineMark(x: .value("Time", vertex.at), y: .value(metric.kind.title, vertex.value),
                         series: .value("Part", "\(line.id)"))
                    .foregroundStyle(HistoryStyle.reading)
                    .lineStyle(HistoryStyle.line)
            }
        }
    }
}

// MARK: - Events

private struct HistoryEvents: View {
    let rows: [HistoryModel.Row]
    let unlisted: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Events").font(.headline)
            if rows.isEmpty {
                Text("None were recorded in this time.").foregroundStyle(.secondary)
            }
            ForEach(rows) { row in
                HistoryEventRow(row: row, timeWidth: timeWidth)
            }
            if unlisted > 0 {
                Text("and \(unlisted) earlier").foregroundStyle(.secondary)
            }
        }
    }

    /// Room for the longest time, so that the titles line up. Some rows have a date, others only
    /// the time of day.
    private var timeWidth: CGFloat { 8 * CGFloat(rows.map(\.time.count).max() ?? 0) }
}

private struct HistoryEventRow: View {
    let row: HistoryModel.Row
    let timeWidth: CGFloat

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(row.kind == .outage ? HistoryStyle.outage : Color.secondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(row.time)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: timeWidth, alignment: .leading)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) { texts }
                VStack(alignment: .leading, spacing: 2) { texts }
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var texts: some View {
        Text(row.title)
        if !row.detail.isEmpty {
            Text(row.detail).foregroundStyle(.secondary)
        }
    }

    private var symbol: String {
        switch row.kind {
        case .outage: return "exclamationmark.triangle.fill"
        case .roam: return "arrow.left.arrow.right"
        case .networkChange: return "network"
        }
    }
}

// MARK: - Window

/// Safety net for Command-W when Beacon runs as an accessory app or without a main menu.
private final class HistoryWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        // `characters` has the letter of the shortcut even on a keyboard that has no Latin letters.
        guard modifiers == .command, event.characters?.lowercased() == "w" else { return false }
        performClose(nil)
        return true
    }
}

/// Opens the window: the state of the connection now, and the history below it. The window, its
/// views, the data and the timer exist only while it is open.
@MainActor
final class HistoryWindowController: NSObject, NSWindowDelegate {
    private static let frameName = "BeaconHistory"

    private(set) var window: NSWindow?
    private(set) var feed: HistoryFeed?
    /// What the upper part shows.
    private(set) var overview = Overview() {
        didSet { if overview != oldValue { draw() } }
    }
    var currentOverview: () -> Overview = { Overview() }
    var runSpeedTest: () -> Void = {}
    var openMenu: () -> Void = {}
    private var page: NSHostingView<HistoryView>?
    private let history: any HistoryReading

    init(history: any HistoryReading) {
        self.history = history
        super.init()
    }

    /// Opens the window, or brings the open one to the front.
    func show() {
        overview = currentOverview()
        let app = NSApplication.shared
        let window = self.window ?? open()
        if window.isMiniaturized { window.deminiaturize(nil) }
        // An app without a Dock icon is not active when its menu closes. Without this, the window
        // opens behind the windows of the active app and gets no keys.
        app.unhideWithoutActivation()
        app.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        feed?.setVisible(true)
    }

    private func open() -> NSWindow {
        let feed = HistoryFeed(history: history)
        let page = NSHostingView(rootView: view(feed))
        // The person sets the size of the window, not its content.
        page.sizingOptions = []
        feed.onChange = { [weak self] in self?.draw() }

        let window = HistoryWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 780),
                                   styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                   backing: .buffered, defer: false)
        window.title = "Beacon"
        window.contentView = page
        window.contentMinSize = NSSize(width: 480, height: 420)
        // This class releases it. AppKit would do that a second time.
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.delegate = self
        if !window.setFrameUsingName(Self.frameName) { window.center() }
        window.setFrameAutosaveName(Self.frameName)
        self.feed = feed
        self.page = page
        self.window = window
        return window
    }

    private func draw() {
        if let feed { page?.rootView = view(feed) }
    }

    private func view(_ feed: HistoryFeed) -> HistoryView {
        HistoryView(overview: OverviewPane(overview: overview, runSpeedTest: runSpeedTest, openMenu: openMenu),
                    content: feed.content, range: feed.range,
                    select: { [weak feed] range in feed?.select(range) },
                    reload: { [weak feed] in feed?.reload() })
    }

    func windowDidChangeOcclusionState(_ notification: Notification) { updateVisibility() }
    func windowDidMiniaturize(_ notification: Notification) { updateVisibility() }
    func windowDidDeminiaturize(_ notification: Notification) { updateVisibility() }

    private var canBeSeen: Bool {
        window.map { $0.occlusionState.contains(.visible) && !$0.isMiniaturized } ?? false
    }

    private func updateVisibility() {
        feed?.setVisible(canBeSeen)
        refresh()
    }

    /// Call this whenever the connection has new values. A window that nobody can see stays as it is.
    func refresh() {
        if canBeSeen { overview = currentOverview() }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window else { return }
        feed?.close()
        feed = nil
        page = nil
        self.window = nil
        window.delegate = nil
        // The next window needs the name.
        window.setFrameAutosaveName("")
        // AppKit still uses the window until the close is done, so the last reference goes one turn
        // later. The views go too, in case something else holds the window for longer.
        DispatchQueue.main.async { window.contentView = nil }
    }

    /// An app stays active when its last window has closed, and no app gets the keys then. Hiding
    /// Beacon activates the next app in line. The item in the menu bar stays, but an open About panel
    /// would disappear.
    ///
    /// The item and the menu have windows of their own, without a title bar. The menu closes just before
    /// its command opens the history or the About panel. Hiding then would take the new window away.
    static func isLeftWithoutAWindow(after closed: NSWindow?, windows: [NSWindow]) -> Bool {
        closed?.styleMask.contains(.titled) == true
            && !windows.contains { $0.isVisible && $0.styleMask.contains(.titled) }
    }
}

// MARK: - Preview

#if DEBUG
/// Invented readings, for the canvas in Xcode only.
struct HistoryWindowPreviews: PreviewProvider {
    static var previews: some View {
        ForEach([ColorScheme.light, .dark], id: \.self) { scheme in
            HistoryView(overview: OverviewPane(overview: Overview(), runSpeedTest: {}, openMenu: {}),
                        content: content, range: .hour, select: { _ in }, reload: {})
                .frame(width: 760, height: 780)
                .preferredColorScheme(scheme)
        }
    }

    private static var content: HistoryFeed.Content {
        do {
            return .ready(try HistoryModel.read(.hour, from: SampleHistory(), now: Date()))
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
#endif
