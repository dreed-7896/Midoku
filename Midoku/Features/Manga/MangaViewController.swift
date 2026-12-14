//
//  MangaViewController.swift
//  Midoku
//
//  Created by Skitty on 7/29/25.
//

import AidokuRunner
import SwiftUI

class MangaViewController: UIHostingController<MangaView> {
    let manga: AidokuRunner.Manga
    let mangaInfo: MangaInfo?

    convenience init(
        source: AidokuRunner.Source? = nil,
        manga: MangaInfo,
        parent: UIViewController?,
        chapterKey: String? = nil,
        openAction: MangaView.OpenAction? = nil,
    ) {
        self.init(
            source: source,
            manga: manga.toManga().toNew(),
            parent: parent,
            chapterKey: chapterKey,
            openAction: openAction,
            mangaInfo: manga
        )
    }

    init(
        source: AidokuRunner.Source? = nil,
        manga: AidokuRunner.Manga,
        parent: UIViewController?,
        chapterKey: String? = nil,
        openAction: MangaView.OpenAction? = nil,
        mangaInfo: MangaInfo? = nil
    ) {
        self.manga = manga
        self.mangaInfo = mangaInfo
        let path = NavigationCoordinator(rootViewController: nil)
        super.init(rootView: MangaView(
            source: source,
            manga: manga,
            path: path,
            chapterKey: chapterKey,
            openAction: openAction
        ))
        // Sheets must be presented by this visible screen, not the previous
        // browse/listing controller that pushed it onto the navigation stack.
        path.rootViewController = self

        navigationItem.title = manga.title
        navigationItem.titleView = UIView() // hide navigation bar title
        navigationItem.largeTitleDisplayMode = .never
    }

    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Set when pushed onto a stack that hides its bar (the migration flow draws its own header);
    /// the entry's back button lives in the bar, so show it here and hide it again on pop.
    private var restoresHiddenBar = false

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard let navigation = navigationController else { return }
        if isMovingToParent, navigation.isNavigationBarHidden, navigation.viewControllers.count > 1 {
            restoresHiddenBar = true
        }
        if restoresHiddenBar, navigation.isNavigationBarHidden {
            navigation.setNavigationBarHidden(false, animated: animated)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if restoresHiddenBar, let navigation = navigationController, navigation.isNavigationBarHidden {
            navigation.setNavigationBarHidden(false, animated: false)
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if restoresHiddenBar, isMovingFromParent,
           let navigation = navigationController,
           !(navigation.topViewController is MangaViewController) {
            navigation.setNavigationBarHidden(true, animated: animated)
        }
    }
}
