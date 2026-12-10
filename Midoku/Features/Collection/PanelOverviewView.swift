import AidokuRunner
import Nuke
import SwiftUI
import ZIPFoundation

// MARK: - Sample crop

/// Picks the part of a page worth showing in a small cell. Ordinary pages stay whole. A tall
/// webtoon page is cut where its rows turn flat (the gutters between panels), and the busiest
/// panel is framed at 3:4, so a sample shows art instead of a sliver of the whole strip.
struct MCPanelSampleProcessor: ImageProcessing {
    static let cellAspect: CGFloat = 4 / 3
    let width: CGFloat

    var identifier: String { "com.raahat.Midoku/panelSample?w=\(Int(width))" }

    func process(_ image: PlatformImage) -> PlatformImage? {
        guard let cgImage = image.cgImage ?? image.images?.first?.cgImage else { return nil }
        let crop = Self.focusRect(cgImage).flatMap { cgImage.cropping(to: $0) } ?? cgImage
        let scale = min(1, width / CGFloat(max(1, crop.width)))
        let size = CGSize(width: max(1, (CGFloat(crop.width) * scale).rounded()),
                          height: max(1, (CGFloat(crop.height) * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            context.cgContext.interpolationQuality = .high
            UIImage(cgImage: crop).draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// The 3:4 window around the busiest panel of a tall page; nil keeps the whole page.
    static func focusRect(_ image: CGImage) -> CGRect? {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        guard width > 0, height > width * 1.8 else { return nil }
        let columns = 48
        let rows = min(4096, max(8, Int((CGFloat(columns) * height / width).rounded())))
        var pixels = [UInt8](repeating: 255, count: columns * rows)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: columns, height: rows, bitsPerComponent: 8,
                                          bytesPerRow: columns, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: columns, height: rows))
            return true
        }
        guard drawn else { return nil }
        // A flat row holds one tone across: a gutter, even a coloured or graded one.
        var activity = [Int](repeating: 0, count: rows)
        for row in 0..<rows {
            var low = UInt8.max, high = UInt8.min
            for column in 2..<(columns - 2) {
                let value = pixels[row * columns + column]
                low = min(low, value)
                high = max(high, value)
            }
            activity[row] = Int(high) - Int(low)
        }
        let flat = 24, minGap = 2, minPanel = columns / 5
        var runs: [(start: Int, end: Int, score: Int)] = []
        var start: Int?
        var last = 0, score = 0
        for row in 0..<rows where activity[row] > flat {
            if let first = start, row - last > minGap {
                runs.append((start: first, end: last, score: score))
                start = nil
            }
            if start == nil { start = row; score = 0 }
            score += activity[row]
            last = row
        }
        if let first = start { runs.append((start: first, end: last, score: score)) }
        let panels = runs.filter { $0.end - $0.start + 1 >= minPanel }
        let center: CGFloat
        if let best = (panels.isEmpty ? runs : panels).max(by: { $0.score < $1.score }) {
            center = CGFloat(best.start + best.end + 1) / 2 * height / CGFloat(rows)
        } else {
            center = height / 2
        }
        let windowHeight = min(height, (width * cellAspect).rounded())
        let top = min(max(0, (center - windowHeight / 2).rounded()), height - windowHeight)
        return CGRect(x: 0, y: top, width: width, height: windowHeight)
    }
}

// MARK: - Cache

nonisolated struct MCPanelSample: Codable, Sendable {
    let page: Int
    let data: Data
}

final class MCPanelSampleSet {
    let pages: [Int]
    let images: [UIImage]
    init(pages: [Int], images: [UIImage]) { self.pages = pages; self.images = images }
    var cost: Int { images.reduce(0) { $0 + Int($1.size.width * $1.size.height * 4) } }
}

/// Finished chapter samples, kept on disk so scrolling back costs no source or image requests.
@MainActor
final class MCPanelOverviewCache {
    static let shared = MCPanelOverviewCache()
    private let memory = NSCache<NSString, MCPanelSampleSet>()
    private let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("MidokuPanelOverview")

    init() {
        memory.totalCostLimit = 16 * 1024 * 1024
    }

