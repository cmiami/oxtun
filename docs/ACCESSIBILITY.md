# Accessibility

## Automated audit

`UITests/AccessibilityTests.swift`, the test action of the Oxtun scheme, runs
XCTest's full accessibility audit, with no findings suppressed, on the
dashboard, the new-tunnel editor and Settings. It launches a Debug build with
`--demo` (sample tunnels), waits for live samples, audits the dashboard, opens
the editor with Command-N, audits it and cancels, closes the dashboard,
opens Settings with Command-comma and audits it. The audit samples screen
pixels, so the test needs an unlocked Mac with its windows unobscured. Each
finding is logged as one line starting with `AUDIT|`, with the element's type,
identifier, label, title, value and frame.

`--demo --managed --no-toggle` shows the read-only navigation of managed mode.

## VoiceOver order

- **Dashboard sidebar** — Group heading, each tunnel's name and status as a
  selectable row, then Add Tunnel. Its menu offers file import, paste, QR code
  scan and new.
- **Dashboard detail** — Severity if relevant, tunnel heading, status,
  connection switch, any extension notice and action, validation issue and Edit.
  For an active tunnel, Received, Sent, Last Handshake, Connected For, Download,
  Upload, peak download when present, Time window, pause or resume, then the
  chart image with its Audio Graph. Each figure is one stop. Then one stop per
  peer: its position and state, with endpoint, last handshake, received, sent
  and shortened public key as custom content. The toolbar
  contains Reconnect, Edit and More with Duplicate, Export, Diagnostics
  and Delete as policy allows.
- **Empty dashboard** — Import, drop instruction, Scan QR Code on Screen, New
  Empty Tunnel, any extension notice and inline error. A load failure gives a title, explanation
  and Try Again. A managed empty list gives the assignment message.
- **Menu bar** — Oxtun and aggregate state. The extra holds the heading,
  connection count, any extension notice, group headings, tunnel name and
  status, rates when available and switch when allowed, then import, paste,
  dashboard, settings, update actions and quit. The tunnel name opens its
  dashboard. The row's context menu includes reconnect and edit when allowed.
- **Editor** — Title, mode, Name. Keyboard focus starts on the mode picker;
  the arrow keys change modes and Tab reaches Name. The dashboard panes leave
  the accessibility tree while the sheet is open. Form continues through
  Group, Interface (private key and actions, public key and copy, addresses,
  DNS choice, then DNS servers or the DNS provider and, for a custom one, its
  address, the domains DNS is used for, MTU, port), each peer heading and remove action, peer keys, endpoint,
  routing, allowed IPs and keepalive, then Add Peer, On Demand with its
  conditional options, and Kill Switch: the block toggle, a note if an
  administrator requires it, Allow local network while it is on, a DNS note if
  one applies, then two lines of explanation. Notes are visible text, one stop each. Tokens and remove buttons precede their input. Text
  mode follows Name with the configuration text. Both modes end with issues,
  Cancel and Save.
- **Diagnostics** — Heading, address inclusion and redaction note when
  available, report, DNS test, Resolve, result, Copy Report, Save Report, Done.
- **Settings** — General and About tabs. General contains Open at login,
  any error, Show in Dock, the notification option with a button to System
  Settings when macOS has notifications off, available update options, then
  command line tool status and install or copy actions. About contains version, acknowledgements,
  GotaTun and Sparkle descriptions with source and license links, then trademark.

## Contrast

Contrast ratios of the app's colors (`Components.swift`,
`ThroughputCurve.swift`, `AccentColor.colorset` and system colors) against the
window background, #FFFFFF in light appearance and #1E1E1E in dark, with
alpha composited before linearizing sRGB:

| Foreground | Light | Ratio | Dark | Ratio |
| --- | --- | ---: | --- | ---: |
| System label, composited | #272727 | 14.94 | #DDDDDD | 12.23 |
| Secondary text and off circle | #575757 | 7.26 | #C7C7C7 | 9.85 |
| Error text and symbol | #BA1A29 | 6.43 | #FF8F8C | 7.58 |
| Healthy check | #057336 | 6.00 | #40D973 | 9.02 |
| Connecting circle and warning triangle | #AD4F05 | 5.37 | #FFA647 | 8.56 |
| Download and peak ring | #125CBD | 6.40 | #5CB5FF | 7.55 |
| Upload | #AD4C08 | 5.47 | #FFA647 | 8.56 |
| App focus outline | #246BD6 | 5.06 | #589EFF | 6.16 |
| System link | #0068DA | 5.26 | #419CFF | 5.90 |
| White on selected content | #0064E1 background | 5.37 | #0059D1 background | 6.27 |

Over the graph's 8% guide and both 10% fills, download measures 4.09 and 4.17,
upload 3.50 and 4.72, and the accent outline 3.23 and 3.40. The system
keyboard focus color alone measures 2.15 and 2.57, so plain buttons and custom
content draw an additional opaque focus outline; native controls keep AppKit's
focus ring.

## System settings

- **Increase Contrast** removes the graph fills, thickens the curves and uses
  black or white for text and status symbols.
- **Reduce Transparency** removes the fills and uses an opaque callout.
- **Reduce Motion** redraws the graph at sample boundaries without
  interpolated movement.
