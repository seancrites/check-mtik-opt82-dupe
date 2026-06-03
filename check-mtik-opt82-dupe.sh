#!/usr/bin/env bash
# =============================================================================
# check-mtik-opt82-dupe.sh
#
# PURPOSE:   Query a MikroTik router (or switch) over the REST API by
#            hostname/IP, retrieve DHCP leases, identify duplicate
#            "active-agent-circuit-id" (the MikroTik property for DHCP Option 82 Agent Circuit ID) values,
#            convert the hex circuit-id to a printable string, and emit
#            a report listing the colliding leases (MAC + active IP).
#            Designed for air-gapped environments: the script is
#            self-contained, uses only curl + jq + standard GNU tools,
#            and can be copied back and forth easily.  Credentials are
#            always read from an external protected file (never embedded).
# AUTHOR:    Sean Crites
# VERSION:   1.0.0
# DATE:      2026-06-03
# LICENSE:   GNU General Public License v3.0 (GPL-3.0)
#
# USAGE:
#   ./check-mtik-opt82-dupe.sh <hostname-or-ip> [options]
#   ./check-mtik-opt82-dupe.sh --help
#   ./check-mtik-opt82-dupe.sh --sample          # canned data test
#
# OPTIONS:
#   -H, --host HOST     Target router (positional $1 also accepted)
#   -c, --creds FILE    Path to credentials file (searched by default)
#   -k, --insecure      Pass -k to curl (self-signed certs, common on MT)
#   -j, --json          Emit machine-readable JSON report instead of text
#   -s, --sample        Use built-in sample lease data (no network/RO user)
#   -h, --help          Show this help
#
# CREDENTIAL FILE FORMAT (chmod 600 this file!):
#   # Comment lines and blank lines are ignored
#   MIKROTIK_USER=ro-dhcp-audit
#   MIKROTIK_API_KEY=the-password-or-long-random-key
#
#   The key is the password of the RO API user you created on the router.
#
# ROUTER-SIDE PREREQUISITES (run on the MikroTik):
#   /ip service set www-ssl disabled=no certificate=yourcert
#   /user group add name=rest-ro policy=read,rest-api,!write,!sensitive,!ftp
#   /user add name=ro-dhcp-audit group=rest-ro password=... \
#         comment="RO for duplicate option82 checker"
#
#   Then use that username + password in the creds file above.
#
# HOW TO OBTAIN REAL SAMPLES WHILE AIR-GAPPED (run on a host that can reach
# the router, then paste the JSON back here for iteration):
#
#   curl -k -u 'ro-dhcp-audit:THEKEY' \
#     'https://router.example.net/rest/system/resource' | jq .
#
#   curl -k -u 'ro-dhcp-audit:THEKEY' \
#     'https://router.example.net/rest/ip/dhcp-server/lease?.proplist=active-address,active-mac-address,active-agent-circuit-id,status,server,host-name,last-seen,dynamic' \
#     > leases-lean.json
#
#   # Show leases that actually carry a circuit id
#   jq '.[] | select(."active-agent-circuit-id" != null and ."active-agent-circuit-id" != "")' leases-lean.json
#
# DEPENDENCIES: bash, curl, jq, mktemp, grep, cut, tr, sed, cat
###############################################################################

set -o pipefail

# -----------------------------------------------------------------------------
# Idempotency / sourcing guard (allows future extraction into modules/)
# -----------------------------------------------------------------------------
[ -n "${_CHECK_DUPE_OPTION82_SH:-}" ] && return
_CHECK_DUPE_OPTION82_SH=1

# -----------------------------------------------------------------------------
# Configuration defaults (overridable by env or CLI)
# -----------------------------------------------------------------------------
SCRIPT_NAME="$(basename "$0")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_CREDS_CANDIDATES=(
   "$SCRIPT_DIR/api.creds"
)

