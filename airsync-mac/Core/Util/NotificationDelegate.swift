//
//  NotificationDelegate.swift
//  airsync-mac
//
//  Created by Sameera Sandakelum on 2025-07-30.
//

import SwiftUI
import UserNotifications

@MainActor
class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let userInfo = response.notification.request.content.userInfo
        let notificationType = userInfo["type"] as? String ?? ""
        
        // Handle call notification actions
        if notificationType == "call" {
            let eventId = userInfo["eventId"] as? String ?? response.notification.request.identifier
            
            if response.actionIdentifier == "ACCEPT_CALL" {
                print("[notification-delegate] User accepted call: \(eventId)")
                WebSocketServer.shared.sendCallAction(eventId: eventId, action: "accept")
            } else if response.actionIdentifier == "DECLINE_CALL" {
                print("[notification-delegate] User declined call: \(eventId)")
                WebSocketServer.shared.sendCallAction(eventId: eventId, action: "decline")
            }
            
            // Remove the notification
            DispatchQueue.main.async {
                AppState.shared.removeCallEventById(eventId)
            }
        }
        // Handle Quick Share notification actions
        else if notificationType == "quickshare" {
            let transferID = userInfo["transferID"] as? String ?? ""
            if response.actionIdentifier == "QUICKSHARE_ACCEPT" {
                QuickShareManager.shared.handleUserConsent(transferID: transferID, accepted: true)
            } else if response.actionIdentifier == "QUICKSHARE_DECLINE" {
                QuickShareManager.shared.handleUserConsent(transferID: transferID, accepted: false)
            }
        }
        // Handle link open
        else if response.actionIdentifier == "OPEN_LINK" {
            if let urlString = userInfo["url"] as? String, let url = URL(string: urlString) {
                NSWorkspace.shared.open(url)
            }
        }
        // Handle view action
        else if response.actionIdentifier == "VIEW_ACTION" {
            if let package = userInfo["package"] as? String {
                Task { @MainActor in
                    if AppState.shared.shouldUsePhoneLinkMirroring {
                        PhoneLinkManager.shared.mirrorApp(packageName: package)
                    } else if let ip = AppState.shared.device?.ipAddress,
                              let name = AppState.shared.device?.name {
                        ADBConnector.startScrcpy(
                            ip: ip,
                            port: AppState.shared.adbPort,
                            deviceName: name,
                            package: package
                        )
                    } else {
                        print("[notification-delegate] Missing device details or package for scrcpy.")
                    }
                }
            }
        }
        // Handle body tap (user clicked the notification itself, not an action button)
        else if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            if AppState.shared.openAppOnNotificationClick,
               let package = userInfo["package"] as? String {
                let opened = MacAppLaunchManager.open(package: package)
                if !opened {
                    print("[notification-delegate] No launch preference configured for package: \(package)")
                }
            }
        }
        // Handle custom actions
        else if response.actionIdentifier.hasPrefix("ACT_") {
            let actionName = String(response.actionIdentifier.dropFirst(4))
            let nid = userInfo["nid"] as? String ?? response.notification.request.identifier

            var replyText: String? = nil
            if let textResp = response as? UNTextInputNotificationResponse {
                replyText = textResp.userText
            }
            WebSocketServer.shared.sendNotificationAction(id: nid, name: actionName, text: replyText)
        }

        completionHandler()
    }

}
