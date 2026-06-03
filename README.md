# check-mtik-opt82-dupe

Detect duplicate DHCP Option 82 `active-agent-circuit-id` (Agent Circuit ID) values across leases on MikroTik RouterOS v7+ using the REST API.

This repository provides two related tools:

- `check-mtik-opt82-dupe.sh` — general-purpose CLI tool. Produces a clean, aligned human-readable report (or JSON). Supports `--sample` for offline testing and air-gapped workflows (you can capture real lease data with curl on a jump host and feed it back).

- `nag-check-mtik-opt82-dupe.sh` — Nagios/Icinga plugin. Follows the standard plugin contract: exits 0 (OK), 2 (CRITICAL), or 3 (UNKNOWN). Emits `summary | perfdata` on the first line and compact detail lines for the long plugin output.

Both tools query the MikroTik REST API (`/rest/ip/dhcp-server/lease`), decode the hex `active-agent-circuit-id`, group by the interpreted circuit string, and flag duplicates (the usual symptom of misconfigured DHCP relays, port option-82 insertion errors, or stacked-switch loops).

**Tested on RouterOS v7.23+** (depends on the `active-*` lease field names introduced around that release).

## Why this exists

Duplicate circuit-ids usually indicate a misconfigured DHCP relay / switch (wrong option-82 insertion on multiple ports, or a loop, or duplicate config on stacked switches). This tool makes the problem visible quickly without logging into the router or running complex `/ip dhcp-server lease print detail` + manual eyeballing.

## Requirements (client side)

- bash
- curl
- jq (1.6+)
- mktemp + standard GNU text tools (grep, cut, tr, sed)

## Router prerequisites (one-time)

Enable the REST interface (example for https + self-signed):

```routeros
/ip service set www-ssl disabled=no certificate=your-https-cert
```

Create a dedicated read-only API user (recommended):

```routeros
/user group add name=rest-ro policy=read,rest-api,!write,!sensitive,!ftp,!policy,!dude
/user add name=ro-dhcp-audit group=rest-ro password="a-long-random-password-here" \
      comment="RO REST user for duplicate option82 checker (air-gap tool)"
```

## Credential file

Create a file named `api.creds` in the same directory as the script (chmod 600), or use one of the other mechanisms below.

```bash
cat > api.creds <<'EOC'
# MikroTik RO API credentials - used by check-mtik-opt82-dupe.sh
MIKROTIK_USER=ro-dhcp-audit
MIKROTIK_API_KEY=a-long-random-password-here
EOC
chmod 600 api.creds
```

Search order (first readable file wins):

- `$MIKROTIK_CREDS_FILE` (env)
- `<directory containing the script>/api.creds`

You can also pass `--creds /path/to/file` (to use a file outside the script directory) or set the two `MIKROTIK_*` variables directly in the environment.

## Usage

```bash
# Basic (https + self-signed cert is the common case)
./check-mtik-opt82-dupe.sh router1.example.net -k

# Explicit creds file + JSON output (for monitoring / parsing)
./check-mtik-opt82-dupe.sh -H 10.0.0.1 -c /secure/creds/ro.creds -k --json

# Quick logic test with built-in sample data (no network, no creds)
./check-mtik-opt82-dupe.sh --sample
./check-mtik-opt82-dupe.sh --sample --json
```

## Nagios check output (the primary use of nag-check-mtik-opt82-dupe.sh)

```
OK: No duplicate Circuit IDs found | dup_circuit_ids=0 dup_leases=0
```

```
CRITICAL - 2 Circuit IDs have 5 duplicate leases | dup_circuit_ids=2 dup_leases=5
P.....: 2 duplicates
site01: 3 duplicates
```

The first line is the Nagios service output (summary + perfdata). Subsequent lines are long plugin output (details) visible in the Nagios "more information" / service details view.

The check always exits 0 (OK) or 2 (CRITICAL) on successful query, or 3 (UNKNOWN) on errors. No WARNING state is used.

Use the general tool (`check-mtik-opt82-dupe.sh`) when you want the pretty aligned report for interactive troubleshooting.

## How the hex → string conversion works

Since RouterOS v7.23, MikroTik returns `active-agent-circuit-id` as a hex string (the property name for the Option 82 Agent Circuit ID; see release notes about the format change to prefix "active-"). Earlier versions used the unprefixed `agent-circuit-id` field and are not supported.

The script normalizes separators, interprets every two hex characters as a byte, and emits the ASCII character for bytes in the printable range (32-126). Everything else becomes `.`.

Examples you will see in real life:

- `657468302f312f30` → `eth0/1/0`
- `736974653031` → `site01`
- `500000020005` → `P.....` (the leading `P` (0x50) is common on some relay implementations; the rest is often a port index or internal encoding)

The raw hex is always shown alongside the interpreted string.

## Exit codes

- 0 : success (report emitted, whether duplicates existed or not)
- 1 : usage / preflight / credential error
- 2+ : transport / HTTP / parse errors (body is printed to stderr)

Use the text report or `--json .duplicate_count` for monitoring scripts.

## Making the script reusable

All the interesting pieces are in clearly named functions with comments:

- `preflight`
- `load_creds`
- `fetch_leases`
- `find_duplicate_circuit_groups` (the jq lives here – easy to lift)
- `print_human_report` / `print_json_report`

A top-level guard allows the file to be sourced in the future if someone wants to turn the functions into a module under `../modules/`.

## Files in this directory

- `check-mtik-opt82-dupe.sh` – general CLI tool + sample support
- `nag-check-mtik-opt82-dupe.sh` – Nagios/Icinga plugin
- `LICENSE` – full GPLv3 text
- `README.md` – this file
- `.gitignore` – sensible defaults (never commit `api.creds`)

## References

- MikroTik REST API: https://manual.mikrotik.com/docs/developer-guides/rest-api
- DHCP server leases (active-agent-circuit-id property for Option 82 Circuit ID): RouterOS `/ip/dhcp-server/lease` menu

## License

This project is released under the GNU General Public License v3.0 (GPL-3.0). See the [LICENSE](LICENSE) file for the full text.

## Author

Sean Crites

Contributions, bug reports, and improvements (especially around additional RouterOS versions, more jq helpers, or packaging) are welcome.
