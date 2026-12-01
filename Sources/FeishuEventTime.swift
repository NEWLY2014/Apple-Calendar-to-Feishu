import Foundation

enum FeishuEventTime {
    private static let ianaIdentifiers = Set(TimeZone.knownTimeZoneIdentifiers)

    static func timestamp(_ date: Date, zone: TimeZone) -> [String: String] {
        [
            "timestamp": String(Int(date.timeIntervalSince1970)),
            "timezone": ianaIdentifier(for: zone, at: date)
        ]
    }

    private static func ianaIdentifier(for zone: TimeZone, at date: Date) -> String {
        if ianaIdentifiers.contains(zone.identifier) { return zone.identifier }

        // Apple's fixed-offset identifiers (e.g. GMT+0800) are not IANA names.
        // IANA's Etc/GMT identifiers use the opposite sign for whole-hour offsets.
        let offset = zone.secondsFromGMT(for: date)
        let hours = offset / 3600
        if offset == 0 { return "UTC" }
        if offset % 3600 == 0, (-12...14).contains(hours) {
            return hours > 0 ? "Etc/GMT-\(hours)" : "Etc/GMT+\(-hours)"
        }
        // UTC keeps the same instant for fixed offsets without an IANA equivalent.
        return "UTC"
    }
}