    static func name(chapterID: UUID, selection: MCChapterPageSelection?, count: Int) -> String {
        var name = "v1-" + chapterID.uuidString + "-n\(count)"
        if let selection {
            var hash: UInt64 = 5381
            for byte in selection.signature.utf8 { hash = (hash &* 33) &+ UInt64(byte) }
            name += "-p" + String(hash, radix: 16)
        }
        return name
    }

    private func file(_ name: String) -> URL { directory.appendingPathComponent(name + ".plist") }

    func cached(_ name: String) -> MCPanelSampleSet? {
        if let set = memory.object(forKey: name as NSString) { return set }
        guard let data = try? Data(contentsOf: file(name)),
              let samples = try? PropertyListDecoder().decode([MCPanelSample].self, from: data) else { return nil }
        let images = samples.compactMap { UIImage(data: $0.data) }
        guard !images.isEmpty, images.count == samples.count else { return nil }
        let set = MCPanelSampleSet(pages: samples.map(\.page), images: images)
        memory.setObject(set, forKey: name as NSString, cost: set.cost)
        return set
    }

    func store(_ name: String, pages: [Int], images: [UIImage]) {
        let set = MCPanelSampleSet(pages: pages, images: images)
        memory.setObject(set, forKey: name as NSString, cost: set.cost)
        let url = file(name), folder = directory
        Task.detached(priority: .utility) {
            let samples = zip(pages, images).compactMap { page, image in
                image.jpegData(compressionQuality: 0.75).map { MCPanelSample(page: page, data: $0) }
            }
            guard samples.count == pages.count else { return }
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            guard let data = try? encoder.encode(samples) else { return }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    var diskSize: Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    func removeAll() {
        memory.removeAllObjects()
        try? FileManager.default.removeItem(at: directory)
    }
}

// MARK: - Loader

/// One per overview screen. Page lists are read from downloads when present; otherwise at most two
/// extension calls run at once. Pages and images always resolve the physical source tuple.
@MainActor
final class MCPanelOverviewLoader {
    enum Outcome { case done, failed, empty, cancelled }

    static let sampleWidth: CGFloat = 320
    static let previewWidth: CGFloat = 1080
    private let store = MCCollectionStore.shared
    private var pageLists: [UUID: [AidokuRunner.Page]] = [:]
    private var pageListOrder: [UUID] = []
    private var activeRequests = 0

    static func positions(count: Int, of total: Int) -> [Int] {
        guard total > count else { return Array(0..<total) }
        // The middle of each equal stretch, which also skips opening credits and closing notes.
        return (0..<count).map { Int((Double($0) + 0.5) * Double(total) / Double(count)) }
    }

    func isCached(chapter: MCLibraryChapter, selection: MCChapterPageSelection?, count: Int) -> Bool {
        MCPanelOverviewCache.shared.cached(MCPanelOverviewCache.name(chapterID: chapter.id, selection: selection, count: count)) != nil
    }

    func load(chapter: MCLibraryChapter, selection: MCChapterPageSelection?, count: Int,
              plan: ([Int]) -> Void, sample: (Int, UIImage) -> Void) async -> Outcome {
        let name = MCPanelOverviewCache.name(chapterID: chapter.id, selection: selection, count: count)
        if let set = MCPanelOverviewCache.shared.cached(name) {
            plan(set.pages)
            for (index, image) in set.images.enumerated() { sample(index, image) }
            return .done
        }
        guard let list = await pageList(for: chapter) else { return Task.isCancelled ? .cancelled : .failed }
        let visible = selection.map { $0.indices(pageCount: list.pages.count) } ?? Array(list.pages.indices)
        guard !visible.isEmpty else { return .empty }
        let positions = Self.positions(count: count, of: visible.count)
        let pages = positions.map { $0 + 1 }
        plan(pages)
        var images: [Int: UIImage] = [:]
        let sourceKey = list.sourceKey, width = Self.sampleWidth
        await withTaskGroup(of: (Int, UIImage?).self) { group in
            for (index, position) in positions.enumerated() {
                let page = list.pages[visible[position]]
                group.addTask {
                    let image = await self.image(for: page, sourceKey: sourceKey, width: width)
                    return (index, image)
                }
            }
            for await (index, image) in group {
                guard let image else { continue }
                images[index] = image
                sample(index, image)
            }
        }
        if Task.isCancelled { return .cancelled }
        guard !images.isEmpty else { return .failed }
        if images.count == positions.count {
            MCPanelOverviewCache.shared.store(name, pages: pages, images: positions.indices.compactMap { images[$0] })
        }
        return .done
    }

    /// The same framing as the sample, sharp enough for the long-press preview.
    func previewImage(chapter: MCLibraryChapter, selection: MCChapterPageSelection?, page: Int) async -> UIImage? {
        await pageImage(chapter: chapter, selection: selection, page: page, width: Self.previewWidth)
    }

    /// How many pages the chapter shows (its split's pages for a split chapter); nil when the list can't load.
    func pageCount(chapter: MCLibraryChapter, selection: MCChapterPageSelection?) async -> Int? {
        guard let list = await pageList(for: chapter) else { return nil }
        return selection.map { $0.indices(pageCount: list.pages.count).count } ?? list.pages.count
    }

    /// One page of the chapter, framed like the samples. Pages count the chapter's visible pages from 1.
    func pageImage(chapter: MCLibraryChapter, selection: MCChapterPageSelection?, page: Int,
                   width: CGFloat = MCPanelOverviewLoader.sampleWidth) async -> UIImage? {
        guard let list = await pageList(for: chapter) else { return nil }
        let visible = selection.map { $0.indices(pageCount: list.pages.count) } ?? Array(list.pages.indices)
        guard visible.indices.contains(page - 1) else { return nil }
        return await image(for: list.pages[visible[page - 1]], sourceKey: list.sourceKey, width: width)
    }

    private func pageList(for chapter: MCLibraryChapter) async -> (pages: [AidokuRunner.Page], sourceKey: String)? {
        guard let physical = store.physical(chapter.identity) else { return nil }
        let sourceKey = physical.manga.sourceKey
        if let pages = pageLists[chapter.id] { return (pages, sourceKey) }
        let identifier = ChapterIdentifier(sourceKey: sourceKey, mangaKey: physical.manga.key, chapterKey: physical.chapter.key)
        let pages: [AidokuRunner.Page]
        if DownloadManager.shared.isChapterDownloaded(chapter: identifier) {
            pages = await DownloadManager.shared.getDownloadedPages(for: identifier)
        } else {
            guard let source = store.source(chapter.identity.listing.connectionID) else { return nil }
            while activeRequests >= 2 {
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return nil }
            }
            if let pages = pageLists[chapter.id] { return (pages, sourceKey) }
            activeRequests += 1
            defer { activeRequests -= 1 }
            do {
                pages = try await MCRequestPurpose.$thumbnail.withValue(true) {
                    try await source.getPageList(manga: physical.manga, chapter: physical.chapter)
                }
            } catch { return nil }
        }
        pageLists[chapter.id] = pages
        pageListOrder.removeAll { $0 == chapter.id }
        pageListOrder.append(chapter.id)
        while pageListOrder.count > 40 { pageLists[pageListOrder.removeFirst()] = nil }
        return (pages, sourceKey)
    }

    private func image(for page: AidokuRunner.Page, sourceKey: String, width: CGFloat) async -> UIImage? {
        let processor = MCPanelSampleProcessor(width: width)
        do {
            switch page.content {
            case .url(let url, let context):
                var request = await ReaderPageView.imageRequest(url: url, context: context, sourceKey: sourceKey)
                request.processors.append(processor)
                return try await ImagePipeline.shared.image(for: request)
            case .zipFile(let url, let filePath):
                // Read in memory: sampling a whole downloaded series must not leave extracted pages behind.
                return await Task.detached(priority: .utility) { () -> UIImage? in
                    guard let archive = try? Archive(url: url, accessMode: .read), let entry = archive.entry(at: filePath),
                          entry.uncompressedSize <= 100 * 1024 * 1024 else { return nil }
                    var data = Data()
                    guard (try? archive.extract(entry, skipCRC32: true, consumer: { data.append($0) })) != nil,
                          let image = UIImage(data: data) else { return nil }
                    return processor.process(image)
                }.value
            case .image(let value):
                let image = value.image
                return await Task.detached(priority: .utility) { () -> UIImage? in processor.process(image) }.value
            default:
                guard let thumbnail = page.thumbnail else { return nil }
                return try await ImagePipeline.shared.image(for: ImageRequest(url: thumbnail, processors: [processor]))
            }
        } catch {
            return nil
        }
    }
}

// MARK: - Screen

struct MCPanelOverviewItem: Identifiable {
    let id: String
    let entryID: UUID
    let slot: MCChapterSlot
    let variant: MCChapterVariant
    let chapter: MCLibraryChapter
    let title: String
    let read: Bool
    let section: String?
}

/// Every chapter of an entry in one scroll, each shown by a few samples spread through it, for
/// finding the part of a story a panel came from. Rows load only while on screen.
struct MCPanelOverviewView: View {
    let entryID: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var store = MCCollectionStore.shared
    @State private var loader = MCPanelOverviewLoader()
    @State private var reader: MCReaderSheet?
    @State private var panels: MCChapterPanelsTarget?
    @State private var toast: MDToastMessage?
    @AppStorage("Collection.panelOverview.samples") private var sampleCount = 4
    @AppStorage("Collection.panelOverview.newestFirst") private var newestFirst = false

