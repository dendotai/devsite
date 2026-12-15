// Sparkle in the devsite node (ADR 0008): a found update installs with no prompt, as devsite.app has no window to show one.
import DevsiteMachine
import DevsiteNode
import Foundation
import Sparkle

public final class SparkleUpdater: NSObject, NodeUpdater, SPUUserDriver {
    /// Held to keep Sparkle running, and for a check at once.
    private var updater: SPUUpdater?
    private var installing: (() -> Void)?
    private var restart: (() -> Void)?

    override public init() {}

    public func start(installing: @escaping () -> Void, restart: @escaping () -> Void) {
        self.installing = installing
        self.restart = restart
        let sparkle = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: nil)
        do {
            try sparkle.start()
            updater = sparkle
        } catch {
            logError("the updater did not start: \(error)")
        }
    }

    /// Sparkle skips a check while one runs or an update installs.
    public func checkNow() {
        updater?.checkForUpdatesInBackground()
    }

    public func show(_: SPUUpdatePermissionRequest, reply: (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
    }

    public func showUserInitiatedUpdateCheck(cancellation _: () -> Void) {}

    public func showUpdateFound(
        with appcastItem: SUAppcastItem,
        state _: SPUUserUpdateState,
        reply: (SPUUserUpdateChoice) -> Void,
    ) {
        // An information-only item has nothing to install, and Sparkle's documentation forbids an install reply to it.
        if appcastItem.isInformationOnlyUpdate {
            reply(.dismiss)
        } else {
            logError("installs devsite \(appcastItem.displayVersionString)")
            reply(.install)
        }
    }

    public func showUpdateReleaseNotes(with _: SPUDownloadData) {}

    public func showUpdateReleaseNotesFailedToDownloadWithError(_: any Error) {}

    public func showUpdateNotFoundWithError(_: any Error, acknowledgement: () -> Void) {
        acknowledgement()
    }

    /// The next daily check tries again.
    public func showUpdaterError(_ error: any Error, acknowledgement: () -> Void) {
        logError("the update failed: \(error)")
        acknowledgement()
    }

    public func showDownloadInitiated(cancellation _: () -> Void) {}

    public func showDownloadDidReceiveExpectedContentLength(_: UInt64) {}

    public func showDownloadDidReceiveData(ofLength _: UInt64) {}

    public func showDownloadDidStartExtractingUpdate() {}

    public func showExtractionReceivedProgress(_: Double) {}

    public func showReady(toInstallAndRelaunch reply: (SPUUserUpdateChoice) -> Void) {
        logError("update ready, install")
        reply(.install)
    }

    public func showInstallingUpdate(
        withApplicationTerminated terminated: Bool,
        retryTerminatingApplication _: () -> Void,
    ) {
        logError("update installing, app terminated: \(terminated)")
        installing?()
    }

    public func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: () -> Void) {
        logError("update installed, relaunched: \(relaunched); the node restarts")
        acknowledgement()
        restart?()
    }

    public func dismissUpdateInstallation() {}
}
