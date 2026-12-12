//
//  AppConfigTests.swift
//  RSCoreTests
//

import Foundation
import Testing
@testable import RSCore

@MainActor struct AppConfigTests {

	@Test func resolvedAppNameFallsBackWhenBundleInfoIsMissingOrEmpty() {
		#expect(AppConfig.resolvedAppName(infoDictionary: ["CFBundleExecutable": "NetNewsList"], fallbackProcessName: "swiftpm-testing-helper") == "NetNewsList")
		#expect(AppConfig.resolvedAppName(infoDictionary: ["CFBundleExecutable": ""], fallbackProcessName: "swiftpm-testing-helper") == "swiftpm-testing-helper")
		#expect(AppConfig.resolvedAppName(infoDictionary: nil, fallbackProcessName: "swiftpm-testing-helper") == "swiftpm-testing-helper")
	}

	@Test func resolvedBundleIdentifierFallsBackThroughBundleAndProcessName() {
		#expect(AppConfig.resolvedBundleIdentifier(infoDictionary: ["CFBundleIdentifier": "eitherslice.NetNewsList"], bundleIdentifier: "fallback.id", fallbackProcessName: "proc") == "eitherslice.NetNewsList")
		#expect(AppConfig.resolvedBundleIdentifier(infoDictionary: nil, bundleIdentifier: "fallback.id", fallbackProcessName: "proc") == "fallback.id")
		#expect(AppConfig.resolvedBundleIdentifier(infoDictionary: ["CFBundleIdentifier": ""], bundleIdentifier: "", fallbackProcessName: "proc") == "proc")
		#expect(AppConfig.resolvedBundleIdentifier(infoDictionary: nil, bundleIdentifier: nil, fallbackProcessName: "proc") == "proc")
	}

	@Test func appConfigResolvesOutsideAppBundle() {
		#expect(!AppConfig.appName.isEmpty)
		#expect(!AppConfig.cacheFolder.path.isEmpty)
	}
}