    private var items: [MCPanelOverviewItem] {
        let chapters = store.library.flattenedChapters(entryID: entryID)
        let ordered = newestFirst ? Array(chapters.reversed()) : chapters
        let nested = chapters.contains { $0.entryID != entryID }
        var previous: UUID?
        var result: [MCPanelOverviewItem] = []
        for item in ordered {
            guard let variant = item.slot.preferred, let chapter = store.library.chapter(variant.chapterID) else { continue }
            let section = nested && item.entryID != previous ? store.library.entry(item.entryID).map { store.library.title($0) } : nil
            previous = item.entryID
            result.append(MCPanelOverviewItem(id: "\(item.entryID.uuidString)-\(item.slot.id.uuidString)", entryID: item.entryID,
                slot: item.slot, variant: variant, chapter: chapter, title: store.library.chapterDisplayTitle(variant),
                read: store.library.isRead(item.slot), section: section))
        }
        return result
    }

    var body: some View {
        let items = items
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(items) { item in
                    if let section = item.section {
                        MDSectionLabel(text: section).padding(.horizontal, 16).padding(.top, 20).padding(.bottom, 2)
                    }
                    MCPanelOverviewRow(item: item, count: sampleCount, loader: loader,
                                       open: { page in open(item, page: page) },
                                       showPanels: { panels = MCChapterPanelsTarget(entryID: item.entryID, slotID: item.slot.id) },
                                       bookmark: { page, image in bookmark(item, page: page, image: image) })
                }
            }
            .padding(.bottom, 28)
        }
        .overlay {
            if items.isEmpty {
                UnavailableView("No chapters", systemImage: "rectangle.3.group", description: Text("This entry has no chapters to preview."))
            }
        }
        .background(Color.mdBg)
        .safeAreaInset(edge: .top, spacing: 0) { topBar(count: items.count) }
        .navigationTitle("Panel overview")
        .toolbar(.hidden, for: .navigationBar)
        .modifier(MCReaderPresentation(sheet: $reader))
        .navigationDestination(item: $panels) { MCChapterPanelsView(target: $0, loader: loader) }
        .mcErrors(store)
        .mdToast($toast)
        .midokuAccent()
    }

