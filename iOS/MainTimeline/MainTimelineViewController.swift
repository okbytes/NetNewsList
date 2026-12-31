//
//  MainTimelineViewController.swift
//  NetNewsWire-iOS
//
//  Created by Stuart Breckenridge on 25/01/2026.
//  Copyright © 2026 Ranchero Software. All rights reserved.
//

import UIKit
import os
import WebKit
import RSCore
import RSWeb
import HTMLMetadata
import Account
import Articles
import Images

/// A list of articles: the Queue (the root screen) or the Archive (pushed over it).
final class MainTimelineViewController: UIViewController, UndoableCommandRunner {

	/// The list this screen shows, set by the coordinator.
	var list: SidebarItem? {
		didSet {
			configureNavigationItem()
		}
	}

	// MARK: Private Variables
	private var dataSource: UICollectionViewDiffableDataSource<Int, Article>?
	var didPushArticleViewController = false

	/// Whether this screen's list is the coordinator's current list, which `articles` belong to.
	/// The Queue isn't while the Archive is pushed over it.
	private var isCurrentList: Bool {
		coordinator?.timelineFeed as AnyObject? === list as AnyObject?
	}

	private var isQueue: Bool {
		list as AnyObject? === SmartFeedsController.shared.unreadFeed
	}

	private var showIcons: Bool {
		assert(coordinator != nil)
		return coordinator?.showIcons ?? false
	}

	private var currentArticle: Article? {
		assert(coordinator != nil)
		return coordinator?.currentArticle
	}

	private var timelineMiddleIndexPath: IndexPath? {
		get {
			coordinator?.timelineMiddleIndexPath
		}
		set {
			coordinator?.timelineMiddleIndexPath = newValue
		}
	}

	private var articles: ArticleArray? {
		assert(coordinator != nil)
		return coordinator?.articles
	}

	private let listTitleView = ListTitleView()

