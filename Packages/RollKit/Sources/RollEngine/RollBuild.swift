import Foundation

/// Which build of Roll a process runs: "<version> (<build number>)", then the `RollBuildCommit` (git short hash)
/// and `RollBuildStamp` (build time) that `scripts/build-app.sh` writes into the app's Info.plist, when present.
///
/// Read once, from the Info.plist on disk of the app that holds the executable (RollHelper runs from
/// `Album.app/Contents/MacOS`). So a helper that started before a new copy of the app was installed keeps
/// reporting its old build, and the app (`EngineStatus.build`) sees that it runs an old binary.
public enum RollBuild {
    public static let current: String = describe(readInfoPlist())

    /// The build text of an Info.plist.
    public static func describe(_ info: [String: Any]) -> String {
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let number = info["CFBundleVersion"] as? String ?? "?"
        var text = "\(version) (\(number))"
        for key in ["RollBuildCommit", "RollBuildStamp"] {
            if let value = (info[key] as? String)?.trimmingCharacters(in: .whitespaces), !value.isEmpty {
                text += " \(value)"
            }
        }
        return text
    }

    /// `Contents/Info.plist` next to `Contents/MacOS/<executable>`, else the main bundle's dictionary.
    static func readInfoPlist() -> [String: Any] {
        if let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let macOS = executable.deletingLastPathComponent()
            if macOS.lastPathComponent == "MacOS" {
                let plist = macOS.deletingLastPathComponent().appendingPathComponent("Info.plist")
                if let data = try? Data(contentsOf: plist),
                   let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                    return info
                }
            }
        }
        return Bundle.main.infoDictionary ?? [:]
    }
}
