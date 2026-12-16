// `devsite doctor`: checks the devsite node first, prints how this machine is set up, then checks the outcomes devsite needs, whoever set them up. It writes nothing and runs no sudo, so it is safe to run any time; it exits 1 on any red check, so a script can use it as a gate.
import DevsiteMachine
import DevsiteNodeApi
import DevsiteSteps

extension CheckId {
    static let repoNames = CheckId("repo-names")
    static let repoNameHolder = CheckId("repo-name-holder")
}

/// Prints to the process's stdout and stderr; returns 1 on any red check.
package func doctorCommand(env: [String: String], cwd: String) async -> Int32 {
    await Context(env: env, cwd: cwd).doctor()
}

extension Context {
    /// As root, `doctor` would check the wrong user: `security verify-cert` reads the trust settings of the user who runs it, and with no `storage` line the storage path comes from root's home. A script that runs `doctor` under sudo gets exit 1, not a gate on the wrong keychain.
    private func refuseRoot() -> Bool {
        refuseRoot("doctor", sudoNote: "it never needs sudo", rerun: "bunx devsite doctor")
    }

    /// A name the node holds for a folder outside this repo belongs to another project: the two would take turns at one URL.
    private func repoChecks(_ projects: [RepoProject], _ node: NodeAnswer) -> [Check] {
        guard case let .answered(status) = node else {
            return [.skipped(.repoNameHolder, "this repo's names on the devsite node", "the node does not answer")]
        }
        return projects.map { repo in
            let label = "\(repo.name) is used by this repo only"
            guard let held = status.projects[repo.name], held.folder != cwd, !held.folder.hasPrefix("\(cwd)/") else {
                return .green(.repoNameHolder, label)
            }
            return .red(
                .repoNameHolder, label, "the project in \(held.folder) uses it too",
                fix: "pick another devSite.name for \(repo.project)",
            )
        }
    }

    private func thisRepoChecks(_ node: NodeAnswer) -> [Check] {
        let namesLabel = "every devSite name of this repo is valid and used by one project only"
        let projects: [RepoProject]
        do {
            projects = try discoverProjects(cwd)
        } catch {
            let bad = Check.red(.repoNames, namesLabel, error.message, fix: "edit that devSite.name")
            printSection("This repo (\(cwd))", [bad])
            return [bad]
        }
        guard !projects.isEmpty else {
            write("\nSkipped the checks of this repo: no package.json#devSite in \(cwd).\n")
            return []
        }
        let checks = [Check.green(.repoNames, namesLabel)] + repoChecks(projects, node)
        printSection("This repo (\(cwd))", checks)
        return checks
    }

    func doctor() async -> Int32 {
        if refuseRoot() {
            return 1
        }
        let settings: Settings
        switch readSettings() {
        case let .success(read):
            settings = read
        case let .failure(error):
            writeError("\(error.message)\n")
            return 1
        }
        write("\(paint(.bold, "devsite doctor"))\n")

        let reading = await readMachine(settings, findCaddyAndStorage(settings), for: .doctor) { section in
            printSection(section.heading, section.checks)
        }
        var checks = reading.checks
        write("\n\(paint(.bold, "Setup"))\n")
        for line in describeThings(reading) {
            write("  \(line)\n")
        }
        for section in reading.sections {
            printSection(section.heading, section.checks)
        }
        if case let .answered(status) = reading.node {
            let others = otherMachineChecks(status, reading.peers)
            if !others.isEmpty {
                printSection("Other machines", others)
            }
            checks += others
        }
        checks += thisRepoChecks(reading.node)

        let redCount = checks.count(where: \.isRed)
        write(redCount == 0
            ? "\n\(paint(.green, "Every check is green."))\n"
            : "\n\(paint(.red, "\(plural(redCount, "check", "checks")) red."))\n")
        return redCount == 0 ? 0 : 1
    }

    private func otherMachineChecks(_ status: Status, _ peers: [PeerState]) -> [Check] {
        let peerPort = status.tailnetListeners?.first.map { portOf($0.address) } ?? nodePort
        return peerChecks(peers, peerPort: peerPort, osFallbackPort: osFallbackPortOf(status, peerPort: peerPort))
    }
}
