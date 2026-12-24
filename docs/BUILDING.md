# Building Oxtun

How to build Oxtun from source: what to install, how to set up the project,
how to run the tests, and what an unsigned and a signed build each need.

## Prerequisites

- A Mac with Xcode and the macOS 26 SDK. The deployment target is macOS 26.0
  and the Swift language mode is 6.
- Rust through <https://rustup.rs>. `engine/rust-toolchain.toml` pins the exact
  version, 1.101.0, and both Apple targets; rustup uses that toolchain for every
  engine build, whatever the default is. If it is not installed yet, run
  `rustup toolchain install` in `engine/`. A Debug build needs only the target
  of the Mac it runs on; a Release build needs both. The build looks for
  `cargo` in `~/.cargo/bin` and then on `PATH`.
- Network access the first time: for XcodeGen, the engine's crates, and the
  Sparkle package.

## Set up

### 1. Local settings

```sh
cp Config/Local.example.xcconfig Config/Local.xcconfig
```

`Config/Local.xcconfig` is ignored by git and holds the two values that are
not tracked:

| Setting | Value | Needed for |
| --- | --- | --- |
| `DEVELOPMENT_TEAM` | The Apple Developer team identifier | Any signed build |
| `OXTUN_UPDATE_PUBLIC_KEY` | The updater's EdDSA public key (base64), as printed by Sparkle's `generate_keys` | Release builds, which stop without it. Debug builds leave the updater off. |

`Config/Base.xcconfig` includes the file if it exists, so an unsigned build
works without it.

### 2. Generate the project

```sh
Scripts/bootstrap.sh
```

Downloads the pinned XcodeGen release archive into `Tools/` (ignored by git),
checks its SHA-256 on every run, unpacks it into a temporary directory and
generates `Oxtun.xcodeproj` from `project.yml`. Run it again whenever
`project.yml` changes or source files are added or removed. The project file
is not committed.

## Make targets

