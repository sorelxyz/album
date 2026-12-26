import Foundation

/// "Pause uploads": the workers wait with `PauseReason.userPaused` until "Resume uploads". The choice is saved in
/// `config.json`, so it holds across restarts. Imports (copies to the Mac) go on while paused. A pause stops the
/// transfers in flight at once; they keep their resume state, so "Resume uploads" continues them.
extension Engine {
    public func setUploadsPaused(_ paused: Bool) async throws {
        guard currentConfig.uploadsPaused != paused else { return }
        try changeConfig { $0.uploadsPaused = paused }
        uploadPolicy.setUserPaused(paused)
        if paused {
            // The transfers in flight stop now (their resume state stays), not when they finish.
            await cancelUploadsInFlight()
            await shareRunner?.interrupt()
        } else {
            // A password the keychain refused at start is read again (macOS asks again) before uploads go on.
            await retryUnreadableSecrets()
            restartStallClock()
            askAgainNow()
            wakeUploadWorkers()
            await shareRunner?.wake()
        }
        publishSoon()
    }
}