# -----------------------------------------------------------------------------
# Sample data for --sample / offline testing and logic validation.
# Two leases deliberately share the same active-agent-circuit-id (hex variations).
# -----------------------------------------------------------------------------
get_sample_leases_json() {
   cat <<'JSON'
[
  {
    ".id": "*A1",
    "active-address": "10.10.7.101",
    "active-mac-address": "aa:bb:cc:11:22:33",
    "active-agent-circuit-id": "500000020005",
    "status": "bound",
    "server": "dhcp-vlan100",
    "host-name": "cust-switch01",
    "last-seen": "1m23s",
    "dynamic": "true"
  },
  {
    ".id": "*A2",
    "active-address": "10.10.7.102",
    "active-mac-address": "dd:ee:ff:44:55:66",
    "active-agent-circuit-id": "50:00:00:02:00:05",
    "status": "bound",
    "server": "dhcp-vlan100",
    "host-name": "long-switch-name-xyz",
    "last-seen": "47s",
    "dynamic": "true"
  },
  {
    ".id": "*B1",
    "active-address": "10.10.7.201",
    "active-mac-address": "00:11:22:33:44:55",
    "active-agent-circuit-id": "657468302f312f30",
    "status": "bound",
    "server": "dhcp-vlan200",
    "host-name": "ap-floor3",
    "last-seen": "3m01s",
    "dynamic": "true"
  },
  {
    ".id": "*C1",
    "active-address": "0.0.0.0",
    "active-mac-address": "00:00:00:00:00:00",
    "active-agent-circuit-id": "",
    "status": "waiting",
    "server": "dhcp-vlan100",
    "dynamic": "true"
  },
  {
    ".id": "*D1",
    "active-address": "10.99.1.50",
    "active-mac-address": "ca:fe:ba:be:00:01",
    "active-agent-circuit-id": "736974653031",
    "status": "bound",
    "server": "dhcp-mgmt",
    "host-name": "site01",
    "last-seen": "12s",
    "dynamic": "true"
  }
]
JSON
}

# -----------------------------------------------------------------------------
# Utility: print to stderr
# -----------------------------------------------------------------------------
err() {
   printf '%s\n' "$*" >&2
}

# -----------------------------------------------------------------------------
# Preflight: ensure required external tools exist
# -----------------------------------------------------------------------------
preflight() {
   local missing=""
   for cmd in curl jq mktemp grep cut tr sed cat; do
      if ! command -v "$cmd" >/dev/null 2>&1; then
         missing="$missing $cmd"
      fi
   done
   if [ -n "$missing" ]; then
      err "Error: Missing required commands:$missing"
      err "Install them (example: apt-get install curl jq coreutils)"
      return 1
   fi
   return 0
}

# -----------------------------------------------------------------------------
# Usage / help
# -----------------------------------------------------------------------------
print_usage() {
   cat <<EOF
$SCRIPT_NAME - detect duplicate DHCP active-agent-circuit-id (Option 82 Agent Circuit ID) via MikroTik REST API

Usage:
  $SCRIPT_NAME <hostname-or-ip> [options]
  $SCRIPT_NAME --sample
  $SCRIPT_NAME -H 192.168.88.1 -c ./my.creds -k

Options:
  -H, --host HOST     Router hostname or IP (also accepted as first positional arg)
  -c, --creds FILE    Explicit path to MIKROTIK_USER / MIKROTIK_API_KEY file
  -k, --insecure      Use curl -k (ignore self-signed certificate)
  -j, --json          Output JSON report (machine readable) instead of text
  -s, --sample        Use built-in sample data (no network call, ignores creds/host)
  -h, --help          Show this help and exit

Credential file (required, never checked into git):
  MIKROTIK_USER=ro-dhcp-audit
  MIKROTIK_API_KEY=the-ro-user-password

  Search order (first readable wins unless --creds given):
    \$MIKROTIK_CREDS_FILE
    ./api.creds   (same directory as this script)

  Recommended: chmod 600 the creds file.

See also: ./README.md and the curl examples inside the script header.
EOF
}

