//
//  AlarmSupport.swift
//  Alare
//
//  Created by Cizzuk on 2026/02/19.
//

import ActivityKit
import AlarmKit
import Combine
import UIKit
import UserNotifications
import WidgetKit

// Manages user settings and communication with AlarmRegister

@MainActor
final class AlarmSupport: ObservableObject {
    static let shared = AlarmSupport()
    private static let hardModeSnoozeInterval: TimeInterval = 5
    private static let hardModeSnoozeIntervalVoiceOver: TimeInterval = 15

    @ObservationIgnored private var register = AlarmRegister.shared
    @ObservationIgnored private var wcManager = WakeupCheckManager.shared

    @Published private(set) var alarmSettings = AlarmSettings.load() {
        didSet {
            alarmSettings.save()
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    private init() {
        Task { await validate() }
    }

    func isAuthorizationDenied() async -> Bool {
        if AlarmManager.shared.authorizationState == .notDetermined {
            _ = try? await AlarmManager.shared.requestAuthorization()
        }

        if AlarmManager.shared.authorizationState == .denied {
            alarmSettings.isEnabled = false
            register.cancelMainAlarm()
            register.endSnooze()
            register.clearAllAlarmsFromSystem()
            return true
        }

        return false
    }

    // Validate current settings and registered alarms
    func validate() async {
        // Remove invalid alarms from system
        try? await register.validateSystemAlarms()

        if await isAuthorizationDenied() { return }

        // If the alarm is disabled, kill
        if !alarmSettings.isEnabled {
            register.cancelMainAlarm()
        }

        // If there is nextSnooze
        if let nextSnooze = register.registereds.nextSnooze,
            case .fixed(let date) = nextSnooze.schedule
        {
            // If it's past time, reschedule snooze
            if date < Date() {
                await addNextSnooze()
                print("Snooze rescheduled due to past time")
            }

            // Live Activity check
            if !SnoozeActivityManager.isActive() {
                SnoozeActivityManager.start()
                print("Snooze Live Activity restarted")
            }
        } else if SnoozeActivityManager.isActive() {
            // If there is no nextSnooze but Live Activity is active, end it
            SnoozeActivityManager.endAll()
        }
    }

    // Push new settings and update main alarm
    func push(_ newAlarm: AlarmSettings) async {
        alarmSettings = newAlarm
        await sync()
    }

    // Sync settings to system alarm
    func sync() async {
        if await isAuthorizationDenied() { return }

        if !alarmSettings.isEnabled {
            register.cancelMainAlarm()
            return
        }

        // Create AlarmItem
        let uuid = UUID()

        // Create schedule
        let time = Alarm.Schedule.Relative.Time(
            hour: alarmSettings.hour,
            minute: alarmSettings.minute
        )

        let repeats: Alarm.Schedule.Relative.Recurrence = {
            if alarmSettings.repeats.isEmpty {
                return .never
            } else {
                return .weekly(Array(alarmSettings.repeats))
            }
        }()

        let schedule = Alarm.Schedule.relative(
            Alarm.Schedule.Relative(time: time, repeats: repeats)
        )

        let item = AlarmItem(
            uuid: uuid,
            schedule: schedule,
            title: "Alarm",
            sound: alarmSettings.sound,
            isSnooze: false,
            isWakeupCheck: false
        )
        await register.pushMainAlarm(item: item)
    }

    // Clear all snooze and check alarms
    func killAll() async {
        register.endSnooze()
        register.endWakeupCheckSnooze()
        await removeWakeupCheckNotifications()
        await validate()
        SnoozeActivityManager.endAll()
    }

    // MARK: - Wake-up Action Snooze

    func addNextSnoozeAction(uuid: UUID?) async {
        if let uuid = uuid {
            register.stopAlarm(uuid: uuid)
        }

        await addNextSnooze()

        // If the alarm is not set to repeat, disable it
        if alarmSettings.repeats.isEmpty {
            alarmSettings.isEnabled = false
            register.cancelMainAlarm()
        }

        await validate()
    }

    func addNextSnooze() async {
        let uuid = UUID()
        let interval: TimeInterval = createSnoozeInterval()
        let date = Date().addingTimeInterval(interval)
        let schedule = Alarm.Schedule.fixed(date)

        let alarmItem = AlarmItem(
            uuid: uuid,
            schedule: schedule,
            title: "Snooze \(register.registereds.snoozeCount + 1)",
            sound: alarmSettings.sound,
            isSnooze: true,
            isWakeupCheck: false
        )

        await register.pushSnooze(item: alarmItem)
        if SnoozeActivityManager.isActive() {
            SnoozeActivityManager.update()
        } else {
            SnoozeActivityManager.start()
        }
    }

    // End snooze completely
    func completeWakeupAction() async {
        register.endSnooze()
        await validate()
        SnoozeActivityManager.endAll()

        if wcManager.settings.isEnabled {
            await scheduleWakeupCheckSnooze()
        }
    }

    // MARK: - Wake-up Check Snooze

    func scheduleWakeupCheckSnooze() async {
        guard wcManager.settings.isEnabled else { return }

        await removeWakeupCheckNotifications()

        let uuid = UUID()
        let interval = TimeInterval((wcManager.settings.startAfter + wcManager.settings.alarmAfter) * 60)
        let date = Date().addingTimeInterval(interval)
        let schedule = Alarm.Schedule.fixed(date)

        let alarmItem = AlarmItem(
            uuid: uuid,
            schedule: schedule,
            title: "Wake-up Check",
            sound: alarmSettings.sound,
            isSnooze: true,
            isWakeupCheck: true
        )

        let startTime = Date().addingTimeInterval(TimeInterval(wcManager.settings.startAfter * 60))
        await register.pushWakeupCheckSnooze(item: alarmItem, startTime: startTime)

        let content = UNMutableNotificationContent()
        content.title = "Wake-up Check is Available!"
        content.body = "Tap to confirm you're awake."
        content.userInfo = ["type": "wakeup_check"]
        content.sound = UNNotificationSound(named: UNNotificationSoundName(rawValue: "Check.caf"))
        content.interruptionLevel = .timeSensitive

        await UserNotificationSupport.addNotification(
            content,
            trigger: UNTimeIntervalNotificationTrigger(
                timeInterval: TimeInterval(wcManager.settings.startAfter * 60),
                repeats: false
            )
        )
    }

    func completeWakeupCheck() async {
        register.endWakeupCheckSnooze()
        await validate()
        await removeWakeupCheckNotifications()
    }

    // MARK: - Private Helpers

    private func removeWakeupCheckNotifications() async {
        let notificationCenter = UNUserNotificationCenter.current()

        let pendingRequests = await notificationCenter.pendingNotificationRequests()
        var pendingIdentifiers: [String] = []
        for request in pendingRequests {
            if request.content.userInfo["type"] as? String == "wakeup_check" {
                pendingIdentifiers.append(request.identifier)
            }
        }
        notificationCenter.removePendingNotificationRequests(withIdentifiers: pendingIdentifiers)

        let deliveredNotifications = await notificationCenter.deliveredNotifications()
        var deliveredIdentifiers: [String] = []
        for notification in deliveredNotifications {
            if notification.request.content.userInfo["type"] as? String == "wakeup_check" {
                deliveredIdentifiers.append(notification.request.identifier)
            }
        }
        notificationCenter.removeDeliveredNotifications(withIdentifiers: deliveredIdentifiers)
    }

    private func createSnoozeInterval() -> TimeInterval {
        let interval: TimeInterval
        if alarmSettings.isHardMode {
            if UIAccessibility.isVoiceOverRunning {
                interval = Self.hardModeSnoozeIntervalVoiceOver
            } else {
                interval = Self.hardModeSnoozeInterval
            }
        } else {
            interval = TimeInterval(alarmSettings.snoozeInterval * 60)
        }
        return interval
    }

    // MARK: - Public Helpers

    // Create Date from hour and minute
    nonisolated static func makeDateFromTime(hour: Int, minute: Int) -> Date {
        let calendar = Calendar.current
        let base = calendar.startOfDay(for: Date())
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: base) ?? base
    }

    // Create hour and minute from Date
    nonisolated static func makeTimeFromDate(_ date: Date) -> (hour: Int, minute: Int) {
        let calendar = Calendar.current
        let components = calendar.dateComponents([.hour, .minute], from: date)
        return (components.hour ?? 0, components.minute ?? 0)
    }
}
