# Oxtun

A native macOS client for WireGuard tunnels.

![The Oxtun dashboard](docs/screenshots/dashboard-dark.png)

- **Menu bar app and dashboard.** Connect and disconnect from the menu bar. The dashboard shows each tunnel's state, last handshake, data received and sent, a live throughput graph, and each peer's endpoint, last handshake, traffic and state.
- **Health from handshakes.** A tunnel is shown as connected while its peers answer, and as stale when a peer that should be answering has not completed a handshake for 180 seconds.
- **Recovery.** After sleep, a network change or a server address change, the tunnel opens a new socket, resolves the server's name again outside the tunnel, and handshakes again.
- **Notifications.** When a tunnel fails, when its server stops answering and when it recovers. They carry the tunnel's name and nothing from its configuration, and can be turned off in Settings.
- **Rust engine.** Packets are handled by [GotaTun](https://github.com/mullvad/gotatun), a Rust implementation of the WireGuard protocol, linked into the tunnel extension. Packets never pass through Swift.
- **Configuration.** Import, drop or paste wg-quick `.conf` files or pictures of their QR codes, scan a QR code in a window or on a display, or write one in the editor. Configurations are stored in the Keychain. Connect on demand on Wi-Fi, optionally on Ethernet, on all Wi-Fi networks except those you list or only on those.
- **Kill switch.** Per tunnel, off by default: block connections outside the tunnel while it is on, with or without access to the local network. For a tunnel with listed subnets, those subnets are never reached outside it.
- **Encrypted DNS and split DNS.** Choose Cloudflare, Quad9, Google or your own DNS over HTTPS or DNS over TLS server for a tunnel, with no fallback to plain DNS. Limit a tunnel's DNS to the domains you list.
- **Managed deployment.** One MDM configuration profile installs the tunnels, approves the system extension and sets what people may do. See [docs/MDM.md](docs/MDM.md).
- **Command line and Shortcuts.** The `oxtun` command and four Shortcuts actions: Connect Tunnel, Disconnect Tunnel, Toggle Tunnel and Get Tunnel Status.
- **Focus.** A Focus filter connects or disconnects a tunnel you choose when a Focus turns on.
- **Updates.** Signed updates from oxtun.com through [Sparkle](https://sparkle-project.org).
- **Accessibility.** VoiceOver labels, values and announcements, full keyboard operation, and text contrast of at least 4.5:1. See [docs/ACCESSIBILITY.md](docs/ACCESSIBILITY.md).
- **Languages.** English, Simplified Chinese, Spanish, French, German, Japanese, Brazilian Portuguese, Russian and Korean. Translations are machine-generated.

## Requirements

macOS 26 or later, on Apple silicon or Intel.

## Install

Download the disk image or the installer package from [oxtun.com](https://oxtun.com) or from [GitHub Releases](https://github.com/cmiami/oxtun/releases). Both are signed with a Developer ID and notarized by Apple.

1. Move Oxtun to Applications and open it.
2. Allow the network extension when macOS asks: System Settings › General › Login Items & Extensions › Network Extensions.
3. Import a tunnel configuration.

The installer package is for administrators; see [docs/MDM.md](docs/MDM.md).

## Command line

The app includes the `oxtun` tool. Settings › General installs it in `/usr/local/bin`.

```
$ oxtun import office.conf
Imported office
$ oxtun up office --wait
office is up: a peer completed a handshake
$ oxtun list
NAME    STATE         HEALTH   ADDRESSES      RX      TX        LAST HANDSHAKE
office  connected     healthy  10.0.0.2/32    1.2 MB  184.0 KB  4 seconds ago
```

| Command | |
| --- | --- |
| `list`, `status [name]` | Show tunnels |
| `up <name>`, `down <name>`, `reconnect <name>` | Connect, disconnect, reconnect |
| `import <file.conf>`, `import --qr <image>`, `remove <name>` | Add or delete a tunnel |
| `check <file.conf>` | Validate a configuration |
| `genkey`, `pubkey` | Generate a private key, derive its public key |
| `diagnostics <name>` | Print diagnostics with keys removed |
| `completions <zsh\|bash\|fish>` | Print a shell completion script |

Every command accepts `--json`. `oxtun help <command>` describes each one.

## Build

```
make bootstrap
make build
make test
```

Requirements, signing and release packaging are in [docs/BUILDING.md](docs/BUILDING.md). How the app, the extension, the engine and the command-line tool fit together is in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## License

MIT. See [LICENSE](LICENSE). Third-party components and their licenses are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

"WireGuard" and the "WireGuard" logo are registered trademarks of Jason A. Donenfeld. Oxtun is not affiliated with or endorsed by the WireGuard project or by Mullvad VPN AB.
