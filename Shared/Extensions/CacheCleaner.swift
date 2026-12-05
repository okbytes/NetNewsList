//
//  CacheCleaner.swift
//  NetNewsWire
//
//  Created by Maurice Parker on 11/8/19.
//  Copyright © 2019 Ranchero Software. All rights reserved.
//

import Foundation
import RSCore
import os

struct CacheCleaner {

	static private let logger = Logger(subsystem: Logger.nnwSubsystem, category: "CacheCleaner")

	private static let didPurgeImageCachesForResizingKey = "didPurgeImageCachesForResizing-2026-03-30"

	/// Files and folders removed every three days. Favicons are deliberately excluded so
	/// site icons download once; offline article assets live in Application Support, never Caches.
	static func periodicPurgeItems(in cacheDirectory: URL) -> [URL] {
		[
			cacheDirectory.appendingPathComponent("Images"),
			cacheDirectory.appendingPathComponent("FeedURLToIconURLCache.plist"),
			cacheDirectory.appendingPathComponent("HomePageToIconURLCache.plist"),
			cacheDirectory.appendingPathComponent("HomePagesWithNoIconURLCache.plist")
		]
	}

	static func purgeIfNecessary() {

		purgeImageCachesForResizingIfNeeded()

		guard let flushDate = AppDefaults.shared.lastImageCacheFlushDate else {
			AppDefaults.shared.lastImageCacheFlushDate = Date()
			return
		}

		// If the image disk cache hasn't been flushed for 3 days, delete it.
		// Favicons stay: a saved page's site icon should download once, not every few days.
		if flushDate.addingTimeInterval(3600 * 24 * 3) < Date() {
			guard let tempDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
				return
			}

			for tempItem in periodicPurgeItems(in: tempDir) {
				do {
					logger.info("Removing cache file: \(tempItem.absoluteString)")
					try FileManager.default.removeItem(at: tempItem)
				} catch {
					logger.error("Could not delete cache file: \(error.localizedDescription)")
				}
			}

			AppDefaults.shared.lastImageCacheFlushDate = Date()
		}
	}
}

private extension CacheCleaner {

	/// One-time purge of image caches so that oversized cached images
	/// are replaced with properly resized versions on re-download.
	static func purgeImageCachesForResizingIfNeeded() {
		guard !UserDefaults.standard.bool(forKey: didPurgeImageCachesForResizingKey) else {
			return
		}

		guard let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
			return
		}
		let foldersToRemove = [
			cacheDir.appendingPathComponent("Favicons"),
			cacheDir.appendingPathComponent("Images"),
			cacheDir.appendingPathComponent("FeedIcons")
		]

		for folder in foldersToRemove {
			do {
				try FileManager.default.removeItem(at: folder)
				logger.info("Purged image cache folder: \(folder.lastPathComponent, privacy: .public)")
			} catch {
				// Folder may not exist yet — that's fine
			}
		}

		UserDefaults.standard.set(true, forKey: didPurgeImageCachesForResizingKey)
	}
}
