import Foundation

/// Everything saved for one app. Volume is remembered per output device.
struct AppSettings: Codable, Equatable {
    var volumes: [String: Double] = [:]
    var muted = false
    var route: String?
    var eq = EQ.flat

    var isDefault: Bool { self == AppSettings() }

    /// Converts the flat keys used up to 0.2.x.
    static func migrate(volumes: [String: Double], muted: [String], routes: [String: String], defaultUID: String) -> [String: AppSettings] {
        var result: [String: AppSettings] = [:]
        for (id, volume) in volumes { result[id, default: .init()].volumes[routes[id] ?? defaultUID] = volume }
        for id in muted { result[id, default: .init()].muted = true }
        for (id, route) in routes { result[id, default: .init()].route = route }
        return result
    }
}

typealias Preset = [String: AppSettings]