    private func topBar(count: Int) -> some View {
        HStack(spacing: 12) {
            MDIconButton(systemImage: "chevron.left", label: "Back") { dismiss() }
            VStack(alignment: .leading, spacing: 2) {
                Text("Panel overview").font(.mdDisplay(21, weight: .bold)).tracking(-0.3).foregroundStyle(Color.mdText).lineLimit(1)
                Text("\(count) chapters · \(sampleCount) samples each").font(.mdMono(12, weight: .medium))
                    .foregroundStyle(Color.mdText3).lineLimit(1)
            }
            Spacer(minLength: 0)
            Menu {
                Section("Samples per chapter") {
                    Picker("Samples per chapter", selection: $sampleCount) {
                        ForEach([3, 4, 5, 6], id: \.self) { Text("\($0) per chapter").tag($0) }
                    }
                }
                Section("Order") {
                    Picker("Order", selection: $newestFirst) {
                        Text("Oldest first").tag(false)
                        Text("Newest first").tag(true)
                    }
                }
            } label: { MDIconBox(systemImage: "slider.horizontal.3") }
            .accessibilityLabel("Overview options")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.mdBg)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.mdLine).frame(height: 1) }
    }

    private func open(_ item: MCPanelOverviewItem, page: Int?) {
        do {
            reader = MCReaderSheet(sequence: try MCReaderSequence(entryID: item.entryID, slotID: item.slot.id), startPage: page)
        } catch { store.error = error.localizedDescription }
    }

    private func bookmark(_ item: MCPanelOverviewItem, page: Int, image: UIImage) {
        do {
            try MCPanelBookmarks.addPanel(entryID: item.entryID, slotID: item.slot.id, page: page, image: image)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            toast = .done("Panel bookmarked", systemImage: "bookmark.square")
        } catch { store.error = "This chapter is no longer available in your library." }
    }
}

