import Foundation

enum PackageManager: String, CaseIterable, Identifiable {
    case homebrew
    case macports

    static let storageKey = "preferredPackageManager"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .homebrew: return "Homebrew"
        case .macports: return "MacPorts"
        }
    }

    var binDirectories: [String] {
        switch self {
        case .homebrew: return ["/opt/homebrew/bin", "/usr/local/bin"]
        case .macports: return ["/opt/local/bin"]
        }
    }

    var managerPaths: [String] {
        switch self {
        case .homebrew: return ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
        case .macports: return ["/opt/local/bin/port"]
        }
    }

    var binaryName: String {
        switch self {
        case .homebrew: return "brew"
        case .macports: return "port"
        }
    }

    var canInstallInApp: Bool { self == .homebrew }

    var websiteURL: String {
        switch self {
        case .homebrew: return "https://brew.sh"
        case .macports: return "https://www.macports.org/install.php"
        }
    }

    func installCommand(for tool: String) -> String {
        switch self {
        case .homebrew: return "brew install \(tool)"
        case .macports: return "sudo port install \(tool)"
        }
    }

    static var current: PackageManager {
        get {
            let raw = UserDefaults.standard.string(forKey: storageKey) ?? ""
            return PackageManager(rawValue: raw) ?? .homebrew
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: storageKey) }
    }

    // Preferred manager's directories first, then the rest so existing setups keep working
    static func searchPaths(for binary: String) -> [String] {
        let ordered = [current] + allCases.filter { $0 != current }
        return ordered.flatMap { $0.binDirectories.map { "\($0)/\(binary)" } }
    }
}
