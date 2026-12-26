import RollEngine

/// The settings, for pictures (`DevLaunchOptions`).
extension DevLaunchOptions {
    /// The page of `ROLL_DEV_ROUTE=settings:<part>`. A state of the keys without a route opens theirs.
    static func settingsPart(route: String?, showsKeys: Bool) -> SettingsPart? {
        guard let route else { return showsKeys ? .keys : nil }
        let parts = route.split(separator: ":")
        return parts.count == 2 && parts[0] == "settings" ? SettingsPart(rawValue: String(parts[1])) : nil
    }

    /// `ROLL_DEV_CONNECT`: the first free place, on its way to be connected. The details are made up.
    static func connectPlace(in pages: SettingsPages, _ forms: [DestinationForm], of app: AppEnvironment) async {
        guard let state = environment["ROLL_DEV_CONNECT"] else { return }
        while app.setup == nil { do { try await Task.sleep(for: .milliseconds(50)) } catch { return } }
        guard let form = forms.first(where: { SetupCheck.settings($0.id, in: app.setup) == nil }) else { return }
        let choice: PlaceChoice = switch state {
        case "drive": .drive
        case "storage", "ovh", "aws", "other": .storage
        default: .server
        }
        pages.show(.places)
        pages.connect(form.id, choice)
        form.choose(choice.kind)
        switch state {
        case "drive", "storage", "server": return
        case "ovh", "aws", "other":
            form.choose(state == "ovh" ? .ovh : state == "aws" ? .aws : .other)
            form.bucket = "my-album-backup"
            return
        default: (form.host, form.username, form.secret) = ("nas.example.net", "photos", "preview")
        }
        let key = "SHA256:mVPwvezndPv/ARoIadVY98vAC0g+P/5633yTC4d/wXE"
        try? await Task.sleep(for: .seconds(1))
        switch state {
        case "working": form.phase = .working
        case "failed": form.phase = .failed("The server did not accept the username or the password.")
        case "trust":
            form.phase = .needsTrust(
                message: "Album has not sent the password yet. Check that the server's key is \(key), then choose Trust this server.",
                fingerprint: key, key: "", tested: form.settings)
        case "connected": form.phase = .connected(message: "Connected.", fingerprint: key)
        default: break
        }
    }
}