private struct MCPanelOverviewRow: View {
    let item: MCPanelOverviewItem
    let count: Int
    let loader: MCPanelOverviewLoader
    let open: (Int?) -> Void
    let showPanels: () -> Void
    let bookmark: (Int, UIImage) -> Void

    @State private var visible = false
    @State private var pages: [Int] = []
    @State private var images: [Int: UIImage] = [:]
    @State private var outcome: MCPanelOverviewLoader.Outcome?
    @State private var attempt = 0

    private var selection: MCChapterPageSelection? { item.variant.pageSelection }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: showPanels) {
                HStack(spacing: 8) {
                    if item.read {
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Color.mdText3)
                    }
                    Text(item.title).font(.mdSystem(size: 14, weight: .semibold))
                        .foregroundStyle(item.read ? Color.mdText2 : Color.mdText).lineLimit(1)
                    Spacer(minLength: 8)
                    if outcome == .empty {
                        Text("No images").font(.mdMono(11, weight: .medium)).foregroundStyle(Color.mdText3)
                    }
                    Image(systemName: "square.grid.3x3").font(.system(size: 13, weight: .medium)).foregroundStyle(Color.mdText3)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows every page of this chapter")
            HStack(spacing: 4) {
                ForEach(0..<count, id: \.self) { cell($0) }
            }
            .overlay {
                if outcome == .failed {
                    Button { attempt += 1 } label: {
                        Label("Couldn’t load · Retry", systemImage: "arrow.clockwise").font(.mdSystem(size: 13, weight: .semibold))
                            .foregroundStyle(Color.mdText).padding(.horizontal, 12).frame(height: 34).background(Color.mdS3)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.mdLine).frame(height: 1).padding(.leading, 16) }
        .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
        .task(id: "\(visible)-\(count)-\(attempt)-\(selection?.signature ?? "")") { await load() }
    }

    @ViewBuilder private func cell(_ index: Int) -> some View {
        let page = pages.indices.contains(index) ? pages[index] : nil
        if let image = images[index], let page {
            Button { open(page) } label: { box { Image(uiImage: image).resizable().scaledToFit() } }
                .buttonStyle(.plain)
                .accessibilityLabel("Page \(page)")
                .contextMenu {
                    Button("Open at page \(page)", systemImage: "book") { afterMenu { open(page) } }
                    Button("Bookmark panel", systemImage: "bookmark.square") { bookmark(page, image) }
                    Button("View chapter panels", systemImage: "square.grid.3x3") { afterMenu(showPanels) }
                } preview: {
                    MCPanelQuickView(image: image) {
                        await loader.previewImage(chapter: item.chapter, selection: selection, page: page)
                    }
                }
        } else if !pages.isEmpty, page == nil {
            Color.clear.aspectRatio(3 / 4, contentMode: .fit).frame(maxWidth: .infinity)
        } else {
            box {
                if outcome == nil && visible { ProgressView().controlSize(.small) }
            }
            .accessibilityHidden(true)
        }
    }

    private func box<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let content = content()
        return Color.mdS1
            .aspectRatio(3 / 4, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .overlay { content }
            .clipped()
            .contentShape(Rectangle())
    }

    /// Navigation waits for the context menu to finish closing.
    private func afterMenu(_ action: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: action)
    }

    private func load() async {
        images = [:]
        pages = []
        outcome = nil
        // Off-screen rows let their images go; finished samples come back from the cache.
        guard visible else { return }
        if !loader.isCached(chapter: item.chapter, selection: selection, count: count) {
            // Rows flung past do not start requests.
            do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
        }
        let result = await loader.load(chapter: item.chapter, selection: selection, count: count,
                                       plan: { pages = $0 }, sample: { images[$0] = $1 })
        if result != .cancelled { outcome = result }
    }
}

