import AppKit

/// Asks GitHub for the latest release and tells the user. Nothing is downloaded
/// or installed: the button opens the release page.
@MainActor
final class Updates: ObservableObject {
    static let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    /// Fixed, so a response can never choose which page opens.
    private static let page = URL(string: "https://github.com/mahammadosmanov/monofader/releases/latest")!
    private static let api = URL(string: "https://api.github.com/repos/mahammadosmanov/monofader/releases/latest")!

    @Published private(set) var available: String?
    @Published private(set) var status: String?
    @Published var automatic = UserDefaults.standard.object(forKey: "checkForUpdates") as? Bool ?? true {
        didSet { UserDefaults.standard.set(automatic, forKey: "checkForUpdates") }
    }

    init() {
        Task { [weak self] in
            while let self {
                if self.automatic { await self.check() }
                try? await Task.sleep(for: .seconds(24 * 60 * 60))
            }
        }
    }

    func check() async {
        struct Release: Decodable { let tag_name: String }
        guard let (data, response) = try? await URLSession.shared.data(from: Self.api),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let release = try? JSONDecoder().decode(Release.self, from: data) else {
            status = "Cannot check for updates"
            return
        }
        available = Self.newer(release.tag_name, than: Self.current)
        status = available == nil ? "monofader is up to date" : nil
    }

    func open() { NSWorkspace.shared.open(Self.page) }

    /// The version in a tag such as "v1.2.3" if it is newer than current, else nil.
    nonisolated static func newer(_ tag: String, than current: String) -> String? {
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ Int($0) != nil }),
              version.compare(current, options: .numeric) == .orderedDescending else { return nil }
        return version
    }
}