| Target | Does |
| --- | --- |
| `make bootstrap` | `Scripts/bootstrap.sh` |
| `make build` | Bootstrap, then an unsigned Debug build of the `Oxtun` scheme (see [Unsigned build](#unsigned-build)). CI runs the same. |
| `make test` | Every suite in [Tests](#tests) but the C smoke test. CI runs the same. |
| `make release-unsigned` | `Scripts/release.sh --unsigned`: the release pipeline without credentials |
| `make release ARGS="..."` | `Scripts/release.sh` with those arguments |
| `make clean` | Removes `build/` (DerivedData included), `dist/`, the generated project and the engine's build output |

## What gets built

| Xcode target | Product | Notes |
| --- | --- | --- |
| `Oxtun` | `Oxtun.app` | Menu bar app. Hardened runtime, not sandboxed. Sources in `App/`. Embeds the other two and the Sparkle framework. |
| `OxtunTunnel` | `Contents/Library/SystemExtensions/<tunnel bundle id>.systemextension` | Sandboxed packet tunnel system extension. Sources in `Extension/`; links the engine. |
| `oxtun-cli` | `Contents/Helpers/oxtun` | Command-line tool. Hardened runtime, no entitlements. `CLI/main.swift` over the `OxtunCLI` package. |

The `Oxtun` scheme builds all three. Build settings live in `Config/*.xcconfig`;
`project.yml` carries only what differs per target.

Debug builds compile the active architecture only. Release builds are
universal (`ARCHS = arm64 x86_64` in `Config/Release.xcconfig`).

### The engine

A script phase on `OxtunTunnel` runs `Scripts/build-engine.sh` on every build.
It runs `cargo build --release` in `engine/` for each architecture Xcode asks
for (`--locked`, against the committed `Cargo.lock`) and merges the results with
`lipo` into `liboxtun_engine.a` in the target's build directory
(`OXTUN_ENGINE_LIB_DIR` in `project.yml`), which is different for each
configuration. A Debug build therefore never replaces the universal archive a
Release build links. The extension sees the C ABI through
`Config/Tunnel-Bridging-Header.h`.

Run by hand, `Scripts/build-engine.sh` builds `ARCHS` (default: this Mac's
architecture) into `engine/target/lib-<architectures>/`, for example
`engine/target/lib-arm64/`. The opt-in real-engine tests of the extension
(`OXTUN_REAL_ENGINE=1 swift test --package-path Extension`) link that one.

The archive ships inside the product, so it must not contain paths from the
machine that built it. `engine/.cargo/config.toml` wraps rustc and the C
compiler to remap them, and the script fails if the merged archive still
contains the home directory, `/Users/` or `/Volumes/`. If that happens, delete
`engine/target` and rebuild with `RUSTC_WRAPPER` and `CC_*` unset. Cargo reads
that configuration only when started inside `engine/`.

## Tests

| Suite | Command | Covers |
| --- | --- | --- |
| OxtunKit | `swift test --package-path Packages/OxtunKit` | Parser, validation, CIDR arithmetic, network plan, key handling, wire formats |
| CLI | `swift test --package-path CLI` | Argument parsing, commands against an in-process server, the control socket transport |
| App | `swift test --package-path App` | The managed policy reader, the update rules and address masking. `App/Package.swift` exists only for these tests; the app itself is built from `project.yml`. |
| Extension | `swift test --package-path Extension` | The tunnel logic against a fake engine. `Extension/Package.swift` exists only for these tests. |
| Engine | `cd engine && cargo test --locked` | Unit, integration and interoperability tests. Nothing needs root. |
| Engine C smoke test | `cd engine && sh tests/ffi_smoke.sh` | The archive exports exactly the functions in the header, contains no build-machine path, and works from a C program |

`make test` runs all of them but the C smoke test, which has to be run by
hand.

`engine/README.md` describes two more engine runs that are not part of
`cargo test`: a loopback throughput benchmark, and `tests/live.rs`, which runs
the engine against a real server from a configuration file you supply.

There are no tests that run the extension or the app's NetworkExtension code.

## Unsigned build

```sh
make build
```

Generates the project and builds the Debug configuration with
`CODE_SIGNING_ALLOWED=NO` into `build/DerivedData`. This is the build CI runs.
It needs no `Config/Local.xcconfig` and no Apple account. It checks that
everything compiles and links; it is not a usable product:

- nothing in it is signed or carries entitlements, which a system extension
  needs before macOS will install it;
- the command-line tool verifies the app's signature against its own team
  before it sends anything, so an unsigned tool refuses to talk to the app.

A Debug build started with `--demo` runs the app on sample data without the
extension (add `--managed` or `--no-toggle` to see managed mode). That code is
compiled into Debug builds only.

## Signed builds

There is one signer per configuration:

| Configuration | Signed by | `com.apple.developer.networking.networkextension` | Entitlements files |
| --- | --- | --- | --- |
| Debug | Xcode, automatic signing, Apple Development | `packet-tunnel-provider` | `Config/Entitlements/*.Development.entitlements` |
| Release | `Scripts/release.sh` only, Developer ID Application | `packet-tunnel-provider-systemextension` | `Config/Entitlements/*.DeveloperID.entitlements` |

Xcode never signs the Release configuration (`CODE_SIGNING_ALLOWED = NO` in
`Config/Release.xcconfig`); there are no Release signing settings or profile
names in the project.

The app also carries `com.apple.developer.system-extension.install`. The
extension is sandboxed, has the network client and server entitlements, and
belongs to the app group `<team id>.group.<app bundle id>`, under which it
publishes its Mach service. The tool is signed with no profile and no
entitlements.

### Signed Debug build

Needs `DEVELOPMENT_TEAM` in `Config/Local.xcconfig`. Press Run in Xcode, or:

```sh
Scripts/bootstrap.sh
xcodebuild -project Oxtun.xcodeproj -scheme Oxtun -configuration Debug \
    -derivedDataPath build/DerivedData -allowProvisioningUpdates build
```

The app and the extension each need a development provisioning profile whose
App ID has the Network Extensions and System Extension capabilities. With
automatic signing Xcode creates them when an account for the team is signed
in and this Mac is registered as a development device.
`-allowProvisioningUpdates` lets `xcodebuild` create profiles, and
`-allowProvisioningDeviceRegistration` lets it register the Mac.

Xcode's Profile action uses the Release configuration, so it builds the app
universal and unsigned (the linker's ad-hoc signature only), and stops unless
`OXTUN_UPDATE_PUBLIC_KEY` is set. The app runs under Instruments, but nothing
that needs a signature works: the system extension cannot be activated and the
command-line tool refuses to talk to the app.

### Release

```sh
Scripts/release.sh --notary-profile <profile> [--sparkle-account <name>]
Scripts/release.sh --no-notarize      # signs, sends nothing to Apple; build/not-notarized/
Scripts/release.sh --unsigned         # no credentials at all; build/unsigned/ (make release-unsigned)
Scripts/release.sh --bump-build       # raises the build number; builds nothing
```

The script regenerates the project and archives the Release configuration,
universal and unsigned. It then works on a copy of the app in
`build/release-work/`:

1. checks that Sparkle's framework and `sign_update` are the pinned release
   (the code directory hashes in `SPARKLE_CDHASHES` and
   `SIGN_UPDATE_CDHASHES`), then removes Sparkle's XPC services (the app is
   not sandboxed and does not use them), headers and modules;
2. checks the bundle: identifiers, the extension's location and Mach service,
   the helper, the update feed, key and signature policy, one version and
   build number in the app and the extension, every Mach-O file
   universal, no build-machine paths and no Debug-only demo mode;
3. embeds `Config/App.provisionprofile` and `Config/Tunnel.provisionprofile`
   after checking that each is a Developer ID profile of the team for the
   right identifier with the right entitlements and not expired;
4. signs inside-out with the hardened runtime and a secure timestamp (Sparkle's
   helper, its updater app, the framework, the extension, the helper, the app)
   and checks every signature, its team and the entitlements, and that the
   helper reports the app's version;
5. builds the disk image and the package and checks that each is signed by
   the team in `Config/Local.xcconfig` (Developer ID Application for the disk
   image, the leaf Developer ID Installer certificate for the package);
6. with `--notary-profile`, notarizes and staples the app before the disk
   image and package are made from it, then both of those, and asks
   Gatekeeper (`spctl`) about all three;
7. checks that the disk image and the package each hold the signed app byte
   for byte, and that the package is a distribution package without scripts
   that installs only `/Applications/<Product>.app` on both architectures;
8. with `--sparkle-account`, signs the disk image with Sparkle's `sign_update`
   and checks the signature against the app's `SUPublicEDKey`.

Only then does anything reach `dist/` (or `build/<mode>/`):

- `<Product>-<version>.dmg`, for people to download;
- `<Product>-<version>.pkg`, an installer package for MDM (see [MDM.md](MDM.md));
- `<Product>-<version>.txt`, the size and SHA-256 of both, and the disk
  image's `sparkle:edSignature` and `length` for the appcast;
- `export/<Product>.app`, the signed, stapled app both were made from;
- `<Product>.xcarchive`, with the dSYMs.

The `--no-notarize` and `--unsigned` file names carry `-not-notarized` and
`-unsigned`. `--unsigned` uses a placeholder team and update key and ad-hoc
signatures. The DMG, PKG and appcast values in `dist/` are published from the
separate website repository.

**The build number** is `CURRENT_PROJECT_VERSION` in `Config/Base.xcconfig`,
and nowhere else. `Scripts/release.sh --bump-build` raises it by one. A
release needs a clean, committed tree, so the change is committed before the
release. The updater installs only a higher build number, so every published
release needs a new `MARKETING_VERSION` and a build number above the last
published one. The command-line tool's version is
`CLI/Sources/OxtunCLI/Version.swift`; the release stops unless it equals
`MARKETING_VERSION`.

**Updating Sparkle:** change the version in `project.yml`, then the two hash
lists at the top of `Scripts/release.sh`, read with
`codesign -dvvv --arch <arch>` from the framework and `bin/sign_update` in the
new release's `Sparkle-for-Swift-Package-Manager.zip`.

#### One-time setup for signed releases

1. Rust targets for both architectures:
   `rustup target add aarch64-apple-darwin x86_64-apple-darwin`.
2. Certificates, in the login keychain of the Mac that releases: a
   **Developer ID Application** and a **Developer ID Installer** certificate
   (only the Account Holder can create them).
3. Two App IDs in Certificates, Identifiers & Profiles: the app
   (`OXTUN_APP_BUNDLE_ID` in `Config/Base.xcconfig`) with the **Network
   Extensions** and **System Extension** capabilities, and the extension
   (`<app bundle id>.tunnel`) with **Network Extensions**.
4. Two **Developer ID** provisioning profiles, one per App ID, saved as
   `Config/App.provisionprofile` and `Config/Tunnel.provisionprofile`
   (ignored by git). Both must allow `packet-tunnel-provider-systemextension`;
   the app's must also allow `com.apple.developer.system-extension.install`.
5. Notarization credentials in the keychain:
   `xcrun notarytool store-credentials <profile>`.
6. The update-signing key. After any build has fetched Sparkle, run
   `build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys --account <name>`.
   It keeps the private key in the login keychain and prints the public key.
   Export the private key (`generate_keys --account <name> -x <file>`) and keep
   that file off this Mac: without the key no installed copy accepts another
   update.
7. `Config/Local.xcconfig` (from `Config/Local.example.xcconfig`):
   `DEVELOPMENT_TEAM` and `OXTUN_UPDATE_PUBLIC_KEY`, the public key from step 6.
8. `Scripts/release.sh --no-notarize` signs everything and sends nothing to
   Apple.

#### Each release

1. Raise `MARKETING_VERSION` in `Config/Base.xcconfig` and `OxtunVersion` in
   `CLI/Sources/OxtunCLI/Version.swift` if needed, run
   `Scripts/release.sh --bump-build` if a build has been published, and
   commit.
2. `Scripts/release.sh --notary-profile <profile> --sparkle-account <name>`.
3. Publish the DMG, PKG and appcast values in `dist/` from the website
   repository.

## Continuous integration

`.github/workflows/ci.yml` runs only when started by hand (Actions › CI › Run
workflow), on a macOS runner with Xcode 27 and the Rust version pinned
in `engine/rust-toolchain.toml`. It runs `make test` and `make build`: the same
targets as a local run.
Nothing in CI is signed, notarized or published, and it has no secrets.

## Renaming the product

Change two lines at the top of `Config/Base.xcconfig`, then run
`Scripts/bootstrap.sh`:

```
OXTUN_PRODUCT_NAME = Oxtun
OXTUN_APP_BUNDLE_ID = cc.oxtun.Oxtun
```

The app name, the tool name (the product name in lower case), the tunnel
bundle identifier (`<app id>.tunnel`), the app group, the Mach service name,
the Info.plist strings and the release script's file names all derive from
them. The App IDs and provisioning profiles have to be made again for the new
identifiers.

Swift code cannot read build settings, so these constants have to be changed
by hand to agree:

| Constant | File |
| --- | --- |
| `OxtunProduct` (app and command names), `OxtunIdentifiers` (bundle identifiers, Keychain service) | `Packages/OxtunKit/Sources/OxtunKit/Contract.swift` |
| Log subsystem | `Extension/Log.swift` |
| The app's name in the "configuration is not on this Mac" message | `Extension/TunnelError.swift` |
| Dispatch queue labels | `Extension/EngineBridge.swift`, `Extension/EndpointResolver.swift` |
| Preferences suite of the Debug demo mode | `App/AppModel.swift` |
| Update feed URL (`SUFeedURL`) | `Config/App-Info.plist` |

Target, scheme, module and project file names are internal and can stay.

Then run `Scripts/make-mdm-example.sh` to regenerate the example
configuration profile, and update the identifiers table in `docs/MDM.md`.