/// The long-press preview: the sample at once, replaced by a sharp copy when it arrives.
struct MCPanelQuickView: View {
    let image: UIImage
    var load: (() async -> UIImage?)?
    @State private var sharp: UIImage?

    var body: some View {
        let size = Self.size(for: image.size)
        Image(uiImage: sharp ?? image).resizable().interpolation(.high)
            .frame(width: size.width, height: size.height)
            .task {
                guard sharp == nil, let load else { return }
                sharp = await load()
            }
    }

    static func size(for imageSize: CGSize) -> CGSize {
        let bounds = UIScreen.main.bounds
        let maxWidth = min(bounds.width - 32, 560), maxHeight = bounds.height * 0.62
        let aspect = max(0.05, imageSize.height / max(1, imageSize.width))
        let width = min(maxWidth, maxHeight / aspect)
        return CGSize(width: width, height: width * aspect)
    }
}

// MARK: - One chapter's pages

/// A chapter to show page by page, by its slot in a personal title.
struct MCChapterPanelsTarget: Hashable, Identifiable {
    let entryID: UUID
    let slotID: UUID
    var id: UUID { slotID }
}

/// Every page of one chapter as a grid, without opening the reader. Pages load as they scroll into
/// view; tapping one opens the reader there, holding one bookmarks it or shows it larger.
struct MCChapterPanelsView: View {
    let target: MCChapterPanelsTarget
    /// Shared with the overview it opened from, so page lists it already read aren't asked for again.
    @State private var loader: MCPanelOverviewLoader
    @Environment(\.dismiss) private var dismiss
    @State private var store = MCCollectionStore.shared
    @State private var reader: MCReaderSheet?
    @State private var toast: MDToastMessage?
    @State private var pageCount: Int?
    @State private var failed = false
    @State private var attempt = 0
    @AppStorage("Collection.chapterPanels.columns") private var columns = 3

    init(target: MCChapterPanelsTarget, loader: MCPanelOverviewLoader? = nil) {
        self.target = target
        _loader = State(initialValue: loader ?? MCPanelOverviewLoader())
    }

    private var resolved: (variant: MCChapterVariant, chapter: MCLibraryChapter, title: String)? {
        guard let slot = store.library.entry(target.entryID)?.slots.first(where: { $0.id == target.slotID }),
              let variant = slot.preferred, let chapter = store.library.chapter(variant.chapterID) else { return nil }
        return (variant, chapter, store.library.chapterDisplayTitle(variant))
    }

