//
//  ReaderPagedViewModel.swift
//  Midoku (iOS)
//
//  Created by Skitty on 8/15/22.
//

import Foundation
import AidokuRunner

@MainActor
class ReaderPagedViewModel {
    private let baseSource: AidokuRunner.Source?
    private let baseManga: AidokuRunner.Manga
    var collectionSequence: MCReaderSequence?
    var source: AidokuRunner.Source? { chapter.flatMap { collectionSequence?.route($0)?.source } ?? (collectionSequence == nil ? baseSource : nil) }
    var manga: AidokuRunner.Manga { chapter.flatMap { collectionSequence?.route($0)?.manga } ?? baseManga }
    func physicalIdentifier(key: String) -> ChapterIdentifier {
        collectionSequence?.route(key: key)?.identifier ?? .init(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: key)
    }
    let temporaryPageStore: ReaderTemporaryPageStore?

    var chapter: AidokuRunner.Chapter?
    var pages: [Page] = []

    var preloadedChapter: AidokuRunner.Chapter?
    var preloadedPages: [Page] = []
    private var preloadingChapter: AidokuRunner.Chapter?
    private var preloadTask: Task<Void, Never>?
    private var loadGeneration = 0

    init(
        source: AidokuRunner.Source?,
        manga: AidokuRunner.Manga,
        temporaryPageStore: ReaderTemporaryPageStore? = nil
    ) {
        self.baseSource = source
        self.baseManga = manga
        self.temporaryPageStore = temporaryPageStore
    }

    func loadPages(chapter: AidokuRunner.Chapter) async {
        loadGeneration += 1
        let generation = loadGeneration
        let previousChapter = self.chapter
        self.chapter = chapter
        if preloadingChapter == chapter {
            await preload(chapter: chapter)
        }
        guard generation == loadGeneration, !Task.isCancelled else { return }
        if preloadedChapter == chapter {
            pages = preloadedPages
            preloadedPages = []
            preloadedChapter = nil
        } else {
            // Reloading the same chapter (pages removed) must not keep its old pages around.
            if !pages.isEmpty, let previousChapter, previousChapter != chapter {
                preloadedChapter = previousChapter
                preloadedPages = pages
            }
            self.chapter = chapter
            let loaded = await getPages(chapter: chapter)
            guard generation == loadGeneration, !Task.isCancelled else { return }
            pages = loaded
        }
    }

    func preload(chapter: AidokuRunner.Chapter) async {
        guard preloadedChapter != chapter else { return }
        if preloadingChapter == chapter, let preloadTask {
            await preloadTask.value
            return
        }
        preloadTask?.cancel()
        preloadedChapter = nil
        preloadingChapter = chapter
        let task = Task { [weak self] in
            guard let self else { return }
            let pages = await getPages(chapter: chapter)
            guard preloadingChapter == chapter, !Task.isCancelled else { return }
            preloadTask = nil
            preloadingChapter = nil
            preloadedPages = pages
            preloadedChapter = chapter
        }
        preloadTask = task
        await task.value
    }

    private func getPages(chapter: AidokuRunner.Chapter) async -> [Page] {
        let route = collectionSequence?.route(chapter)
        let source = route?.source ?? (collectionSequence == nil ? baseSource : nil)
        let manga = route?.manga ?? baseManga
        let physical = route?.chapter ?? chapter
        let sourceId = manga.sourceKey
        let identifier = ChapterIdentifier(
            sourceKey: sourceId,
            mangaKey: manga.key,
            chapterKey: physical.key
        )
        let language = chapter.language ?? source?.languages.first
        let isDownloaded = DownloadManager.shared.isChapterDownloaded(chapter: identifier)
        if isDownloaded {
            let downloaded = await DownloadManager.shared.getDownloadedPages(for: identifier)
            return (route?.selectedPages(downloaded) ?? downloaded).map {
                    $0.toOld(sourceId: sourceId, chapterId: chapter.key, language: language)
                }
        } else {
            guard var sourcePages = try? await source?.getPageList(
                manga: manga,
                chapter: physical
            ) else {
                return []
            }

            if let route { sourcePages = route.selectedPages(sourcePages) }
            var pages: [Page] = []
            pages.reserveCapacity(sourcePages.count)

            // iterate in reverse so pages with image data are dropped
            while let sourcePage = sourcePages.popLast() {
                var page = sourcePage.toOld(
                    sourceId: sourceId,
                    chapterId: chapter.key,
                    language: language
                )
                if
                    let temporaryPageStore,
                    let image = page.image,
                    let fileURL = await temporaryPageStore.store(
                        image,
                        chapterKey: chapter.key,
                        pageIndex: sourcePages.count
                    )
                {
                    page.image = nil
                    page.imageURL = fileURL.absoluteString
                }
                pages.append(page)
            }

            return pages.reversed()
        }
    }
}
