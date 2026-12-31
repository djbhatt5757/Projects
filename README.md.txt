# DNS & IP Validator (`dns_validate.sh`)

A lightweight Bash utility for Linux servers to validate **Forward DNS (A/AAAA)**, **Reverse DNS (PTR)**, **Forward-Confirmed Reverse DNS (FCrDNS)**, and **IP allocation/WHOIS metadata** in a single pass.

## Features

- **Forward & Reverse Lookups:** Resolves IPv4 (`A`), IPv6 (`AAAA`), and `PTR` records using `dig`.
- **FCrDNS Verification:** Confirms that the hostname returned by a `PTR` lookup resolves back to the original IP address (critical for mail servers and TLS/service authentication).
- **IP Metadata Enrichment:** Pulls ASN, organization, network range, and country details via `whois` (with automatic `curl` fallback).
- **Custom DNS Server Support:** Query specific internal or public resolvers (e.g., `8.8.8.8` or internal corporate DNS) instead of relying solely on `/etc/resolv.conf`.
- **Air-Gapped & Private IP Safe:** Automatically skips external lookups for RFC1918, loopback, and link-local addresses, or when `-n` is specified.
- **Automation Ready:** Returns standard exit codes (`0`, `1`, `2`) for use in CI/CD pipelines, cron jobs, and server provisioning checks.

## Prerequisites

Ensure `dig` (and optionally `whois` and `curl`) are installed on your Linux host:

- **Debian / Ubuntu:**
  ```bash
  sudo apt-get update && sudo apt-get install -y dnsutils whois curl
  ```
- **RHEL / Rocky / AlmaLinux / CentOS:**
  ```bash
  sudo dnf install -y bind-utils whois curl
  ```

## Installation

```bash
git clone https://github.com<your-username>/<your-repo-name>.git
cd <your-repo-name>
chmod +x dns_validate.sh
```

## Usage

```bash
./dns_validate.sh [OPTIONS] [host_or_ip ...]
```

### Options

| Flag | Description |
| :--- | :--- |
| `-s <dns_server>` | Query a specific DNS server (e.g., `8.8.8.8` or `10.0.0.2`). |
| `-f <file>` | Read targets (one hostname or IP per line; `#` comments supported) from a file. |
| `-n` | Skip external `whois` and IP metadata lookups. |
| `-h` | Display the help message and exit. |

### Examples

```bash
# Validate a domain and a public IP
./dns_validate.sh example.com 8.8.8.8

# Query an internal DNS server without external WHOIS lookups
./dns_validate.sh -s 10.10.0.5 -n db01.corp.local

# Batch-validate a list of hosts from a file
./dns_validate.sh -f hosts.txt
```

## Sample Output

```text
============================================================
Target: example.com
  [PASS] Forward DNS: 93.184.216.34
  [PASS] IP 93.184.216.34 -> PTR: example.com (FCrDNS Verified)
    IP Details : Org=EDGECAST | NetName=EDGECAST-NETBLK-03 | Range=93.184.216.0/24 | Country=US
```

## Exit Codes

| Code | Meaning |
| :---: | :--- |
| `0` | All forward DNS and FCrDNS checks passed. |
| `1` | One or more targets failed forward lookup, lacked a `PTR` record, or failed FCrDNS verification. |
| `2` | Missing required CLI dependencies (`dig`, `awk`, `grep`) or invalid input arguments/file. |

## License

This project is licensed under the MIT License.