	/// The list's name, left-aligned in the bar. It stands for the bar's title, which is left empty.
	private lazy var listTitleBarButtonItem: UIBarButtonItem = {
		let item = UIBarButtonItem(customView: listTitleView)
		if #available(iOS 26, *) {
			item.hidesSharedBackground = true
		}
		return item
	}()

	/// The Queue's "…" menu: Add Article, Import, then the Archive and Settings.
	private lazy var listMenuBarButtonItem: UIBarButtonItem = {
		let addArticleAction = UIAction(title: NSLocalizedString("Add Article", comment: "Add Article"), image: UIImage(systemName: "plus")) { [weak self] _ in
			self?.coordinator?.showAddArticle()
		}
		let importFileAction = UIAction(title: NSLocalizedString("Import File…", comment: "Import File"), image: UIImage(systemName: "doc.badge.plus")) { [weak self] _ in
			self?.coordinator?.showImportFiles()
		}
		let importClipboardAction = UIAction(title: NSLocalizedString("Import from Clipboard", comment: "Import from Clipboard"), image: UIImage(systemName: "doc.on.clipboard")) { [weak self] _ in
			self?.coordinator?.importFromClipboard()
		}
		let archiveAction = UIAction(title: SmartFeedsController.shared.archiveFeed.nameForDisplay, image: Assets.Images.archive) { [weak self] _ in
			self?.coordinator?.selectArchive()
		}
		let settingsAction = UIAction(title: NSLocalizedString("Settings", comment: "Settings"), image: UIImage(systemName: "gearshape")) { [weak self] _ in
			self?.coordinator?.showSettings()
		}
		let menu = UIMenu(children: [
			UIMenu(options: .displayInline, children: [addArticleAction, importFileAction, importClipboardAction]),
			archiveAction,
			settingsAction
		])
		let item = UIBarButtonItem(image: Assets.Images.listMenu, menu: menu)
		item.accessibilityLabel = NSLocalizedString("More", comment: "More")
		return item
	}()

	// MARK: Variables
	weak var coordinator: SceneCoordinator?
	var undoableCommands = [UndoableCommand]()
	override var keyCommands: [UIKeyCommand]? {
		// If the first responder is the WKWebView (PreloadedWebView) we don’t want to supply any keyboard
		// commands that the system is looking for by going up the responder chain. They will interfere with
		// the WKWebViews built in hardware keyboard shortcuts, specifically the up and down arrow keys.
		guard let current = UIResponder.currentFirstResponder, !(current is PreloadedWebView) else { return nil }

		return keyboardManager.keyCommands
	}
	override var canBecomeFirstResponder: Bool {
		true
	}

	// The selected row is accent-colored only while the timeline is first responder.
	@discardableResult override func becomeFirstResponder() -> Bool {
		let didBecomeFirstResponder = super.becomeFirstResponder()
		updateVisibleCellConfigurations()
		return didBecomeFirstResponder
	}

	@discardableResult override func resignFirstResponder() -> Bool {
		let didResignFirstResponder = super.resignFirstResponder()
		updateVisibleCellConfigurations()
		return didResignFirstResponder
	}

	// MARK: Private Constants
	private let keyboardManager = KeyboardManager(type: .timeline)
	private static let logger = Logger(subsystem: Logger.nnwSubsystem, category: "MainTimelineViewController")

	// MARK: Constants
	private let scrollPositionQueue = CoalescingQueue(name: "Timeline Scroll Position", interval: 0.3, maxInterval: 1.0)
	private let updateQueue = CoalescingQueue(name: "Timeline Update Queue", interval: 0.5, maxInterval: 1.0)

	// MARK: - IBOutlets
	@IBOutlet var collectionView: UICollectionView?

    override func viewDidLoad() {
        super.viewDidLoad()

		assert(collectionView != nil)
		dataSource = makeDataSource(collectionView!)

		addNotificationObservers()

		assert(dataSource != nil)
		configureCollectionView(dataSource!)

		assert(collectionView?.refreshControl != nil)
		collectionView?.refreshControl = UIRefreshControl()
		collectionView?.refreshControl?.addTarget(self, action: #selector(sync(_:)), for: .valueChanged)

		resetUI(resetScroll: true)

		// Load the table and then scroll to the saved position if available
		applyChanges(animated: false) {
			if let restoreIndexPath = self.timelineMiddleIndexPath {
				self.collectionView?.scrollToItem(at: restoreIndexPath, at: .centeredVertically, animated: false)
			}
		}

		// Disable swipe back on iPad Mice
		if let gesture = navigationController?.interactivePopGestureRecognizer as? UIPanGestureRecognizer {
			gesture.allowedScrollTypesMask = []
		}
    }

	override func didMove(toParent parent: UIViewController?) {
		super.didMove(toParent: parent)
		// Popped off the navigation stack: the Archive's back button or swipe.
		if parent == nil {
			coordinator?.timelineViewControllerDidClose(self)
		}
	}

	override func viewDidLayoutSubviews() {
		super.viewDidLayoutSubviews()
		coordinator?.timelineDidLayout()
	}

	override func viewWillAppear(_ animated: Bool) {
		Self.logger.debug("MainTimelineViewController: viewWillAppear")

		super.viewWillAppear(animated)

		// Re-assert small title in case the shared iPhone nav bar was left in large mode.
		// <https://github.com/Ranchero-Software/NetNewsWire/issues/5141>
		navigationItem.largeTitleDisplayMode = .never

		updateNavigationBarTitle(list?.nameForDisplay ?? "")

		// Articles can change while this view is off screen, so always show what the model holds.
		applyChanges(animated: false)
	}

	override func viewDidAppear(_ animated: Bool) {
		Self.logger.debug("MainTimelineViewController: viewDidAppear")

		super.viewDidAppear(animated)
		// Deselect only when returning from article navigation, and not while
		// another article push is in flight.
		// <https://github.com/Ranchero-Software/NetNewsWire/issues/5417>
		if let coordinator, coordinator.isRootSplitCollapsed,
		   didPushArticleViewController,
		   !coordinator.isArticleViewControllerPending {
			didPushArticleViewController = false
			self.deselectIfNecessary()
		}
	}

	func deselectIfNecessary() {
		Self.logger.debug("MainTimelineViewController: deselectIfNecessary")

		// Any device whose split view has collapsed to one stack, including an iPad in a narrow window.
		guard let coordinator, coordinator.isRootSplitCollapsed else {
			return
		}

		if coordinator.currentArticle != nil {
			Self.logger.debug("MainTimelineViewController: deselectIfNecessary deselecting")
			if let indexPath = collectionView?.indexPathsForSelectedItems?.first {
				collectionView?.deselectItem(at: indexPath, animated: true)
			}
			coordinator.selectArticle(nil)
		}
	}

	func restoreSelectionIfNecessary(adjustScroll: Bool) {
		Self.logger.debug("MainTimelineViewController: restoreSelectionIfNecessary")
		guard let collectionView else {
			return
		}
		if let article = currentArticle, let dataSource, let indexPath = dataSource.indexPath(for: article) {
			if adjustScroll {
				Self.logger.debug("MainTimelineViewController: restoreSelectionIfNecessary selecting item and adjusting scroll")
				collectionView.selectItemAndScrollIfNotVisible(at: indexPath, animations: [])
			} else {
				let indexPaths = collectionView.indexPathsForSelectedItems ?? []
				if !indexPaths.contains(indexPath) {
					Self.logger.debug("MainTimelineViewController: restoreSelectionIfNecessary does not contain selected index path")
					collectionView.selectItem(at: indexPath, animated: false, scrollPosition: [])
				}
			}
		}
	}

	func updateNavigationBarTitle(_ text: String) {
		listTitleView.title = text
	}

	/// The number in the title's chip. Zero hides the chip.
	func updateCount(_ count: Int) {
		listTitleView.count = count
	}

	func reinitializeArticles(resetScroll: Bool) {
		Self.logger.debug("MainTimelineViewController: reinitializeArticles")
		guard isViewLoaded else {
			return
		}
		resetUI(resetScroll: resetScroll)
		restoreSelectionIfNecessary(adjustScroll: false)
	}

	func reloadArticles(animated: Bool) {
		Self.logger.debug("MainTimelineViewController: reloadArticles")
		guard isViewLoaded else {
			return
		}
		applyChanges(animated: animated)
	}

	func updateArticleSelection(animations: Animations) {
		Self.logger.debug("MainTimelineViewController: updateArticleSelection")
		guard isViewLoaded, let collectionView, let dataSource else {
			return
		}

		if let article = currentArticle,
		   let indexPath = dataSource.indexPath(for: article), let indexPaths = collectionView.indexPathsForSelectedItems {
			if indexPaths.contains(indexPath) {
				return
			}
			collectionView.selectItemAndScrollIfNotVisible(at: indexPath, animations: animations)
		} else {
			collectionView.selectItem(at: nil, animated: animations.contains(.select), scrollPosition: .centeredVertically)
		}
	}

	func focus() {
		Self.logger.debug("MainTimelineViewController: focus")
		becomeFirstResponder()
	}

	// MARK: - Reloading

	func queueReloadAvailableCells() {
		updateQueue.add(self, #selector(reloadVisibleCells))
	}

	@objc private func reloadVisibleCells() {
		Self.logger.debug("MainTimelineViewController: reloadVisibleCells")
		guard isViewLoaded, let collectionView, let dataSource else {
			return
		}
		let indexPaths = collectionView.indexPathsForVisibleItems

		let visibleArticles = indexPaths.compactMap { dataSource.itemIdentifier(for: $0) }
		reloadCells(visibleArticles)
	}

	private func reloadCells(_ articles: [Article]) {
		Self.logger.debug("MainTimelineViewController: reloadCells")
		guard !articles.isEmpty, let dataSource else {
			return
		}

		var snapshot = dataSource.snapshot()
		snapshot.reloadItems(articles)
		DispatchQueue.main.asyncAfter(wallDeadline: .now() + 0.0, execute: {
			guard let dataSource = self.dataSource else {
				return
			}
			dataSource.apply(snapshot, animatingDifferences: false) { [weak self = self] in
				self?.restoreSelectionIfNecessary(adjustScroll: false)
			}
		})

	}

	@objc func sync(_ sender: Any) {
		collectionView?.refreshControl?.endRefreshing()

		// This is a hack to make sure that an error dialog doesn’t interfere with dismissing the refreshControl.
		// If the error dialog appears too closely to the call to endRefreshing, then the refreshControl never disappears.
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
			appDelegate.manualRefresh(errorHandler: ErrorHandler.present(self))
		}
	}

	// MARK: - Keyboard shortcuts

	@objc func selectNextUp(_ sender: Any?) {
		assert(coordinator != nil)
		coordinator?.selectPrevArticle()
	}

	@objc func selectNextDown(_ sender: Any?) {
		assert(coordinator != nil)
		coordinator?.selectNextArticle()
	}

	@objc func navigateToDetail(_ sender: Any?) {
		assert(coordinator != nil)
		coordinator?.navigateToDetail()
	}

	@objc func deleteArticles(_ sender: Any?) {
		guard let currentArticle else {
			return
		}
		confirmDelete(currentArticle)
	}

	// MARK: - IBActions

	@objc func openInBrowser(_ sender: Any?) {
		assert(coordinator != nil)
		coordinator?.showBrowserForCurrentArticle()
	}

	@objc func addNewArticle(_ sender: Any?) {
		assert(coordinator != nil)
		coordinator?.showAddArticle()
	}

    /*
    // MARK: - Navigation

    // In a storyboard-based application, you will often want to do a little preparation before navigation
    override func prepare(for segue: UIStoryboardSegue, sender: Any?) {
        // Get the new view controller using segue.destination.
        // Pass the selected object to the new view controller.
    }
    */

}

