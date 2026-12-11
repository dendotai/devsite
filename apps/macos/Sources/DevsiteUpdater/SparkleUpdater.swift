// Sparkle in the devsite node (ADR 0008): the app's Info.plist gives the feed, the EdDSA key, and the daily check, and a found update installs with no prompt, as devsite.app has no window to show one.
import DevsiteNode
import Foundation
import Sparkle

public final class SparkleUpdater: NSObject, NodeUpdater, SPUUserDriver {
    /// Held only to keep Sparkle running.
    private var updater: SPUUpdater?
    private var restart: (() -> Void)?

    override public init() {}

    public func start(restart: @escaping () -> Void) {
        self.restart = restart
        let sparkle = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: nil)
        do {
            try sparkle.start()
            updater = sparkle
        } catch {
            log("the updater did not start: \(error)")
        }
    }

    private func log(_ line: String) {
        print("devsite node: \(line)")
        fflush(stdout)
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
            log("installs devsite \(appcastItem.displayVersionString)")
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
        log("the update failed: \(error)")
        acknowledgement()
    }

    public func showDownloadInitiated(cancellation _: () -> Void) {}

    public func showDownloadDidReceiveExpectedContentLength(_: UInt64) {}

    public func showDownloadDidReceiveData(ofLength _: UInt64) {}

    public func showDownloadDidStartExtractingUpdate() {}

    public func showExtractionReceivedProgress(_: Double) {}

    public func showReady(toInstallAndRelaunch reply: (SPUUserUpdateChoice) -> Void) {
        log("update ready, install")
        reply(.install)
    }

    public func showInstallingUpdate(
        withApplicationTerminated terminated: Bool,
        retryTerminatingApplication _: () -> Void,
    ) {
        log("update installing, app terminated: \(terminated)")
    }

    public func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: () -> Void) {
        log("update installed, relaunched: \(relaunched); the node restarts")
        acknowledgement()
        restart?()
    }

    public func dismissUpdateInstallation() {}
}
