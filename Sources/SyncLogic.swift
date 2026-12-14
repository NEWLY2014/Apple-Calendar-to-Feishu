import Foundation
import CryptoKit

struct AppleKey {
    let base: String
    let legacy: String
    let recurring: Bool
    var key: String { recurring ? legacy : base }

    init(calendar: String, item: String, occurrence: Date, recurring: Bool) {
        base = calendar + "|" + item
        legacy = base + "|" + String(Int(occurrence.timeIntervalSince1970))
        self.recurring = recurring
    }

    // Old versions stored the start timestamp even for standalone events.
    func legacyCandidates(in keys: Set<String>) -> Set<String> {
        keys.filter { $0.hasPrefix(base + "|") && Int($0.dropFirst(base.count + 1)) != nil }
    }

    func match(in keys: Set<String>) -> String? {
        if keys.contains(key) { return key }
        guard !recurring else { return nil }
        if keys.contains(legacy) { return legacy }
        let candidates = legacyCandidates(in: keys)
        return candidates.count == 1 ? candidates.first : nil
    }
}

typealias JSONObject = [String: Any]

struct ImportRecord: Codable {
    let id: String
    let localID: String
    let start: Date
    let end: Date
    let allDay: Bool
    let title: String
}

struct Mirror: Codable {
    var owner: String?
    var calendarID: String?
    var events: [String: ImportRecord] = [:]
}

struct RemoteEvent {
    let id: String
    let title: String
    let start: Date
    let end: Date
    let allDay: Bool
    let zone: TimeZone?
    let notes: String?
    let location: String?
    let free: Bool

    static func marker(owner: String, id: String) -> URL {
        let digest = SHA256.hash(data: Data((owner + "|" + id).utf8)).map { String(format: "%02x", $0) }.joined()
        return URL(string: "apple-feishu-sync://event/" + digest)!
    }

    init(_ raw: JSONObject) throws {
        guard let key = raw["event_id"] as? String, !key.isEmpty,
              let a = raw["start_time"] as? JSONObject, let b = raw["end_time"] as? JSONObject else {
            throw CLIError.failed("飞书日程缺少标识或时间，请重新预览。")
        }
        id = key
        title = (raw["summary"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "无标题日程"
        notes = raw["description"] as? String
        location = (raw["location"] as? JSONObject)?["name"] as? String
        free = raw["free_busy_status"] as? String == "free"
        let invalid = CLIError.failed("飞书日程「\(title)」时间无效。")
        if let day = a["date"] as? String, !day.isEmpty {
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.timeZone = .current
            format.dateFormat = "yyyy-MM-dd"
            guard let last = b["date"] as? String, let firstDate = format.date(from: day),
                  let lastDate = format.date(from: last),
                  let exclusive = Calendar.current.date(byAdding: .day, value: 1, to: lastDate) else { throw invalid }
            start = firstDate
            end = exclusive
            allDay = true
            zone = nil
        } else {
            func stamp(_ field: JSONObject) -> Date? {
                guard let value = field["timestamp"], let epoch = Int64(String(describing: value)) else { return nil }
                return Date(timeIntervalSince1970: Double(epoch))
            }
            guard let from = stamp(a), let to = stamp(b) else { throw invalid }
            start = from
            end = to
            allDay = false
            zone = (a["timezone"] as? String).flatMap(TimeZone.init(identifier:))
        }
        guard end > start else { throw invalid }
    }
}

struct RemoteView {
    var events: [String: RemoteEvent] = [:]
    var cancelled = Set<String>()
    var seen = Set<String>()
    var skipped = 0

    mutating func ingest(_ rows: [JSONObject], owner: String, calendar: String, exported: Set<String>,
                         invitations: Bool, allDay: Bool) throws {
        for row in rows {
            guard let id = row["event_id"] as? String, !id.isEmpty else { throw CLIError.failed("飞书返回了缺少 ID 的日程。") }
            guard seen.insert(id).inserted, !exported.contains(id),
                  !exported.contains(row["recurring_event_id"] as? String ?? "") else { continue }
            if row["status"] as? String == "cancelled" {
                cancelled.insert(id)
                continue
            }
            if ["decline", "removed"].contains(row["self_rsvp_status"] as? String ?? "") { continue }
            let creator = (row["event_organizer"] as? JSONObject)?["user_id"] as? String
            let own = row["organizer_calendar_id"] as? String == calendar || creator == owner
            guard invitations || own else { skipped += 1; continue }
            let event = try RemoteEvent(row)
            if allDay || !event.allDay { events[id] = event }
        }
    }

    static func read(start: Date, end: Date, owner: String, exported: Set<String>, invitations: Bool,
                     allDay: Bool, check: [String], call: ([String]) throws -> JSONObject) throws -> RemoteView {
        func query(_ args: [String]) throws -> JSONObject {
            let result = try call(["calendar"] + args + ["--as", "user", "--format", "json"])
            guard let data = result["data"] as? JSONObject else { throw CLIError.failed("无法读取飞书日历数据。") }
            return data
        }
        let response = try query(["calendars", "primary"])
        guard let calendars = response["calendars"] as? [JSONObject], calendars.count == 1,
              let primary = calendars.first?["calendar"] as? JSONObject,
              let calendar = primary["calendar_id"] as? String, !calendar.isEmpty else {
            throw CLIError.failed("无法识别飞书主日历，请检查日历读取权限。")
        }
        var view = RemoteView()
        var cursor = Int(start.timeIntervalSince1970)
        let limit = Int(end.timeIntervalSince1970)
        while cursor < limit {
            let next = min(cursor + 30 * 86400, limit)
            let data = try query(["events", "instance_view", "--calendar-id", calendar,
                                  "--user-id-type", "open_id", "--start-time", String(cursor), "--end-time", String(next)])
            guard let rows = data["items"] as? [JSONObject] ?? (data["items"] == nil || data["items"] is NSNull ? [] : nil),
                  data["has_more"] as? Bool != true else { throw CLIError.failed("飞书返回的日程不完整，请缩短范围后重试。") }
            try view.ingest(rows, owner: owner, calendar: calendar, exported: exported, invitations: invitations, allDay: allDay)
            cursor = next
        }
        // A missing instance can simply have moved. Only explicit cancellations authorize removal.
        for id in check where !view.seen.contains(id) && !exported.contains(id) {
            let result = try query(["events", "get", "--calendar-id", calendar, "--event-id", id])
            if let row = result["event"] as? JSONObject, row["event_id"] as? String == id,
               row["status"] as? String == "cancelled" { view.cancelled.insert(id) }
        }
        view.events = view.events.filter { $0.value.start < end && $0.value.end > start }
        return view
    }
}