// MARK: - UICollectionViewDelegate

extension MainTimelineViewController: UICollectionViewDelegate {
	func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
		becomeFirstResponder()
		if let dataSource {
			let article = dataSource.itemIdentifier(for: indexPath)
			coordinator?.selectArticle(article, animations: [.scroll, .select, .navigation])
		}
	}

	func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? {
		guard let firstIndex = indexPaths.first, let dataSource, let article = dataSource.itemIdentifier(for: firstIndex) else { return nil }

		return UIContextMenuConfiguration(identifier: firstIndex.row as NSCopying, previewProvider: nil, actionProvider: { [weak self] _ in

			guard let self = self else { return nil }

			var menuElements = [UIMenuElement]()

			if let action = self.toggleArticleReadStatusAction(article) {
				menuElements.append(UIMenu(title: "", options: .displayInline, children: [action]))
			}

			var copyActions = [UIAction]()
			if let action = self.copyArticleURLAction(article) {
				copyActions.append(action)
			}
			if let action = self.copyExternalURLAction(article) {
				copyActions.append(action)
			}
			if !copyActions.isEmpty {
				menuElements.append(UIMenu(title: "", options: .displayInline, children: copyActions))
			}

			if let action = self.openInBrowserAction(article) {
				menuElements.append(UIMenu(title: "", options: .displayInline, children: [action]))
			}

			if article.hasWebURL {
				menuElements.append(UIMenu(title: "", options: .displayInline, children: self.retrySavingPageActions(article)))
			}

			if let action = self.shareAction(article, indexPath: firstIndex) {
				menuElements.append(UIMenu(title: "", options: .displayInline, children: [action]))
			}

			menuElements.append(UIMenu(title: "", options: .displayInline, children: [self.deleteAction(article)]))

			return UIMenu(title: "", children: menuElements)

		})
	}

	func collectionView(_ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration, highlightPreviewForItemAt indexPath: IndexPath) -> UITargetedPreview? {
		guard let row = configuration.identifier as? Int,
			  let cell = collectionView.cellForItem(at: IndexPath(row: row, section: 0)),
			  cell.window != nil else {
			return nil
		}

		let previewView = cell.contentView
		var bounds = previewView.bounds
		let parameters = UIPreviewParameters()
		parameters.backgroundColor = cell.isSelected ? cell.backgroundConfiguration?.backgroundColor : .tertiarySystemBackground
		if let insets = cell.backgroundConfiguration?.backgroundInsets {
			bounds = bounds.inset(by: UIEdgeInsets(top: insets.top,
												   left: -insets.leading - 4,
												   bottom: insets.bottom,
												   right: -insets.trailing - 4))
		}
		parameters.visiblePath = UIBezierPath(roundedRect: bounds,
											  cornerRadius: 20)
		return UITargetedPreview(view: cell, parameters: parameters)
	}

	func collectionView(_ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration, dismissalPreviewForItemAt indexPath: IndexPath) -> UITargetedPreview? {
		guard let row = configuration.identifier as? Int,
			  let cell = collectionView.cellForItem(at: IndexPath(row: row, section: 0)),
			  cell.window != nil else {
			return nil
		}

		let previewView = cell.contentView
		var bounds = previewView.bounds
		let parameters = UIPreviewParameters()
		parameters.backgroundColor = cell.isSelected ? cell.backgroundConfiguration?.backgroundColor : .tertiarySystemBackground
		if let insets = cell.backgroundConfiguration?.backgroundInsets {
			bounds = bounds.inset(by: UIEdgeInsets(top: insets.top,
												   left: -insets.leading - 4,
												   bottom: insets.bottom,
												   right: -insets.trailing - 4))
		}
		parameters.visiblePath = UIBezierPath(roundedRect: bounds,
											  cornerRadius: 20)
		return UITargetedPreview(view: cell, parameters: parameters)
	}

}

