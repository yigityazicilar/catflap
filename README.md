# Catflap

Catflap is currently a Swift package skeleton, **not a usable transfer app**.
The only implemented command is `catflap version`, which queries the loaded
tailcat C ABI. Tests are package-loading placeholders, not feature tests.

The intended platforms are macOS 26 or later on Apple silicon and Linux on
Wayland (KDE and GNOME). Pairing, transfers, history, clipboard capture, desktop
panels, and installation packages are not implemented yet.

## Install

Linux package recipes target Arch, Ubuntu 26.04 LTS, Debian 13 and Fedora 45.
They are built and install-tested in separate containers; no Swift toolchain is
needed on the target. Packages are CI artifacts, not published releases or an
AUR listing. Ubuntu 24.04 is not packaged because its repositories lack
GTK 4's gtk4-layer-shell; use the source installer after supplying that dependency.
See [installation](docs/install.md) for package commands, source installation,
removal and desktop support.

## Build

Requires Swift 6.2 or later, Go 1.27.2 or later, Git, a C compiler, and the
system SQLite development headers. Linux additionally needs GTK4, libadwaita,
gtk4-layer-shell, Wayland client headers and pkg-config. See
[toolchains](docs/toolchains.md) for versions and CI details.

```sh
scripts/build-libtailcat.sh
swift build
swift run catflap version
swift test
```

The first command downloads and builds tailcat from the pinned commit
`e00cdde6ff787f801361ff85ed085775c775d4c5`. Network access is required for
that source and for Go and Swift dependencies. Repeated builds reuse the native
library when its build fingerprint is unchanged. No library-path environment
variable is needed when running in this checkout.

## Relay independence

The development CLI supports self-hosting, [moving existing pairs without re-pairing](docs/relay-migration.md), and [first-time pairing on a registered-key relay](docs/managed-pairing.md). See the [relay roadmap and offline recovery procedure](docs/decisions/relay-independence.md) for the remaining release checks. No paid service is live.

## License

Catflap is [BSD-3-Clause](LICENSE). The copied tailcat header retains its upstream
notice; its license is in [vendor/tailcat/LICENSE](vendor/tailcat/LICENSE).
Dependencies retain their own licenses.
