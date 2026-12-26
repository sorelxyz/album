import Foundation
import Security

/// The names and code signing rules shared by the app, RollHelper and the Finder extension. This module has
/// Foundation and Security only, so the sandboxed extension links it without the engine.
public enum RollXPC {
    /// The helper's Mach service (the launch agent's `MachServices` key).
    public static let machServiceName = "app.roll.Roll.Helper"
    public static let appBundleID = "app.roll.Roll"
    public static let helperBundleID = "app.roll.Roll.Helper"

    /// The code signing requirement for clients of the helper: the app, signed by `teamID` with an
    /// Apple-issued certificate. Nil when `teamID` is not a valid team id (10 letters or digits), so
    /// no requirement is ever built from an empty or odd value. An identifier alone can be copied by
    /// an ad-hoc signed program, so the helper never accepts a client without the team.
    public static func clientRequirement(teamID: String) -> String? {
        requirement(identifier: appBundleID, teamID: teamID)
    }

    /// The requirement the app puts on the helper (the same team).
    public static func helperRequirement(teamID: String) -> String? {
        requirement(identifier: helperBundleID, teamID: teamID)
    }

    static func requirement(identifier: String, teamID: String) -> String? {
        guard isValidTeamID(teamID) else { return nil }
        return #"anchor apple generic and identifier ""# + identifier
            + #"" and certificate leaf[subject.OU] = ""# + teamID + #"""#
    }

    /// Apple team ids are 10 upper-case letters or digits.
    public static func isValidTeamID(_ value: String) -> Bool {
        value.count == 10 && value.allSatisfy { ($0.isASCII && $0.isUppercase) || ($0.isASCII && $0.isNumber) }
    }

    /// The team id in the code signature of this process; nil for ad-hoc or unsigned code.
    public static func ownTeamID() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
                == errSecSuccess,
              let dictionary = info as? [String: Any],
              let team = dictionary[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty
        else { return nil }
        return team
    }
}