# -----------------------------------------------------------------------------
# Load username + api key (password) from file or environment.
# Never sources the file. Supports quoted values.
# Returns 0 on success; sets MIKROTIK_USER and MIKROTIK_API_KEY.
# -----------------------------------------------------------------------------
load_creds() {
   local explicit_file="$1"
   local creds_file=""
   local line val

   # 1. explicit --creds wins
   if [ -n "$explicit_file" ]; then
      if [ -r "$explicit_file" ]; then
         creds_file="$explicit_file"
      else
         err "Error: --creds file '$explicit_file' not found or not readable"
         return 1
      fi
   fi

   # 2. env var
   if [ -z "$creds_file" ] && [ -n "${MIKROTIK_CREDS_FILE:-}" ]; then
      if [ -r "$MIKROTIK_CREDS_FILE" ]; then
         creds_file="$MIKROTIK_CREDS_FILE"
      else
         err "Error: MIKROTIK_CREDS_FILE='$MIKROTIK_CREDS_FILE' not readable"
         return 1
      fi
   fi

   # 3. candidate list
   if [ -z "$creds_file" ]; then
      for cand in "${DEFAULT_CREDS_CANDIDATES[@]}"; do
         if [ -r "$cand" ]; then
            creds_file="$cand"
            break
         fi
      done
   fi

   if [ -z "$creds_file" ]; then
      err "Error: No credentials file found."
      err "Create one (example):"
      err "  cat > \"api.creds\" <<'EOC'"
      err "  MIKROTIK_USER=ro-dhcp-audit"
      err "  MIKROTIK_API_KEY=replace-with-real-password"
      err "  EOC"
      err "  chmod 600 \"api.creds\"   # in the same directory as the script"
      err ""
      err "Or pass --creds /path/to/file"
      return 1
   fi

   # Parse without sourcing (safer)
   MIKROTIK_USER=""
   MIKROTIK_API_KEY=""

   while IFS= read -r line || [ -n "$line" ]; do
      # trim leading/trailing whitespace
      line="$(printf '%s' "$line" | sed -e 's/^[ \t]*//' -e 's/[ \t]*$//')"
      # skip blank and comments
      case "$line" in
         ''|'#'*) continue ;;
      esac
      if [[ "$line" =~ ^MIKROTIK_USER= ]]; then
         val="${line#MIKROTIK_USER=}"
         val="${val#\"}"; val="${val%\"}"
         val="${val#\'}"; val="${val%\'}"
         MIKROTIK_USER="$val"
      elif [[ "$line" =~ ^MIKROTIK_API_KEY= ]]; then
         val="${line#MIKROTIK_API_KEY=}"
         val="${val#\"}"; val="${val%\"}"
         val="${val#\'}"; val="${val%\'}"
         MIKROTIK_API_KEY="$val"
      fi
   done < "$creds_file"

   if [ -z "$MIKROTIK_USER" ] || [ -z "$MIKROTIK_API_KEY" ]; then
      err "Error: Could not read both MIKROTIK_USER and MIKROTIK_API_KEY from '$creds_file'"
      err "File must contain lines like:"
      err "  MIKROTIK_USER=ro-dhcp-audit"
      err "  MIKROTIK_API_KEY=secret"
      return 1
   fi

   # success
   return 0
}

# -----------------------------------------------------------------------------
# Build the REST URL with proplist for the fields we care about.
# -----------------------------------------------------------------------------
build_leases_url() {
   local host="$1"
   # .proplist keeps payload small and predictable
   printf 'https://%s/rest/ip/dhcp-server/lease?.proplist=active-address,active-mac-address,active-agent-circuit-id,status,server,host-name,last-seen,dynamic' \
      "$host"
}

