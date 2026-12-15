// The zsh script of devsite's dnsmasq watcher (ADR 0003), which its root LaunchDaemon runs.

// The script is one string, longer than a function body may be.
// swiftlint:disable line_length function_body_length
/// The watcher starts a dnsmasq that exited only on the next settled change, so a failing dnsmasq never loops. The macOS firewall blocks a root dnsmasq it does not list as allowed, and keys the entry on the binary's real path, which a `brew upgrade` changes; `--unblockapp` alone adds no entry (#252). So before each start the watcher adds the real path, allows it, records an added path for `uninstall`, and removes the entries of dnsmasq Cellar paths that no longer exist. A `brew upgrade` leaves the old dnsmasq running, so the node posts the notification `dnsmasqNotification` after one (ADR 0009) and the watcher restarts dnsmasq; notifyutil runs beside scutil in the coprocess, so both print to one pipe; the coprocess stops notifyutil when scutil ends, so the pipe closes, and stops both on a SIGTERM. zsh, because macOS's bash 3.2 takes no fractional read timeout. `tailscale down` removes the address from the interface, though `tailscale ip -4` still reports it, so the ifconfig test agrees with doctor's BackendState read; the reason sits here, not in the script, so a change to it does not rewrite the installed watcher.
func renderDnsmasqWatcher() -> String {
    #"""
    #!/bin/zsh -f
    # devsite's dnsmasq watcher (ADR 0003): runs dnsmasq while this machine has a Tailscale IP. `devsite init` writes this file.
    # Usage: dnsmasq-watcher.zsh <dnsmasq binary> <dnsmasq config> <socketfilterfw>
    zmodload zsh/parameter
    dnsmasq=$1 conf=$2 fw=$3
    # Seconds with no notification before the watcher acts: one change sends a burst of them. DEVSITE_WATCHER_SETTLE is for tests.
    settle=${DEVSITE_WATCHER_SETTLE:-0.5}
    child= notifier=
    trap 'stop; [[ -n $notifier ]] && kill $notifier 2>/dev/null; exit 0' TERM INT

    # Tailscale's IP is in 100.64.0.0/10; its utun interface name differs per machine.
    tailscale_up() {
      ifconfig | grep -Eq '^[[:space:]]+inet 100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.'
    }

    # zsh's job table drops dnsmasq once it exits, so a reused PID never reads as dnsmasq.
    running() { [[ -n $child && " ${(v)jobstates} " == *":$child="* ]] }

    stop() {
      running && { kill $child; wait $child }
      child=
    }

    allow_through_firewall() {
      setopt localoptions extendedglob
      local real=${dnsmasq:A} listed= line entry
      for line in "${(@f)$($fw --listapps)}"; do
        [[ $line == <->' : '* ]] || continue
        entry=${${line#*' : '}%%[[:space:]]#}
        [[ $entry == $real ]] && listed=1
        [[ $entry == */Cellar/dnsmasq/* && ! -e $entry ]] && $fw --remove $entry >/dev/null
      done
      [[ -z $listed ]] && $fw --add $real >/dev/null && print -r -- $real >> ${conf:h}/dnsmasq-firewall-added
      $fw --unblockapp $real >/dev/null
    }

    apply() {
      if tailscale_up; then
        running || { allow_through_firewall; $dnsmasq --keep-in-foreground --conf-file=$conf & child=$! }
      else
        stop
      fi
    }

    # A coprocess keeps scutil's stdin open, so it watches until the watcher stops it. DEVSITE_NOTIFYUTIL is for tests.
    coproc {
      ${DEVSITE_NOTIFYUTIL:-/usr/bin/notifyutil} -R -w ai.den.devsite.dnsmasq & n=$!
      scutil <&0 & s=$!
      trap 'kill $s $n 2>/dev/null; exit 0' TERM
      wait $s
      kill $n 2>/dev/null
    }
    notifier=$!
    print -p 'n.add State:/Network/Global/IPv4'
    print -p 'n.add State:/Network/Interface/[^/]+/IPv4 pattern'
    print -p 'n.watch'
    apply
    # A line ai.den.devsite.dnsmasq asks for a restart, after a `brew upgrade`; any other line is a network notification. The state is read after the burst ends.
    while read -p -r line; do
      restart=
      [[ $line == ai.den.devsite.dnsmasq ]] && restart=1
      while read -p -r -t $settle line; do [[ $line == ai.den.devsite.dnsmasq ]] && restart=1; done
      [[ -n $restart ]] && stop
      apply
    done
    # scutil ended with no SIGTERM: a non-zero exit makes launchd start the watcher again.
    stop
    exit 1

    """#
}

// swiftlint:enable line_length function_body_length
