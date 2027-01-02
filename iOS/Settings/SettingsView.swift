//
//  SettingsView.swift
//  NetNewsWire-iOS
//

import SwiftUI
import Account
import RSCore

struct SettingsView: View {

	@State private var sortDirection = AppDefaults.shared.timelineSortDirection
	@State private var showingResetConfirmation = false
	@State private var isResettingSync = false
	@State private var resetError: String?

	var body: some View {
		Form {
			Section(NSLocalizedString("Reading", comment: "Settings section")) {
				ArticleTextSizePicker()
				Picker(selection: $sortDirection) {
					Text(NSLocalizedString("Oldest First", comment: "Sort order")).tag(ComparisonResult.orderedAscending)
					Text(NSLocalizedString("Newest First", comment: "Sort order")).tag(ComparisonResult.orderedDescending)
				} label: {
					Label(NSLocalizedString("Sort Articles", comment: "Sort Articles"), systemImage: "arrow.up.arrow.down")
				}
				.pickerStyle(.menu)
			}

			Section(NSLocalizedString("Troubleshooting", comment: "Settings section")) {
				NavigationLink {
					ActivityLogView()
				} label: {
					Label(NSLocalizedString("Activity Log", comment: "Activity Log"), systemImage: "list.bullet.rectangle")
				}
				NavigationLink {
					ErrorLogView()
				} label: {
					Label(NSLocalizedString("Error Log", comment: "Error Log"), systemImage: "exclamationmark.triangle")
				}
			}

			Section {
				Button {
					showingResetConfirmation = true
				} label: {
					HStack {
						Label(NSLocalizedString("Reset iCloud Sync", comment: "Reset iCloud Sync"), systemImage: "arrow.clockwise.icloud")
						if isResettingSync {
							Spacer()
							ProgressView()
								.controlSize(.small)
						}
					}
				}
				.disabled(isResettingSync)
			} footer: {
				Text(NSLocalizedString("Downloads everything from iCloud again, then uploads anything missing. Nothing is deleted.", comment: "Reset iCloud Sync footer"))
			}

			Section {
				Text("\(Bundle.main.appName) \(Bundle.main.versionNumber) (Build \(Bundle.main.buildNumber))")
					.font(.footnote)
					.foregroundStyle(.secondary)
					.frame(maxWidth: .infinity)
					.listRowInsets(EdgeInsets())
					.listRowBackground(Color.clear)
			}
		}
		.softTopScrollEdge()
		.onChange(of: sortDirection) { _, newValue in
			if AppDefaults.shared.timelineSortDirection != newValue {
				AppDefaults.shared.timelineSortDirection = newValue
			}
		}
		.onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
			let current = AppDefaults.shared.timelineSortDirection
			if sortDirection != current {
				sortDirection = current
			}
		}
		.alert(NSLocalizedString("Reset iCloud Sync?", comment: "Reset iCloud Sync alert title"), isPresented: $showingResetConfirmation) {
			Button(NSLocalizedString("Cancel", comment: "Cancel button"), role: .cancel) {}
			Button(NSLocalizedString("Reset", comment: "Reset button")) {
				resetiCloudSync()
			}
		} message: {
			Text(NSLocalizedString("NetNewsList will download everything from iCloud again, then upload any article on this device that iCloud doesn’t have. Nothing is deleted.", comment: "Reset iCloud Sync alert message"))
		}
		.alert(
			NSLocalizedString("Error", comment: "Error alert title"),
			isPresented: Binding(get: { resetError != nil }, set: { if !$0 { resetError = nil } })
		) {
			Button(NSLocalizedString("OK", comment: "OK button"), role: .cancel) {}
		} message: {
			Text(resetError ?? "")
		}
	}

	private func resetiCloudSync() {
		guard !isResettingSync else {
			return
		}
		isResettingSync = true
		Task {
			defer { isResettingSync = false }
			do {
				try await AccountManager.shared.defaultAccount.resetiCloudSync()
			} catch {
				resetError = error.localizedDescription
			}
		}
	}
}

extension View {
	@ViewBuilder
	func softTopScrollEdge() -> some View {
		if #available(iOS 26, *) {
			self.scrollEdgeEffectStyle(.soft, for: .top)
		} else {
			self
		}
	}
}
