//
//  MainViewModel.swift
//  Alare
//
//  Created by Cizzuk on 2026/02/19.
//

import AppIntents
import Combine
import SwiftUI

@MainActor
class MainViewModel: ObservableObject {
    @ObservationIgnored private var register = AlarmRegister.shared
    @ObservationIgnored private var support = AlarmSupport.shared
    @ObservationIgnored private var waManager = WakeupActionManager.shared
    @ObservationIgnored private var draftPushTask: Task<Void, Never>?

    @Published var doingWakeupAction: WakeupAction? = nil
    var focusFilterWakeupAction: WakeupAction? = nil

    @Published var draft: AlarmSettings = AlarmSupport.shared.alarmSettings {
        didSet { pushDraftIfNeeded() }
    }

    @Published var timeSelection: Date = AlarmSupport.makeDateFromTime(
        hour: AlarmSupport.shared.alarmSettings.hour,
        minute: AlarmSupport.shared.alarmSettings.minute
    )
    {
        didSet {
            // Convert Date to hour and minute
            let (hour, minute) = AlarmSupport.makeTimeFromDate(timeSelection)
            // Update draft
            if draft.hour != hour || draft.minute != minute {
                draft.hour = hour
                draft.minute = minute
            }
        }
    }

    // MARK: - Lifecycle

    func onAppear() {
        syncAll()
    }

    func onChange(scenePhase: ScenePhase) {
        switch scenePhase {
        case .active:
            syncAll()
        case .inactive:
            break
        case .background:
            syncAll()
        @unknown default:
            break
        }
    }

    func handleContinueUserActivity(activity: NSUserActivity) {
        print("Continue user activity: ", activity.activityType)

        // Handle Universal Link
        if let url = activity.webpageURL {
            print("URL opened: ", url)
            handleUniversalLink(url: url)
        }
    }

    func handleOpenURL(url: URL) {
        print("URL opened: ", url)

        // Handle Universal Link
        if url.scheme == "https" || url.scheme == "http" {
            handleUniversalLink(url: url)
            return
        }

        // Get App URL Schemes
        let appURLSchemes = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
        let urlSchemes = appURLSchemes?.compactMap { $0["CFBundleURLSchemes"] as? [String] }.flatMap { $0 } ?? []

        // Check URL Scheme
        guard let scheme = url.scheme,
            urlSchemes.contains(scheme)
        else { return }

        // Parse URL
        switch url.host {
        case "wakeupaction":
            startWakeupAction()
        default:
            break
        }
    }

    private func handleUniversalLink(url: URL) {
        if url == URL(string: completeWakeupActionURL) {
            completeWakeupAction()
        }
    }

    // MARK: - Alarm Management

    func syncAll() {
        // Sync now
        Task {
            await support.validate()
            waManager.validate()
            syncDraft()
            syncFocusFilter()
        }
    }

    // Auto repush if draft has changed while waiting for the previous push to complete
    private func pushDraftIfNeeded() {
        guard draftPushTask == nil, draft != support.alarmSettings else { return }

        draftPushTask = Task {
            let snapshot = draft
            await support.push(snapshot)

            draftPushTask = nil

            guard draft == snapshot else {
                // Push again if draft has changed
                pushDraftIfNeeded()
                return
            }

            syncDraft()
        }
    }

    func syncDraft() {
        if draft != support.alarmSettings {
            draft = support.alarmSettings
        }

        // Sync timeSelection
        let date = AlarmSupport.makeDateFromTime(hour: draft.hour, minute: draft.minute)
        timeSelection = date
    }

    func startWakeupAction() {
        // Check if alarm is snoozed and action is not already doing
        guard register.registereds.nextSnooze != nil,
            doingWakeupAction == nil
        else { return }

        waManager.validate()

        // Start action
        if let focusFilterWakeupAction = focusFilterWakeupAction,
            focusFilterWakeupAction.isAvailable()
        {
            doingWakeupAction = focusFilterWakeupAction
        } else if waManager.settings.selected.isAvailable() {
            doingWakeupAction = waManager.settings.selected
        }
    }

    func completeWakeupAction() {
        Task {
            await support.completeWakeupAction()
            syncDraft()
        }
        doingWakeupAction = nil
        HapticManager.shared.playHaptics(.success)
    }

    func completeWakeupCheck() {
        Task {
            await support.completeWakeupCheck()
            syncDraft()
        }
        HapticManager.shared.playHaptics(.success)
    }

    // MARK: - Custom Sound

    func importCustomSoundHandler(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            if let url = urls.first,
                importCustomSoundFile(from: url)
            {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } else {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        case .failure(let error):
            print("Custom sound file import error: ", error)
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    func importCustomSoundFile(from url: URL) -> Bool {
        guard url.startAccessingSecurityScopedResource() else { return false }
        defer { url.stopAccessingSecurityScopedResource() }

        let fileManager = FileManager.default
        let customSoundDir = AlarmSound.customSoundDir
        let destinationURL = customSoundDir.appendingPathComponent(url.lastPathComponent)

        do {
            try fileManager.createDirectory(at: customSoundDir, withIntermediateDirectories: true)

            // Clear custom sound directory
            let existingFiles = try fileManager.contentsOfDirectory(
                at: customSoundDir,
                includingPropertiesForKeys: nil
            )
            for fileURL in existingFiles {
                try fileManager.removeItem(at: fileURL)
            }

            // Copy new custom sound
            try fileManager.copyItem(at: url, to: destinationURL)

            // Sync alarm
            Task { await AlarmSupport.shared.sync() }
            return true
        } catch {
            return false
        }
    }

    // MARK: - Focus Filter

    func syncFocusFilter() {
        Task {
            focusFilterWakeupAction = nil
            do {
                let filter: FocusFilterIntent = try await FocusFilterIntent.current
                focusFilterWakeupAction = filter.action
            } catch {
                focusFilterWakeupAction = nil
                print("Failed to fetch focus filter: ", error)
            }
        }
    }
}
