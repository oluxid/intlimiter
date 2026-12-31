# intlimiter

A simple command-line tool to limit network interface bandwidth using Linux traffic control (tc).

## Features

- Limit download and upload speeds independently
- Support for both megabits (mbit) and megabytes (mbyte) per second
- Automatic network interface detection
- Easy to clear/remove limits
- Debug mode for troubleshooting

## Requirements

- Linux with `tc` (traffic control) and `ip` commands
- `sudo`, `flock`, `awk`, and `grep`
- Root privileges for traffic control operations

## Installation

```bash
sudo cp intlimiter /usr/local/bin/
sudo chmod +x /usr/local/bin/intlimiter
```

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
| `--debug` | Enable debug output |
| `-h, --help` | Show help message |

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
bash -n intlimiter
bash tests/test-qdisc-ownership.sh
```

These validate script syntax and exercise qdisc ownership, conflict handling, rollback, and cleanup with mocked system commands.

## Contributing

Contributions are welcome via pull request or issue.

## License

MIT
