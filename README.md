# intlimiter

A simple command-line tool to limit network interface bandwidth using Linux traffic control (tc).

## Features

- Limit download and upload speeds independently
- Support for both megabits (mbit) and megabytes (mbyte) per second
- Automatic network interface detection
- Easy to clear/remove limits
- Debug mode for troubleshooting

## Requirements and compatibility

intlimiter is a Bash program for Linux and is distribution-independent. It does
not use APT, DNF, Pacman, or another package manager for installation or
updates. Its shell scripts work on common Linux distributions with Bash 4 or
newer.

Normal bandwidth-limiting operations require `ip`, `tc`, `sudo`, `flock`,
`awk`, `sort`, and `grep`, plus the required kernel traffic-control modules.
Installing or updating from GitHub Releases additionally requires `curl`,
`jq`, `sha256sum`, and standard system utilities (`install`, `mktemp`, `cp`,
`mv`, and `rm`). The installer reports missing commands explicitly. Updates
require network access to GitHub; ordinary intlimiter commands do not make
network requests.

## Universal installation

Obtain the installer and its companion helper from the project repository,
then run the installer as root. For example:

```bash
git clone --depth 1 https://github.com/oluxid/intlimiter.git
cd intlimiter
sudo ./install.sh
```

The example uses `git` only to obtain the bootstrap files; it is not needed by
the installed updater.

The installer checks the latest stable GitHub Release, downloads the two
expected scripts and the release's `SHA256SUMS` manifest, verifies both
scripts before installing them, and installs them to `/usr/local/bin`. It
refuses to overwrite unrelated files. The initial repository checkout is only
needed to obtain the installer; the installed update command uses GitHub
Releases directly. Review the checkout's bootstrap scripts before running them
with `sudo`; the release checksum manifest covers release assets, not the
bootstrap source.

The Debian package remains an optional installation method. It installs the
CLI and its update helper in `/usr/bin`; it is not required for the universal
release installation or update path. If you have built the Debian package,
install it with `sudo apt install ./intlimiter_<version>_all.deb`. Running
`--update` from that package installs the verified release pair in
`/usr/local/bin` and leaves the package-owned files in `/usr/bin` untouched.

## Updating

Run an update explicitly; intlimiter does not update in the background:

```bash
intlimiter --update
```

The command checks the latest stable release and compares its version with the
installed CLI. It reports when the version is already current. When an update
is available, it asks for `sudo` permission if needed, verifies the release
assets, then replaces the CLI/helper pair. Failed or interrupted replacements
restore the prior pair. Updating does not clear or modify saved limits,
configuration, or traffic-control settings.

## Usage

```bash
# Limit download to 50 megabits per second
intlimiter --down --mbit 50

# Limit upload to 10 megabytes per second
intlimiter --up --mbyte 10

# Specify a particular interface
intlimiter --down --mbit 50 --interface eth0

# Clear all tracked limits
intlimiter --clear

# Clear only one interface
intlimiter --clear --interface eth0

# Apply multiple limits in one invocation
intlimiter --down --mbit 50 --interface eth0 --up --mbit 10 --interface eth0

# Show current limits and applied qdiscs
intlimiter --status

# Check for and install an update
intlimiter --update

# Enable debug output
intlimiter --debug --down --mbit 50
```

## Options

| Option | Description |
| --- | --- |
| `--down` | Limit download speed |
| `--up` | Limit upload speed |
| `--mbit` | Speed in megabits per second |
| `--mbyte` | Speed in megabytes per second |
| `--interface <iface>` | Network interface (default: auto-detect) |
| `--clear` | Remove speed limits |
| `--status` | Show current limits and applied qdiscs |
| `--update` | Check for and install the latest stable release |
| `--version` | Show the installed intlimiter version |
| `--debug` | Enable debug output |
| `-h, --help` | Show help message |

## Releases and integrity

Stable releases are published from `vMAJOR.MINOR.PATCH` tags. For compatibility
with the repository's existing tag convention, the workflow also accepts
uppercase-`V` tags. The GitHub Actions release job first runs the test suite,
ShellCheck, and shfmt; it requires the tag version to match the version
embedded in both scripts. Prerelease tags are not published as stable
releases.

Each release contains exactly `intlimiter`, `intlimiter-update`, and
`SHA256SUMS`. The installer and updater validate release metadata and asset
names, download assets over HTTPS from that release, and check both SHA-256
hashes before using the scripts. The manifest protects against transfer errors
and asset corruption; because the manifest and assets come from the same
GitHub release, it is not an independent publisher signature.

## Uninstalling

For the universal installation, remove the two installed executables:

```bash
sudo rm /usr/local/bin/intlimiter /usr/local/bin/intlimiter-update
```

For a Debian package installation, remove the package with:

```bash
sudo apt remove intlimiter
```

Uninstalling does not clear saved state or active traffic-control
configuration. If desired, use `intlimiter --clear` before uninstalling; its
ownership checks leave unmanaged configuration untouched.

## How it works

- Download limiting uses IFB (Intermediate Functional Block) to shape ingress traffic
- Upload limiting uses HTB (Hierarchical Token Bucket) on egress
- Requires root privileges for traffic control operations
- Upload setup requires an unused root qdisc. Download setup reuses an existing ingress or `clsact` ingress hook and adds filters at a free priority; if neither hook exists, intlimiter creates its own ingress qdisc. Existing filters and qdiscs are preserved.

## State and Concurrency

- Active limit state is stored as validated, atomic records under `/var/run/intlimiter/`
- State mutations are guarded by an advisory lock at `/var/run/intlimiter.lock`
- Download limits allocate an unused IFB device per interface
- `--clear --interface <iface>` clears one interface; `--clear` without an interface clears all tracked limits
- Both IPv4 and IPv6 traffic are redirected and shaped
- intlimiter marks its state, uses a dedicated HTB handle, and tracks download filters by parent, priority, handle, and IFB target; clear and rollback only remove resources it can positively identify
- State files created before ownership or filter-identity tracking are left untouched by `--clear`; review and remove any legacy traffic-control configuration manually

## Development

```bash
for script in intlimiter intlimiter-update install.sh tests/test-qdisc-ownership.sh tests/test-updates.sh; do bash -n "$script"; done
bash tests/test-qdisc-ownership.sh
bash tests/test-updates.sh
shellcheck intlimiter intlimiter-update install.sh tests/test-qdisc-ownership.sh tests/test-updates.sh
shfmt -d -i 4 -ci intlimiter intlimiter-update install.sh tests/test-qdisc-ownership.sh tests/test-updates.sh
```

The tests exercise traffic-control ownership and update safety with mocked
system commands and release metadata; they do not call the live GitHub API.

## Contributing

Contributions are welcome via pull request or issue.

## License

MIT
