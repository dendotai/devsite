// Sparkle in the devsite node (ADR 0008): a found update installs with no prompt, as devsite.app has no window to show one.
import DevsiteMachine
import DevsiteNode
import Foundation
import Sparkle

// Only a build with PUBLISHED_RELEASE uses it (main.swift), and the analyzer reads one without.
// swiftlint:disable:next unused_declaration
package final class SparkleUpdater: NSObject, NodeUpdater, SPUUserDriver {
    /// Held to keep Sparkle running, and for a check at once.
    private var updater: SPUUpdater?
    private let installing: @Sendable () -> Void
    private let restart: @Sendable () -> Void

    package nonisolated init(
        installing: @escaping @Sendable () -> Void, restart: @escaping @Sendable () -> Void,
    ) {
        self.installing = installing
        self.restart = restart
        super.init()
    }

    package func start() {
        let sparkle = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: nil)
        do {
            try sparkle.start()
            updater = sparkle
        } catch {
            logError("the updater did not start: \(error)")
        }
    }

    /// Sparkle skips a check while one runs or an update installs.
    package func checkNow() {
        updater?.checkForUpdatesInBackground()
    }

    package func show(_: SPUUpdatePermissionRequest, reply: (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
    }

    package func showUserInitiatedUpdateCheck(cancellation _: () -> Void) {}

    package func showUpdateFound(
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

    package func showUpdateReleaseNotes(with _: SPUDownloadData) {}

    package func showUpdateReleaseNotesFailedToDownloadWithError(_: any Error) {}

    package func showUpdateNotFoundWithError(_: any Error, acknowledgement: () -> Void) {
        acknowledgement()
    }

    /// The next daily check tries again.
    package func showUpdaterError(_ error: any Error, acknowledgement: () -> Void) {
        logError("the update failed: \(error)")
        acknowledgement()
    }

    package func showDownloadInitiated(cancellation _: () -> Void) {}

    package func showDownloadDidReceiveExpectedContentLength(_: UInt64) {}

    package func showDownloadDidReceiveData(ofLength _: UInt64) {}

    package func showDownloadDidStartExtractingUpdate() {}

    package func showExtractionReceivedProgress(_: Double) {}

    package func showReady(toInstallAndRelaunch reply: (SPUUserUpdateChoice) -> Void) {
        logError("update ready, install")
        reply(.install)
    }

    package func showInstallingUpdate(
        withApplicationTerminated terminated: Bool,
        retryTerminatingApplication _: () -> Void,
    ) {
        logError("update installing, app terminated: \(terminated)")
        installing()
    }

    package func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: () -> Void) {
        logError("update installed, relaunched: \(relaunched); the node restarts")
        acknowledgement()
        restart()
    }

    package func dismissUpdateInstallation() {}
}
