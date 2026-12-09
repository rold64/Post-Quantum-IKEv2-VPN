# Post-Quantum IKEv2 VPN

**An interactive installer and management tool for a certificate-authenticated
strongSwan VPN.**

The server and generated client profiles require a hybrid key exchange
combining classical ECP-384 with post-quantum ML-KEM-768. There is no
classical-only fallback. The installer configures full-tunnel IPv4 and adds
IPv6 when the server verifies end-to-end IPv6 connectivity; otherwise it
automatically uses IPv4-only VPN profiles.

## Contents

- [Prepare the server](#prepare-the-server)
- [Install](#install)
- [Requirements](#requirements)
- [Security model](#security-model)
- [Platform support](#platform-support)
- [Use the management menus](#use-the-management-menus)
- [Client profiles](#client-profiles)
- [Manage clients](#manage-clients)
- [Manage the server](#manage-the-server)
- [Verify the post-quantum exchange](#verify-the-post-quantum-exchange)
- [Troubleshooting](#troubleshooting)
- [Project files](#project-files)

## Prepare the server

1. Assign a fully qualified domain name to the server and create its IPv4 DNS
   record.
2. Ensure the server has working IPv4 connectivity. IPv6 is optional; without
   working IPv6 connectivity, the VPN is configured in IPv4-only mode.
3. Allow the VPN protocols listed above in the provider firewall.
4. Transfer or clone this project onto the server. For example:

   ```bash
   git clone https://github.com/rold64/post-quantum-ikev2-vpn.git
   cd post-quantum-ikev2-vpn
   ```

The setup process verifies the domain as soon as it is entered. If it does not
resolve to IPv4, choose to wait 60 seconds and retry, retry immediately, or quit
the setup.

## Install

From the project directory on the server, start the installer in an interactive
root shell:

```bash
sudo bash pq-ikev2-vpn.sh
```

The installer is interactive; keep the terminal session open until it finishes.
It checks the VPN domain's IPv4 DNS record, asks which DNS resolvers VPN clients
should use, and detects whether the server can reach IPv6 destinations. If
IPv6 is unavailable, setup continues in IPv4-only mode.

Each interactive installer run as root writes a log to
`/var/log/pq-ikev2/installer-<timestamp>-<pid>.log`. The log contains
timestamped installation-stage and failure markers, plus captured installer
and child-process output, including warnings and errors. If a run fails, the
installer prints the log's exact path. The log directory is accessible only to
root, and log files use mode `0600`; keep them private when sharing diagnostic
information.

During first-time setup, the script:

1. Prompts for the VPN domain and verifies IPv4 DNS resolution.
2. Prompts you to choose client DNS resolvers:
   - Cloudflare
   - Quad9
   - AdGuard DNS
   - Google Public DNS
   - OpenDNS
   - CleanBrowsing Security Filter
   - Cloudflare + Quad9
   - Custom IPv4/IPv6 resolver addresses
3. Refreshes APT package lists, upgrades installed packages with
   `apt-get upgrade -y`, and installs build and firewall dependencies.
4. Builds StrongSwan with OpenSSL and ML-KEM support, resolving the systemd
   unit-install directory from `pkg-config` or standard Debian/Ubuntu paths. It
   also limits IPv4 IKE fragments to 576-byte IP datagrams for compatibility
   with mobile/NAT paths during the larger post-quantum key exchange.
5. Creates the CA, server certificate, separate IPv4 and IPv6 VPN pools when
   IPv6 is enabled, and strict hybrid proposals.
6. Assigns the VPN server address and configures IPv4 forwarding, NAT, and host
   firewall rules. It adds IPv6 forwarding and NAT only if IPv6 connectivity is
   available.
7. Creates the initial `default` client and its iOS, macOS, Android, and
   Linux profiles.

Before installing dependencies or changing server configuration, first-time
setup creates a root-only recovery marker at
`/var/lib/pq-ikev2/install-in-progress`. If setup fails or is interrupted,
cleanup stops/disables the services started by the attempt, removes its known
VPN configuration and profiles, removes StrongSwan files installed by that
attempt, and deletes firewall rules added during that run. Before installing
StrongSwan files, setup refuses to overwrite a file already present at a
destination. This is intentionally best-effort cleanup, not a full system
restore: `apt` packages and runtime kernel forwarding settings are not reset,
and empty directories may be left behind.

Before committing a first-time installation, the installer must save its
firewall rules with `netfilter-persistent`. If saving fails, setup aborts and
rolls back the attempt. Cleanup also saves the restored firewall state; if
cleanup or that save fails, the recovery record remains for the next run.

After a forced interruption or incomplete cleanup, run the installer again
and confirm the cleanup prompt. Cleanup exits when done; rerun setup to start
fresh. If cleanup reports an error, leave the recovery directory in place and
resolve the reported problem before retrying. Journals created by older
installer versions are preserved and must be handled with the version that
created them.

To avoid taking over unrelated configuration, fresh setup also stops if it
finds existing VPN credentials/configuration, the configured server address
already assigned to an interface, or matching VPN firewall policies. Review
and reconcile those items before retrying.

Fresh installs currently pin strongSwan 6.2.0 via `STRONGSWAN_VER` near the top
of `pq-ikev2-vpn.sh`. This release uses a scheduler callback signature
compatible with GCC 15 on Ubuntu 26.04. The separate **Upgrade Server** action
downloads the latest stable strongSwan source archive and upgrades system
packages. On an existing server, the current installer’s **Upgrade Server**
action also applies the IPv4 IKE fragmentation setting used for the
post-quantum exchange.

## Requirements

- A fresh Debian or Ubuntu server with systemd and root access.
- The installer refreshes APT package lists and upgrades installed packages
  during first-time setup. If `flock` or `sysctl` is missing at startup, it also
  updates and upgrades packages before installing `util-linux` or `procps`.
- An interactive terminal; the installer is not designed for unattended use.
- Internet access from the server to install build dependencies and download
  the StrongSwan source archive.
- A fully qualified VPN domain name with an IPv4 DNS record pointing to the
  server. The installer checks resolution and offers retry/wait options if DNS
  has not propagated yet.
- IPv6 connectivity is optional. The installer checks for an IPv6 route and
  tests a TCP connection to Cloudflare's public resolver on port 443; if either
  check fails, setup continues in IPv4-only mode. If the selected DNS servers
  contain no IPv4 resolver, setup asks for an IPv4 DNS address.
- Permission to open the VPN protocols in both the host firewall and any
  provider/cloud firewall.

Allow inbound:

- UDP `500` (IKE)
- UDP `4500` (IKE NAT traversal)
- IP protocol `50` (ESP)

The installer configures host firewall rules, forwarding, and IPv4
masquerading. IPv6 forwarding and masquerading are configured only when the
server passes the IPv6 connectivity check. Provider firewalls or security
groups must also allow the traffic. Keep SSH access available while changing
firewall or server settings.

The default IPv4 VPN subnet is `172.22.16.0/20`. The server address
`172.22.16.1` is assigned to loopback as a `/32`, is reachable by VPN clients,
and is kept out of the client pool. Clients receive addresses from
`172.22.16.2` through `172.22.31.254` (up to 4,093 IPv4 clients). The server
address is restored at boot by the `pq-vpn-server-ip` systemd service. The
default IPv6 client pool, when IPv6 connectivity is available, is
`fd10:10:10::/64`.

Check that these ranges do not overlap with networks already used by the server
or expected client networks. If you customize the IPv4 network, keep
`VPN_SERVER_IP`, `VPN_SUBNET`, and `VPN_CLIENT_POOL` near the top of the
installer consistent; also change `VPN_IPV6_SUBNET` if needed.

## Security model

The server requires these proposals:

```text
IKE: aes256gcm16-prfsha384-ecp384-ke1_mlkem768
ESP: aes256gcm16-ecp384-ke1_mlkem768
```

These are hybrid proposals: they combine ECP-384 with ML-KEM-768. Both sides
must support the required exchange. The project intentionally does not add a
classical-only fallback to make an incompatible client connect.

Client authentication uses certificates issued by the server's private CA.
The Apple profile explicitly selects `ECDSA384` to match its P-384 client
identity certificate; Apple's profile default is RSA when `CertificateType`
is omitted.
Client revocation updates the certificate revocation list (CRL), removes the
client's stored credentials and generated profiles, and terminates its active
VPN session.

**Treat every generated profile as a client credential.** Both Apple
`.mobileconfig` files contain a P-384 PKCS#12 identity protected with a
random password that is embedded in the profile. Android `.sswan`, Linux
setup packages, and the Windows `.ps1` setup script contain an empty-password
PKCS#12 identity, matching the packaging approach used by
`hwdsl2/setup-ipsec-vpn`; Android may ask for a password, in which case leave
it blank. No separate password file is created.
The empty-password packages and password-bearing Apple profiles expose the
client private key to anyone who obtains them. Transfer them only over a
trusted channel, store them securely, and do not commit them to a public
repository. Revoke a client certificate if its package is lost or exposed.

## Platform support

| Component | Support |
| --- | --- |
| VPN server | Debian or Ubuntu with systemd and `apt-get` |
| iOS/iPadOS clients | Generated `<client>-ios.mobileconfig` with Connect On Demand and IPv4 settings, plus IPv6 when enabled on the server |
| macOS clients | Separate `<client>-mac.mobileconfig` containing the encrypted identity and its matching password |
| Android clients | Generated `.sswan`; requires the strongSwan VPN Client app 2.6.1 or later for ML-KEM support |
| Linux clients | Generated Bash setup script for Debian/Ubuntu with systemd |
| Windows clients | A generated PowerShell setup script configures the native IKEv2 client, but Windows does not currently support this project's required ML-KEM hybrid exchange, so it cannot connect |
| Other server/client distributions | Not currently supported or tested |

The Linux setup script configures full-tunnel IPv4 and, when supported by the
server, IPv6 selectors and uses VPN DNS settings. During setup, it offers
optional automatic connection startup and an optional client-side nftables
kill switch; both default to off. With automatic startup enabled, systemd
connects after the network is online and retries failed initial connections.
Automatic startup alone does not prevent traffic from using the ordinary
network while disconnected. With the kill
switch enabled, outbound traffic is blocked unless it is loopback, required
network-control traffic, VPN transport to the server, or covered by an active
outbound IPsec policy. Forwarded traffic is blocked unless covered by the
active IPsec policy. The kill switch remains enabled while the tunnel is down,
so choose automatic startup too if you want to avoid manually reconnecting
after reboot.

When enabled, the kill switch resolves and pins the VPN endpoint's first IPv4
address during setup while retaining the configured domain for certificate
identity verification. If the server's IP address changes, update the
installed Linux client's endpoint and kill-switch rules if enabled; otherwise
it will be unable to reconnect. These client-side options are available only
on Debian/Ubuntu with systemd. The kill switch affects outbound traffic from
the Linux client and does not protect it from a compromised VPN server.

In IPv4-only fallback mode, all generated VPN profiles use IPv4 endpoints and
selectors and receive only IPv4 DNS resolvers. IPv6 traffic is not carried by
the VPN and may use a client's ordinary network unless the client blocks it.
The Linux kill switch blocks non-VPN IPv6 traffic when enabled. Because the
fallback profiles use the server's first resolved IPv4 address, update the
saved profiles if the server's IPv4 address changes.

## Use the management menus

The initial install creates a `default` client and prints the paths to its
Apple, Android, and Linux profiles. To manage the server later, run the same
installer again:

```bash
cd post-quantum-ikev2-vpn
sudo bash pq-ikev2-vpn.sh
```

For a complete installation, the main menu offers:

1. **Manage Clients** — add or revoke clients, list clients and active
   connections, or retrieve profiles.
2. **Manage Server** — upgrade/restart StrongSwan, reload configuration, inspect
   connections and statistics, follow logs, or change firewall policies.
3. **Exit** — leave without making a menu selection.

The installer refreshes the installed `pq-vpn-client` helper from the script
before opening the menus. The helper can also be run directly; see
[Manage clients](#manage-clients).

## Client profiles

All generated client files are stored on the server in:

```text
/root/ikev2-client-profiles/
└── <client>/
    ├── <client>-android.sswan
    ├── <client>-ios.mobileconfig
    ├── <client>-linux.sh
    ├── <client>-mac.mobileconfig
    └── <client>-windows.ps1
```

Each client has a separate directory. Fresh installations name the initial
client `default`; added clients get their chosen client name.
On an existing installation, the client manager automatically moves the
previous `/root/vpn-profiles/` directory to the new location the first time it
runs. If both locations already exist, it stops rather than overwrite either
set of credentials; merge or move the files manually before retrying.

| Client | File | Import/use |
| --- | --- | --- |
| iOS/iPadOS | `<client>/<client>-ios.mobileconfig` | Open/import the profile on the device and follow the OS prompts. Connect On Demand is enabled with a catch-all Connect rule. |
| macOS | `<client>/<client>-mac.mobileconfig` | Open/import the separate macOS profile and follow the OS prompts. The profile includes the matching PKCS#12 password. |
| Android | `<client>/<client>-android.sswan` | Import into the strongSwan VPN Client app, version 2.6.1 or later for ML-KEM. If prompted for a PKCS#12 password, leave it blank. |
| Linux | `<client>/<client>-linux.sh` | Copy to a Debian/Ubuntu client and run as root. The setup script extracts the empty-password identity without prompting for a password. |
| Windows | `<client>/<client>-windows.ps1` | Imports the client and CA certificates and creates a native IKEv2 connection. Windows' built-in IKEv2 client does not currently support the required ML-KEM hybrid exchange, so this profile cannot connect to this server. The server remains PQ-only; no classical fallback is configured. |

The setup script generated for Linux builds the latest stable StrongSwan source
with ML-KEM and the `resolve` plugin, installs the client certificate, and
configures full IPv4 tunnel selectors plus IPv6 selectors when enabled on the
server. It requires an interactive terminal and a working `apt-get`/systemd
environment. It asks whether to enable automatic connection at boot and
whether to install the nftables kill switch; both choices default to no. If
both are off, the script initiates the connection once, as before.

If automatic startup is off, after a reboot initiate the connection manually
with `sudo swanctl --initiate --ike pq-vpn-CLIENT_NAME --child net`, replacing
`CLIENT_NAME` with the profile's client name. If the kill switch is enabled
without automatic startup, ordinary outbound traffic remains blocked until you
connect manually. The setup script prints the exact systemd unit names and
commands for disabling either option.

### Get profiles from the server

In **Manage Clients**, choose **Get client profiles** and enter the client
name. The manager prepares any missing profile types and prints one `scp`
command containing the iOS, macOS, Android, Linux, and Windows files. It uses
the first IPv4 address returned when resolving the configured VPN domain. With
split-horizon DNS or multiple A records, verify that this is the address
reachable by your local computer. Run the printed command from your local
computer, not from the VPN server. The command creates `~/Desktop/<client>/`
and places all five files there.

The generated command assumes root SSH access to the server and saves the files
to the client-specific folder under `~/Desktop/`. If root SSH is disabled, use
an authorized SSH account and adjust the source path/permissions as appropriate.

To copy profiles manually, replace the server address and client name:

```bash
mkdir -p ~/Desktop/CLIENT
scp root@SERVER_IPV4:/root/ikev2-client-profiles/CLIENT/CLIENT-ios.mobileconfig ~/Desktop/CLIENT/
scp root@SERVER_IPV4:/root/ikev2-client-profiles/CLIENT/CLIENT-mac.mobileconfig ~/Desktop/CLIENT/
```

## Manage clients

From the main menu, choose **Manage Clients**. For quick or automated
operations, use the installed `pq-vpn-client` command directly:

```bash
sudo pq-vpn-client add CLIENT_NAME
sudo pq-vpn-client revoke CLIENT_NAME
sudo pq-vpn-client list
sudo pq-vpn-client profiles CLIENT_NAME
```

Replace `CLIENT_NAME` with the device's client identifier.

Client names must be 1–64 characters, start with a letter or digit, and contain
only letters, digits, hyphens, or underscores. For example, to add a phone and
then prepare its profiles:

```bash
sudo pq-vpn-client add phone
sudo pq-vpn-client profiles phone
```

| Action | Result |
| --- | --- |
| Add client | Creates a certificate, a client-specific profile directory, an empty-password PKCS#12 identity for Android/Linux, and password-protected Apple profiles with their passwords embedded. |
| Revoke client | Updates the CRL, removes the stored client key and generated profile files, reloads credentials, and terminates the active session. |
| List clients | Lists provisioned clients and active StrongSwan security associations. |
| Get client profiles | Generates any missing profile types and prints an `scp` command for the client's files. |

Keep a secure backup of the server CA and configuration. Losing the CA private
key prevents the server from issuing additional client certificates.

On a complete installation, the setup script refreshes `pq-vpn-client` from
the local project before showing the menus. If it finds only a partial
installation, it refuses to overwrite credentials. Partial installations
without a recognized recovery marker still need manual inspection; the script
will not guess which files or settings are safe to remove.

## Manage the server

From the main menu, choose **Manage Server**:

- **Upgrade Server**: runs `apt-get full-upgrade`, builds and installs the latest
  stable StrongSwan source, preserves `/etc/swanctl`, restarts StrongSwan, and
  reloads the configuration. The upgrade may interrupt VPN sessions and may
  require a system reboot.
- **Restart StrongSwan**: prompts for confirmation because active sessions may
  be interrupted.
- **Reload VPN Configuration**: runs `swanctl --load-all`.
- **Verify PQ Key Exchange**: lists active security associations.
- **Show StrongSwan Stats**: displays StrongSwan statistics and loaded algorithm
  information.
- **Follow StrongSwan Logs**: follows the service journal; press Ctrl-C to
  return to the menu.
- **Toggle all-port VPN client access to server**: defaults to disabled. When
  enabled, authenticated VPN traffic from clients can reach all server ports
  at `172.22.16.1`; enable it only if clients need server-hosted services, and
  restrict exposed services with the host firewall. By default, an explicit
  IPsec-scoped firewall rule blocks client traffic to this address, even if the
  host's general input policy accepts traffic. The chosen state is saved across
  reboots. On existing installations, the old unrestricted rule is removed the
  first time this script is run after upgrading.
- **Toggle client-to-client isolation**: defaults to blocked for all address
  families enabled on the server. The firewall blocks forwarding between VPN
  client addresses while continuing to allow client traffic to the internet.
  Use this option only if clients need to communicate with one another through
  the VPN server.
- **Toggle new server-to-client connections**: defaults to blocked for all
  enabled address families, both for server-originated traffic and traffic
  forwarded from other server-side networks. Replies to connections initiated
  by a VPN client remain allowed. Use this option only when clients need to
  accept new connections from the server or its other networks.

These firewall defaults reduce unsolicited reachability; they do not protect
clients from a compromised server administrator. The VPN server terminates the
tunnels and a root-compromised server can change its firewall or send traffic
to connected clients. Keep the server trusted and patched, and use client-side
firewall rules for protection that must remain effective if the server is
compromised.

## Verify the post-quantum exchange

On the server, connect a client and run:

```bash
sudo swanctl --list-sas
```

Confirm the active IKE and ESP associations use the expected `ECP_384` and
`ML_KEM_768` components. If no client is connected, there may be no active
association to inspect.

To inspect loaded plugins/algorithms and service logs:

```bash
sudo swanctl --stats
sudo journalctl -u strongswan -f
```

The `--list-sas` output is the check for the negotiated connection; a successful
build alone does not prove that a live client negotiated the required hybrid
exchange.

## Troubleshooting

### The installer says the VPN domain does not resolve

Check that the domain has an IPv4 DNS record pointing to the server. Choose
**Wait 60 seconds** to allow propagation and retry, or quit and correct the DNS
record before continuing.

### The installer selected IPv4-only mode

The installer falls back to IPv4-only mode if there is no route to its IPv6
probe address or if it cannot establish a TCP connection to Cloudflare's public
resolver over IPv6 port 443. Check the server's IPv6 route and outbound
firewall/provider rules if you expected dual-stack operation. In IPv4-only mode,
client IPv6 traffic is not tunneled and may use the client's ordinary network
unless the client blocks it.

### A client cannot connect

1. Confirm UDP 500/4500 and ESP protocol 50 are allowed by both the provider
   firewall and host firewall.
2. Check that the client platform/app supports ML-KEM.
3. Run `sudo swanctl --list-sas` and `sudo swanctl --stats` on the server.
4. Follow logs with `sudo journalctl -u strongswan -f`.
5. Confirm the VPN domain still resolves to the server.

Do not resolve incompatibility by adding a classical-only proposal; use a
client that supports the required hybrid exchange.

## Project files

- `pq-ikev2-vpn.sh` — interactive server installer and existing-installation
  management menus.
- `README.md` — project documentation.