// MARK: - Split View State

extension MainTimelineViewController {

	/// The selection style — full-bleed gray when collapsed, rounded accent when
	/// expanded — depends on the split view state, so visible cells need a refresh
	/// when it changes.
	func splitViewStateDidChange() {
		updateVisibleCellConfigurations()
	}
}

// MARK: Private API
private extension MainTimelineViewController {

	/// The list's name on the left (after the back button on the Archive) and, on the Queue,
	/// the "…" menu on the right.
	func configureNavigationItem() {
		navigationItem.largeTitleDisplayMode = .never
		// The title item stands in for the bar's centered title (the storyboard's "Timeline").
		navigationItem.title = nil
		navigationItem.leftItemsSupplementBackButton = true
		navigationItem.leftBarButtonItem = listTitleBarButtonItem
		navigationItem.rightBarButtonItem = isQueue ? listMenuBarButtonItem : nil
		// The screen pushed over this one, the Archive or an article, goes back to it with just the chevron.
		navigationItem.backButtonDisplayMode = .minimal
		updateNavigationBarTitle(list?.nameForDisplay ?? "")
	}

	func updateVisibleCellConfigurations() {
		guard isViewLoaded, let collectionView else {
			return
		}
		for cell in collectionView.visibleCells {
			cell.setNeedsUpdateConfiguration()
		}
	}