    var body: some View {
        let resolved = resolved
        ScrollView {
            if let resolved, let pageCount, pageCount > 0 {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6, alignment: .top), count: columns), spacing: 10) {
                    ForEach(1...pageCount, id: \.self) { page in
                        MCChapterPanelCell(page: page, chapter: resolved.chapter, selection: resolved.variant.pageSelection, loader: loader,
                                           open: { open(page: page) }, bookmark: { bookmark(page: page, image: $0) })
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
            }
        }
        .overlay {
            if resolved == nil {
                UnavailableView("Chapter unavailable", systemImage: "square.grid.3x3", description: Text("This chapter is no longer in your library."))
            } else if failed {
                MDEmpty(systemImage: "exclamationmark.triangle", title: "Couldn’t load pages",
                        action: MDStateAction(label: "Try again") { failed = false; attempt += 1 }, tone: .error)
                    .padding(16)
            } else if pageCount == nil {
                MDLoading(label: "Loading pages", shape: .grid, count: 9).padding(16)
            } else if pageCount == 0 {
                UnavailableView("No pages", systemImage: "square.grid.3x3", description: Text("This chapter has no images."))
            }
        }
        .background(Color.mdBg)
        .safeAreaInset(edge: .top, spacing: 0) { topBar(title: resolved?.title ?? "Chapter") }
        .navigationTitle("Panels")
        .toolbar(.hidden, for: .navigationBar)
        .modifier(MCReaderPresentation(sheet: $reader))
        .mcErrors(store)
        .mdToast($toast)
        .midokuAccent()
        .task(id: attempt) {
            guard let resolved, pageCount == nil else { return }
            let count = await loader.pageCount(chapter: resolved.chapter, selection: resolved.variant.pageSelection)
            guard !Task.isCancelled else { return }
            if let count { pageCount = count } else { failed = true }
        }
    }

    private func topBar(title: String) -> some View {
        HStack(spacing: 12) {
            MDIconButton(systemImage: "chevron.left", label: "Back") { dismiss() }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.mdDisplay(19, weight: .bold)).tracking(-0.3).foregroundStyle(Color.mdText).lineLimit(1)
                Text(pageCount.map { "\($0) page\($0 == 1 ? "" : "s") · tap to read · hold to bookmark" } ?? "Loading pages…")
                    .font(.mdMono(12, weight: .medium)).foregroundStyle(Color.mdText3).lineLimit(1)
            }
            Spacer(minLength: 0)
            Menu {
                Picker("Pages per row", selection: $columns) {
                    ForEach([2, 3, 4], id: \.self) { Text("\($0) per row").tag($0) }
                }
            } label: { MDIconBox(systemImage: "slider.horizontal.3") }
            .accessibilityLabel("Pages per row")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.mdBg)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.mdLine).frame(height: 1) }
    }

    private func open(page: Int) {
        do {
            reader = MCReaderSheet(sequence: try MCReaderSequence(entryID: target.entryID, slotID: target.slotID), startPage: page)
        } catch { store.error = error.localizedDescription }
    }

    private func bookmark(page: Int, image: UIImage) {
        do {
            try MCPanelBookmarks.addPanel(entryID: target.entryID, slotID: target.slotID, page: page, image: image)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            toast = .done("Page \(page) bookmarked", systemImage: "bookmark.square")
        } catch { store.error = "This chapter is no longer available in your library." }
    }
}

private struct MCChapterPanelCell: View {
    let page: Int
    let chapter: MCLibraryChapter
    let selection: MCChapterPageSelection?
    let loader: MCPanelOverviewLoader
    let open: () -> Void
    let bookmark: (UIImage) -> Void
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        VStack(spacing: 4) {
            Button(action: open) {
                Color.mdS1
                    .aspectRatio(3 / 4, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .overlay {
                        if let image {
                            Image(uiImage: image).resizable().scaledToFit()
                        } else if failed {
                            Image(systemName: "photo").foregroundStyle(Color.mdText3)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .clipped()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Page \(page)")
            .contextMenu {
                Button("Open at page \(page)", systemImage: "book") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: open)
                }
                if let image {
                    Button("Bookmark panel", systemImage: "bookmark.square") { bookmark(image) }
                }
            } preview: {
                if let image {
                    MCPanelQuickView(image: image) {
                        await loader.previewImage(chapter: chapter, selection: selection, page: page)
                    }
                } else {
                    ProgressView().frame(width: 220, height: 300)
                }
            }
            Text("\(page)").font(.mdMono(11, weight: .medium)).foregroundStyle(Color.mdText3)
        }
        .task(id: page) {
            guard image == nil else { return }
            // Cells flung past don't start requests.
            do { try await Task.sleep(nanoseconds: 120_000_000) } catch { return }
            let loaded = await loader.pageImage(chapter: chapter, selection: selection, page: page)
            guard !Task.isCancelled else { return }
            if let loaded { image = loaded } else { failed = true }
        }
    }
}
