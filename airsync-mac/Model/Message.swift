//
//  Message.swift
//  airsync-mac
//
//  Created by Sameera Sandakelum on 2025-07-29.
//
import Foundation

enum MessageType: String, Codable {
    case device
    case macInfo
    case notification
    case notificationAction
    case notificationActionResponse
    case notificationUpdate
    case status
    case lockStatus
    case mediaDragStart
    case mediaGridState
    case dismissalResponse
    case mediaControlResponse
    case macMediaControl
    case macMediaControlResponse
    case appIcons
    case clipboardUpdate
    case callEvent = "call_event"
    case callProgress = "call_progress"
    case callControl
    case callControlResponse
    // wake up / quick connect
    case wakeUpRequest
    // sent by Android right before it closes the socket for a user-initiated disconnect
    case userDisconnected
    case pong
    // remote control (Mac)
    case remoteControl
    case volumeControl // outgoing from Mac (legacy/other direction)
    case macVolume     // outgoing from Mac
    case toggleAppNotif // outgoing from Mac
    // file browser
    case browseLs
    case browseData
    // websocket authentication
    case authHello
    case authChallenge
    case authResponse
    case ack
    case unknown
}

struct Message: Decodable {
    let type: MessageType
    let rawType: String
    let data: CodableValue
    let v: Int?
    let id: String?
    let ts: Int64?
    let sid: String?
    let seq: Int64?

    private enum CodingKeys: String, CodingKey {
        case type, data, v, id, ts, sid, seq
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        rawType = try container.decode(String.self, forKey: .type)
        type = MessageType(rawValue: rawType) ?? .unknown
        data = try container.decode(CodableValue.self, forKey: .data)
        v = try? container.decodeIfPresent(Int.self, forKey: .v)
        id = try? container.decodeIfPresent(String.self, forKey: .id)
        ts = try? container.decodeIfPresent(Int64.self, forKey: .ts)
        sid = try? container.decodeIfPresent(String.self, forKey: .sid)
        seq = try? container.decodeIfPresent(Int64.self, forKey: .seq)
    }
}