	func addNotificationObservers() {
		NotificationCenter.default.addObserver(self, selector: #selector(statusesDidChange(_:)), name: .StatusesDidChange, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(statusesDidChange(_:)), name: .ExtractionStateDidChange, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(feedIconDidBecomeAvailable(_:)), name: .feedIconDidBecomeAvailable, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(avatarDidBecomeAvailable(_:)), name: .AvatarDidBecomeAvailable, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(faviconDidBecomeAvailable(_:)), name: .FaviconDidBecomeAvailable, object: nil)

		// TODO: fix this temporary hack, which will probably require refactoring image handling.
		// We want to know when to possibly reconfigure our cells with a new image, and we don’t
		// always know when an image is available — but watching the .htmlMetadataAvailable Notification
		// lets us know that it’s time to request an image.
		NotificationCenter.default.addObserver(self, selector: #selector(faviconDidBecomeAvailable(_:)), name: .htmlMetadataAvailable, object: nil)

		NotificationCenter.default.addObserver(self, selector: #selector(contentSizeCategoryDidChange), name: UIContentSizeCategory.didChangeNotification, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(displayNameDidChange), name: .DisplayNameDidChange, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(handleLowMemory(_:)), name: .lowMemory, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(handleAppDidGoToBackground(_:)), name: .appDidGoToBackground, object: nil)
	}

	private func configureCollectionView(_ dataSource: UICollectionViewDiffableDataSource<Int, Article>) {
		var config = UICollectionLayoutListConfiguration(appearance: .plain)
		config.showsSeparators = false
		config.headerMode = .none
		config.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in
			guard let self else {
				return nil
			}
			guard let article = dataSource.itemIdentifier(for: indexPath) else { return nil }
			var actions = [UIContextualAction]()

			let moreTitle = NSLocalizedString("More", comment: "More")
			let moreAction = UIContextualAction(style: .normal, title: moreTitle) { [weak self] (action, view, completion) in

				if let self = self {

					let alert = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
					if let popoverController = alert.popoverPresentationController {
						popoverController.sourceView = view
						popoverController.sourceRect = CGRect(x: view.frame.size.width/2, y: view.frame.size.height/2, width: 1, height: 1)
					}

					if let action = self.openInBrowserAlertAction(article, completion: completion) {
						alert.addAction(action)
					}

					if let action = self.shareAlertAction(article, indexPath: indexPath, completion: completion) {
						alert.addAction(action)
					}

					let cancelTitle = NSLocalizedString("Cancel", comment: "Cancel button")
					alert.addAction(UIAlertAction(title: cancelTitle, style: .cancel) { _ in
						completion(true)
					})

					self.present(alert, animated: true)

				}

			}

			moreAction.image = Assets.Images.more
			moreAction.backgroundColor = UIColor.systemGray

			// Deleting asks first. Cancel puts the row back.
			let deleteAction = UIContextualAction(style: .destructive, title: NSLocalizedString("Delete", comment: "Delete button")) { [weak self] _, _, completion in
				guard let self else {
					completion(false)
					return
				}
				self.confirmDelete(article, completion: completion)
			}
			deleteAction.image = Assets.Images.trash

			actions.append(deleteAction)
			actions.append(moreAction)

			let config = UISwipeActionsConfiguration(actions: actions)
			config.performsFirstActionWithFullSwipe = true

			return config
		}
		config.leadingSwipeActionsConfigurationProvider = { [weak self] indexPath in
			guard let self else {
				return nil
			}
			guard let article = dataSource.itemIdentifier(for: indexPath) else { return nil }
			guard !article.status.read || article.isAvailableToMarkUnread else { return nil }
			var actions = [UIContextualAction]()

			// Set up the archive action
			let readTitle = article.status.read ?
				NSLocalizedString("Move to Queue", comment: "Command") :
				NSLocalizedString("Archive", comment: "Command")

			let readAction = UIContextualAction(style: .normal, title: readTitle) { [weak self] _, _, completion in

				// Post the accessibility announcement immediately so VoiceOver
				// doesn’t lag behind user actions.
				let announcement = article.status.read ?
					NSLocalizedString("Moved to Queue", comment: "Accessibility announcement") :
					NSLocalizedString("Archived", comment: "Accessibility announcement")
				UIAccessibility.post(notification: .announcement, argument: announcement)

				/// The call to `toggleRead` is delayed in order to allow
				/// the swipe animation to complete. Calling `toggleRead` with no
				/// delay results UICollectionView internal inconsistency: unexpected
				/// removal of the current swipe occurrence’s mask view error.
				/// It goes through the coordinator, which outlives a pushed Archive closed in the meantime.
				let coordinator = self?.coordinator
				DispatchQueue.main.asyncAfter(wallDeadline: .now() + 0.85) {
					coordinator?.toggleRead(article)
				}
				completion(true)
			}

			readAction.image = article.status.read ? Assets.Images.moveToQueue : Assets.Images.archive
			readAction.backgroundColor = Assets.Colors.primaryAccent
			actions.append(readAction)

			let config = UISwipeActionsConfiguration(actions: actions)
			config.performsFirstActionWithFullSwipe = true
			return config
		}

		collectionView?.refreshControl = UIRefreshControl()
		collectionView?.refreshControl?.addTarget(self, action: #selector(sync(_:)), for: .valueChanged)
		collectionView?.contentInsetAdjustmentBehavior = .automatic

		let layout = UICollectionViewCompositionalLayout { _, layoutEnvironment in
			let listConfig = config

			let section = NSCollectionLayoutSection.list(using: listConfig, layoutEnvironment: layoutEnvironment)

			/// Note to future self: apply insets that affect cell width
			/// calculations (leading swipe actions under a leading container inset)
			let leadingContainerInset = layoutEnvironment.container.contentInsets.leading
			// container.contentSize includes the width under that inset.
			let remainingWidth = layoutEnvironment.container.contentSize.width - leadingContainerInset
			section.contentInsets = NSDirectionalEdgeInsets(
				top: 0,
				leading: remainingWidth > 0 ? leadingContainerInset : 0,
				bottom: 0,
				trailing: 0
			)

			return section
		}
		layout.configuration.contentInsetsReference = .safeArea
		collectionView?.collectionViewLayout = layout
		if #available(iOS 26, *) {
			// Keep the progressive blur behind the title bar as rows scroll underneath.
			collectionView?.topEdgeEffect.style = .soft
		}
	}

	private func makeDataSource(_ collectionView: UICollectionView) -> UICollectionViewDiffableDataSource<Int, Article> {
		collectionView.register(MainTimelineCell.self, forCellWithReuseIdentifier: MainTimelineCell.reuseIdentifier)

		let dataSource: UICollectionViewDiffableDataSource<Int, Article> =
			MainTimelineCollectionViewDataSource(collectionView: collectionView, cellProvider: { [weak self] collectionView, indexPath, article in
				guard let self else {
					return nil
				}
				let cell = collectionView.dequeueReusableCell(withReuseIdentifier: MainTimelineCell.reuseIdentifier, for: indexPath) as! MainTimelineCell
				cell.cellData = self.configure(article: article)
				return cell
			})

		return dataSource
	}

	@discardableResult
	private func configure(article: Article) -> MainTimelineCellData {
		let iconImage = iconImageFor(article)
		let showFeedNames = coordinator?.showFeedNames ?? ShowFeedName.none
		let showIcon = showIcons && iconImage != nil
		let cellData = MainTimelineCellData(article: article, showFeedName: showFeedNames, feedName: article.sourceDisplayName, byline: article.byline(), iconImage: iconImage, showIcon: showIcon)
		return cellData
	}

	private func iconImageFor(_ article: Article) -> IconImage? {
		if !showIcons {
			return nil
		}
		return article.iconImage()
	}

	func resetUI(resetScroll: Bool) {
		collectionView?.selectItem(at: nil, animated: false, scrollPosition: .top)

		if resetScroll {
			if let dataSource {
				let snapshot = dataSource.snapshot()
				if snapshot.sectionIdentifiers.count > 0 && snapshot.itemIdentifiers(inSection: 0).count > 0 {
					// collectionView.selectItem(at: IndexPath(item: 0, section: 0), animated: false, scrollPosition: .top)
				}
			}
		}
	}

	func applyChanges(animated: Bool, completion: (() -> Void)? = nil) {
		Self.logger.debug("MainTimelineViewController: applyChanges")
		// The Queue keeps its rows while the Archive's articles are current.
		guard let dataSource, isCurrentList else {
			return
		}

		var snapshot = NSDiffableDataSourceSnapshot<Int, Article>()
		snapshot.appendSections([0])
		snapshot.appendItems(articles ?? ArticleArray(), toSection: 0)

		dataSource.apply(snapshot, animatingDifferences: animated) { [weak self] in
			self?.restoreSelectionIfNecessary(adjustScroll: false)
			completion?()
		}
	}

}

// MARK: - Notifications API
private extension MainTimelineViewController {
	@objc func statusesDidChange(_ note: Notification) {
		Self.logger.debug("MainTimelineViewController: statusesDidChange")

		guard isViewLoaded, let collectionView, let dataSource else {
			return
		}
		guard let articleIDs = note.userInfo?[Account.UserInfoKey.articleIDs] as? Set<String>, !articleIDs.isEmpty else {
			return
		}
		let indexPaths = collectionView.indexPathsForVisibleItems
		if indexPaths.count == 0 {
			return
		}

		let visibleArticles = indexPaths.compactMap { dataSource.itemIdentifier(for: $0) }
		let visibleUpdatedArticles = visibleArticles.filter { articleIDs.contains($0.articleID) }
		reloadCells(visibleUpdatedArticles)
	}

	@objc func feedIconDidBecomeAvailable(_ note: Notification) {
		Self.logger.debug("MainTimelineViewController: feedIconDidBecomeAvailable")

		guard isViewLoaded else {
			return
		}
		queueReloadAvailableCells()
	}

	@objc func avatarDidBecomeAvailable(_ note: Notification) {
		Self.logger.debug("MainTimelineViewController: avatarDidBecomeAvailable")

		guard isViewLoaded else {
			return
		}
		queueReloadAvailableCells()
	}

	@objc func faviconDidBecomeAvailable(_ note: Notification) {
		Self.logger.debug("MainTimelineViewController: faviconDidBecomeAvailable")

		guard isViewLoaded else {
			return
		}
		queueReloadAvailableCells()
	}

	@objc func contentSizeCategoryDidChange(_ note: Notification) {
		Self.logger.debug("MainTimelineViewController: contentSizeCategoryDidChange")
		reloadVisibleCells()
	}

	@objc func displayNameDidChange(_ note: Notification) {
		Self.logger.debug("MainTimelineViewController: displayNameDidChange")
		updateNavigationBarTitle(list?.nameForDisplay ?? "")
	}

	@objc func handleLowMemory(_ note: Notification) {
		emptyTextSizerCaches()
	}

	@objc func handleAppDidGoToBackground(_ note: Notification) {
		emptyTextSizerCaches()
	}

	func emptyTextSizerCaches() {
		MultilineUILabelSizer.emptyCache()
		SingleLineUILabelSizer.emptyCache()
	}

	@objc func scrollPositionDidChange() {
		Self.logger.debug("MainTimelineViewController: scrollPositionDidChange")
		timelineMiddleIndexPath = collectionView?.middleVisibleRow()
	}

}

// MARK: Article Actions
extension MainTimelineViewController {
	func toggleArticleReadStatusAction(_ article: Article) -> UIAction? {
		guard !article.status.read || article.isAvailableToMarkUnread else { return nil }

		let title = article.status.read ?
			NSLocalizedString("Move to Queue", comment: "Command") :
			NSLocalizedString("Archive", comment: "Command")
		let image = article.status.read ? Assets.Images.moveToQueue : Assets.Images.archive

		let action = UIAction(title: title, image: image) { [weak self] _ in
			// Post the accessibility announcement immediately so VoiceOver
			// doesn’t lag behind user actions.
			let announcement = article.status.read ?
				NSLocalizedString("Moved to Queue", comment: "Accessibility announcement") :
				NSLocalizedString("Archived", comment: "Accessibility announcement")
			UIAccessibility.post(notification: .announcement, argument: announcement)

			// Through the coordinator, which outlives a pushed Archive closed in the meantime.
			let coordinator = self?.coordinator
			DispatchQueue.main.asyncAfter(wallDeadline: .now() + 1.0) {
				coordinator?.toggleRead(article)
			}
		}

		return action
	}

	func copyArticleURLAction(_ article: Article) -> UIAction? {
		guard let url = article.preferredURL else { return nil }
		let title = NSLocalizedString("Copy Article URL", comment: "Command")
		let action = UIAction(title: title, image: Assets.Images.copy) { _ in
			UIPasteboard.general.url = url
		}
		return action
	}

	func copyExternalURLAction(_ article: Article) -> UIAction? {
		guard let externalLink = article.externalLink, externalLink != article.preferredLink, let url = URL(string: externalLink) else { return nil }
		let title = NSLocalizedString("Copy External URL", comment: "Command")
		let action = UIAction(title: title, image: Assets.Images.copy) { _ in
			UIPasteboard.general.url = url
		}
		return action
	}

	func showBrowserForArticle(_ article: Article) {
		assert(coordinator != nil)
		coordinator?.showBrowserForArticle(article)
	}

	func retrySavingPageActions(_ article: Article) -> [UIAction] {
		let retry = UIAction(title: NSLocalizedString("Retry Saving Page", comment: "Command"), image: UIImage(systemName: "arrow.clockwise")) { _ in
			ExtractionCoordinator.shared.retry(articleIDs: [article.articleID], usesLivePage: false)
		}
		let retryLive = UIAction(title: NSLocalizedString("Retry with Live Page", comment: "Command"), image: UIImage(systemName: "globe")) { _ in
			ExtractionCoordinator.shared.retry(articleIDs: [article.articleID], usesLivePage: true)
		}
		return [retry, retryLive]
	}

	func openInBrowserAction(_ article: Article) -> UIAction? {
		guard article.preferredURL != nil else {
			return nil
		}
		let title = NSLocalizedString("Open in Browser", comment: "Command")
		let action = UIAction(title: title, image: Assets.Images.safari) { [weak self] _ in
			self?.showBrowserForArticle(article)
		}
		return action
	}

	func openInBrowserAlertAction(_ article: Article, completion: @escaping (Bool) -> Void) -> UIAlertAction? {
		guard article.preferredURL != nil else {
			return nil
		}

		let title = NSLocalizedString("Open in Browser", comment: "Command")
		let action = UIAlertAction(title: title, style: .default) { [weak self] _ in
			self?.showBrowserForArticle(article)
			completion(true)
		}
		return action
	}

	func shareDialogForTableCell(indexPath: IndexPath, url: URL, title: String?) {
		let activityViewController = UIActivityViewController(url: url, title: title, applicationActivities: nil)

		guard let collectionView, let cell = collectionView.cellForItem(at: indexPath) else {
			return
		}
		let popoverController = activityViewController.popoverPresentationController
		popoverController?.sourceView = cell
		popoverController?.sourceRect = CGRect(x: 0, y: 0, width: cell.frame.size.width, height: cell.frame.size.height)

		present(activityViewController, animated: true)
	}

	func shareAction(_ article: Article, indexPath: IndexPath) -> UIAction? {
		guard let url = article.preferredURL else { return nil }
		let title = NSLocalizedString("Share", comment: "Share button")
		let action = UIAction(title: title, image: Assets.Images.share) { [weak self] _ in
			self?.shareDialogForTableCell(indexPath: indexPath, url: url, title: article.title)
		}
		return action
	}

	func shareAlertAction(_ article: Article, indexPath: IndexPath, completion: @escaping (Bool) -> Void) -> UIAlertAction? {
		guard let url = article.preferredURL else { return nil }
		let title = NSLocalizedString("Share", comment: "Share button")
		let action = UIAlertAction(title: title, style: .default) { [weak self] _ in
			completion(true)
			self?.shareDialogForTableCell(indexPath: indexPath, url: url, title: article.title)
		}
		return action
	}
}

// MARK: Deleting

extension MainTimelineViewController {

	func deleteAction(_ article: Article) -> UIAction {
		let title = NSLocalizedString("Delete", comment: "Delete button")
		return UIAction(title: title, image: Assets.Images.trash, attributes: .destructive) { [weak self] _ in
			self?.confirmDelete(article)
		}
	}

	/// Deleting is permanent and reaches every device, so it always asks first.
	/// The row leaves the timeline when the account posts `.AccountDidDeleteArticles`.
	func confirmDelete(_ article: Article, completion: ((Bool) -> Void)? = nil) {
		let name = ArticleStringFormatter.shared.truncatedTitle(article)
		let title: String
		if name.isEmpty {
			title = NSLocalizedString("Delete this article?", comment: "Delete article alert")
		} else {
			title = String(format: NSLocalizedString("Delete “%@”?", comment: "Delete article alert"), name)
		}
		let message = NSLocalizedString("It’s removed from NetNewsList on all your devices. You can’t undo this.", comment: "Delete article alert")

		let alertController = UIAlertController(title: title, message: message, preferredStyle: .alert)
		alertController.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: "Cancel button"), style: .cancel) { _ in
			completion?(false)
		})
		alertController.addAction(UIAlertAction(title: NSLocalizedString("Delete", comment: "Delete button"), style: .destructive) { _ in
			completion?(true)
			let articleIDs: Set<String> = [article.articleID]
			Task { @MainActor in
				await AccountManager.shared.defaultAccount.deleteArticles(articleIDs: articleIDs)
			}
		})
		present(alertController, animated: true)
	}
}