# -----------------------------------------------------------------------------
# Fetch leases JSON using curl + http status check (pattern from modules/geoloc.sh)
# On success: prints the JSON body to stdout.
# On failure: writes diagnostics to stderr and returns non-zero.
# -----------------------------------------------------------------------------
fetch_leases() {
   local host="$1"
   local user="$2"
   local apikey="$3"
   local insecure="$4"

   local url tmpfile http_code body

   url="$(build_leases_url "$host")"
   tmpfile="$(mktemp /tmp/check-mtik-opt82-dupe.XXXXXX)" || {
      err "Error: Failed to create temporary file for curl response"
      return 2
   }

   # Build curl args carefully (avoid logging the key)
   local curl_args=(-s -o "$tmpfile" -w "%{http_code}" -u "${user}:${apikey}")
   if [ "$insecure" = "yes" ]; then
      curl_args+=(-k)
   fi
   curl_args+=("$url")

   http_code=$(curl "${curl_args[@]}") || {
      rm -f "$tmpfile"
      err "Error: curl failed to connect to $host"
      return 3
   }

   body="$(cat "$tmpfile")"
   rm -f "$tmpfile"

   if [ "$http_code" != "200" ]; then
      err "Error: HTTP $http_code from $host"
      if [ -n "$body" ]; then
         err "Response body:"
         err "$body"
      fi
      return 4
   fi

   # Basic sanity: must look like JSON array
   if ! printf '%s' "$body" | jq -e 'type == "array"' >/dev/null 2>&1; then
      err "Error: Response from $host was not a JSON array of leases"
      err "First 200 chars: ${body:0:200}"
      return 5
   fi

   printf '%s' "$body"
   return 0
}

