//
//  AppConfig.swift
//  NetNewsWire
//
//  Created by Brent Simmons on 6/26/24.
//  Copyright © 2024 Ranchero Software. All rights reserved.
//

import Foundation

@MainActor public final class AppConfig {

	public static let appName: String = resolvedAppName(infoDictionary: Bundle.main.infoDictionary, fallbackProcessName: ProcessInfo.processInfo.processName)

	public static let cacheFolder: URL = {

		let folderURL: URL

		if let userCacheFolder = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true) {
			folderURL = userCacheFolder
		} else {
			let bundleIdentifier = resolvedBundleIdentifier(infoDictionary: Bundle.main.infoDictionary, bundleIdentifier: Bundle.main.bundleIdentifier, fallbackProcessName: ProcessInfo.processInfo.processName)
			let tempFolder = (NSTemporaryDirectory() as NSString).appendingPathComponent(bundleIdentifier)
			folderURL = URL(fileURLWithPath: tempFolder, isDirectory: true)
			createFolderIfNecessary(folderURL)
		}

		return folderURL
	}()

	/// Returns URL to subfolder in cache folder (creating the folder if it doesn’t exist)
	public static func cacheSubfolder(named name: String) -> URL {
		ensureSubfolder(named: name, folderURL: cacheFolder)
	}

	public static let dataFolder: URL = {

#if os(macOS)
		var dataFolder = try! FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
		dataFolder = dataFolder.appendingPathComponent(appName)
#elseif os(iOS)
		var dataFolder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
#endif

		createFolderIfNecessary(dataFolder)
		return dataFolder
	}()

	/// Returns URL to subfolder in data folder (creating the folder if it doesn’t exist)
	public static func dataSubfolder(named name: String) -> URL {
		ensureSubfolder(named: name, folderURL: dataFolder)
	}

	public static func ensureSubfolder(named name: String, folderURL: URL) -> URL {

		let folder = folderURL.appendingPathComponent(name, isDirectory: true)
		createFolderIfNecessary(folder)
		return folder
	}

	/// Returns the given absolute path relative to `dataFolder`. Used to label
	/// files in user-visible diagnostics (Activity Log, Error Log).
	public static func relativeDataPath(_ absolutePath: String) -> String {
		let prefix = dataFolder.path + "/"
		if absolutePath.hasPrefix(prefix) {
			return String(absolutePath.dropFirst(prefix.count))
		}
		return absolutePath
	}

	nonisolated static func resolvedAppName(infoDictionary: [String: Any]?, fallbackProcessName: String) -> String {
		if let executable = infoDictionary?["CFBundleExecutable"] as? String, !executable.isEmpty {
			return executable
		}
		return fallbackProcessName
	}

	nonisolated static func resolvedBundleIdentifier(infoDictionary: [String: Any]?, bundleIdentifier: String?, fallbackProcessName: String) -> String {
		if let identifier = infoDictionary?["CFBundleIdentifier"] as? String, !identifier.isEmpty {
			return identifier
		}
		if let bundleIdentifier, !bundleIdentifier.isEmpty {
			return bundleIdentifier
		}
		return fallbackProcessName
	}
}

private extension AppConfig {

	static func createFolderIfNecessary(_ folderURL: URL) {
		try! FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true, attributes: nil)
	}
}
