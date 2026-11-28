# Tor Middle Relay

The installer configures a non-exit Tor relay on a fresh Debian 12+ or Ubuntu 22.04+ server (amd64 or arm64). This is an opt-in network service, not a privacy shield for the host. A relay's public IP and contact information are visible; review your hosting provider's policy and the Tor Project's current relay requirements before installing. A full install has not been run on a fresh server in this build.

## Install

Run `sudo bash installers/tor-middle-relay.sh install`, then review the warning and type the exact confirmation phrase. The default nickname is `LocalSrvToolkit`, TCP ORPort is `443`, average rate is `5 MB/s`, burst is `10 MB`, and the monthly limit is `100 GB` per direction. The installer asks for a public contact email; that email is published by Tor. Choose a reachable port and values your provider permits. Flags can set `--nickname`, `--contact`, `--port`, `--rate-mb`, `--burst-mb`, and `--monthly-gb` before starting.

It uses the official Tor Project Debian repository and signed package sources, verifies the Tor configuration, and offers UFW opening only when explicitly requested with `--open-ufw` and confirmed interactively. The relay config explicitly sets `ExitRelay 0`, `ExitPolicy reject *:*`, and `SocksPort 0`; it does not create an onion service. It sets unattended security updates for Tor packages. Only the inbound TCP ORPort rule is added, and only with consent.

To inspect the proposed relay-only configuration without installing anything, run `bash installers/tor-middle-relay.sh render-config --nickname Example --contact relay@example.invalid --port 443 --rate-mb 5 --burst-mb 10 --monthly-gb 100`.

## Status and removal

- `sudo bash installers/tor-middle-relay.sh status` checks the service, Tor's effective exit/SOCKS policy, and the configured listening port. Reachability from outside the network cannot be proven by a local status check.
- `sudo bash installers/tor-middle-relay.sh uninstall` restores the original Tor config only if it is unchanged since installation, removes this installer's exact update-policy/repository files and UFW rule (if it added one), and preserves Tor packages and relay identity files. If the config changed, it stops rather than overwriting it.

The installer is free and has no payment or license check. Do not enable it on a host whose provider or network policy prohibits public Tor relays.