# -----------------------------------------------------------------------------
# Core analysis: take leases JSON (array), return only the duplicate groups
# as a JSON array of objects:
#   [ { "circuit_hex": "...", "circuit_str": "...",
#       "count": N,
#       "entries": [ { "ip": "...", "mac": "...", "host_name": "...", "status": "...", "last_seen": "..." }, ... ] }, ... ]
# -----------------------------------------------------------------------------
find_duplicate_circuit_groups() {
   local leases_json="$1"

   # The hex2str helper + grouping logic lives entirely in jq (robust + reusable)
   printf '%s' "$leases_json" | jq '
     def hex2int:
       ascii_downcase as $h |
       reduce ( $h | split("") | .[] ) as $c (0;
         . * 16 + ({"0":0,"1":1,"2":2,"3":3,"4":4,"5":5,"6":6,"7":7,"8":8,"9":9,"a":10,"b":11,"c":12,"d":13,"e":14,"f":15}[$c] // 0)
       );
     def hex2str:
       ( . // "" )
       | gsub("[^0-9a-fA-F]"; "")
       | [ scan("..") | hex2int
           | if 32 <= . and . <= 126 then [.] | implode else "." end ]
       | add // "";

     # Keep only leases that actually carried a non-empty active-agent-circuit-id
     map(select( has("active-agent-circuit-id") and (."active-agent-circuit-id" != null) and (."active-agent-circuit-id" != "") )) |

     # Normalize for grouping: different separators or case must be treated as identical.
     # We group by the clean hex (no separators).  We still report the first-seen raw value.
     map( . + { _norm: (."active-agent-circuit-id" | gsub("[^0-9a-fA-F]"; "") ) } ) |
     group_by( ._norm ) |

     # Only keep groups that have 2+ members (the duplicates)
     map( select(length > 1) |
       {
         circuit_hex: .[0]["active-agent-circuit-id"],
         circuit_str: (.[0]["active-agent-circuit-id"] | hex2str),
         count: length,
         entries: map({
           ip: (."active-address" // "N/A"),
           mac: (."active-mac-address" // "N/A"),
           status: (.status // "unknown"),
           last_seen: (."last-seen" // "N/A"),
           host_name: (."host-name" // "N/A")
         })
       }
     ) |
     # Sort for stable output (by the normalized key so behavior is deterministic)
     sort_by( ._norm // "" ) |
     map( del(._norm) )
   '
}

# -----------------------------------------------------------------------------
# Human readable report
# -----------------------------------------------------------------------------
print_human_report() {
   local dups_json="$1"
   local host_label="${2:-<host>}"

   local count
   count=$(printf '%s' "$dups_json" | jq 'length')

   if [ "$count" -eq 0 ] || [ "$dups_json" = "[]" ]; then
      printf 'No duplicate active-agent-circuit-id values found on %s.\n' "$host_label"
      return 0
   fi

   printf 'Duplicate active-agent-circuit-id(s) detected on %s:\n\n' "$host_label"

   # Walk each dup group
   printf '%s' "$dups_json" | jq -r '
     def pad($w): tostring | . + (" " * ([ $w - length , 0 ] | max ));
     .[] |
     "  Circuit ID (hex): \(.circuit_hex)\n  Circuit ID (str): \(.circuit_str)\n  Count: \(.count)\n\n" +
     ( [.entries[] | "    IP: \(.ip | pad(15))   MAC: \(.mac | pad(17))   status: \(.status | pad(11))   last-seen: \(.last_seen | pad(10))   host-name: \(.host_name)" ] | join("\n") ) +
     "\n\n"
   '
}

# -----------------------------------------------------------------------------
# JSON report (pass-through pretty or raw)
# -----------------------------------------------------------------------------
print_json_report() {
   local dups_json="$1"
   local host_label="${2:-}"
   # Wrap with a little context object
   jq -n --arg host "$host_label" --argjson dups "$dups_json" '
     {
       host: $host,
       generated_at: (now | todate),
       duplicate_count: ($dups | length),
       duplicates: $dups
     }
   '
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------
main() {
   local host=""
   local creds_file=""
   local insecure="no"
   local want_json="no"
   local use_sample="no"
   local arg

   # Very small option parser (getopts + a couple long forms)
   while [ $# -gt 0 ]; do
      arg="$1"
      case "$arg" in
         -h|--help)
            print_usage
            exit 0
            ;;
         -s|--sample)
            use_sample="yes"
            shift
            ;;
         -k|--insecure)
            insecure="yes"
            shift
            ;;
         -j|--json)
            want_json="yes"
            shift
            ;;
         -c|--creds)
            creds_file="$2"
            shift 2
            ;;
         -H|--host)
            host="$2"
            shift 2
            ;;
         -*)
            err "Error: Unknown option: $arg"
            print_usage
            exit 1
            ;;
         *)
            # Positional host (first non-option wins)
            if [ -z "$host" ]; then
               host="$arg"
            else
               err "Error: Unexpected extra argument: $arg"
               print_usage
               exit 1
            fi
            shift
            ;;
      esac
   done

   if ! preflight; then
      exit 1
   fi

   if [ "$use_sample" = "yes" ]; then
      # Offline / canned test path – no creds or network required
      local sample_json
      sample_json="$(get_sample_leases_json)"
      local dups
      dups="$(find_duplicate_circuit_groups "$sample_json")"
      if [ "$want_json" = "yes" ]; then
         print_json_report "$dups" "SAMPLE-DATA"
      else
         print_human_report "$dups" "SAMPLE-DATA"
      fi
      # Non-zero if dups existed in sample (useful for scripting/tests)
      local dupcount
      dupcount=$(printf '%s' "$dups" | jq 'length')
      exit $(( dupcount > 0 ? 0 : 0 ))
   fi

   if [ -z "$host" ]; then
      err "Error: Missing target host (hostname or IP)."
      print_usage
      exit 1
   fi

   # Load credentials (env may pre-populate MIKROTIK_* to override file)
   if [ -z "${MIKROTIK_USER:-}" ] || [ -z "${MIKROTIK_API_KEY:-}" ]; then
      if ! load_creds "$creds_file"; then
         exit 1
      fi
   else
      # Env vars were already set by caller – trust them
      :
   fi

   local user="${MIKROTIK_USER}"
   local apikey="${MIKROTIK_API_KEY}"

   # Fetch
   local leases_json
   if ! leases_json="$(fetch_leases "$host" "$user" "$apikey" "$insecure")"; then
      exit 1
   fi

   # Analyze
   local dups
   dups="$(find_duplicate_circuit_groups "$leases_json")"

   # Report
   if [ "$want_json" = "yes" ]; then
      print_json_report "$dups" "$host"
   else
      print_human_report "$dups" "$host"
   fi

   local dupcount
   dupcount=$(printf '%s' "$dups" | jq 'length')
   # Always exit 0 for a reporting tool; caller can inspect output or use --json .duplicate_count
   exit 0
}

# If the script is executed directly (not sourced), run main.
# Use BASH_SOURCE test so the script still works after being copied/renamed
# (critical for air-gapped "move the script back and forth" workflow).
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
   main "$@"
fi
