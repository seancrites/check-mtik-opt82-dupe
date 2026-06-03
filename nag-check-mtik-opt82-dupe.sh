#!/usr/bin/env bash
# =============================================================================
# nag-check-mtik-opt82-dupe.sh
#
# PURPOSE:   Nagios/Icinga plugin to detect duplicate active-agent-circuit-id
#            (DHCP Option 82 Agent Circuit ID) values on a MikroTik router
#            or switch using the REST API. Returns OK (0) if no duplicates,
#            CRITICAL (2) if any duplicates are found, UNKNOWN (3) on errors.
#            Summary reports count of affected Circuit IDs and total dupes;
#            details list each Circuit ID STR and its duplicate count.
# AUTHOR:    Sean Crites
# VERSION:   1.0.0
# DATE:      2026-06-03
# LICENSE:   GNU General Public License v3.0 (GPL-3.0)
#
# USAGE:
#   ./nag-check-mtik-opt82-dupe.sh -H <host> [ -u <user> -p <pass> | -c <credsfile> ] [-k] [-t <sec>] [-h] [-V]
#
# EXAMPLE:
#   ./nag-check-mtik-opt82-dupe.sh -H router1.example.net -u ro-user -p secret -k
#
# RETURNS:
#   0 OK       - No duplicate Circuit IDs found.
#   2 CRITICAL - One or more Circuit IDs have duplicate leases.
#   3 UNKNOWN  - Error querying the device (connect/auth/timeout/parse).
#
# OUTPUT FORMAT (NAGIOS STANDARD):
#   OK: No duplicate Circuit IDs found | dup_circuit_ids=0 dup_leases=0
#   CRITICAL - 2 Circuit IDs have 5 duplicate leases | dup_circuit_ids=2 dup_leases=5
#   <long output / details>
#   <circuit-str>: 3 duplicates
#   <another-str>: 2 duplicates
#
# CREDENTIALS:
#   Credentials are provided on the command line (-u/-p or -c) or via
#   MIKROTIK_USER / MIKROTIK_API_KEY / MIKROTIK_CREDS_FILE environment
#   variables. No automatic file defaults are used unless -c points to one.
#
# USAGE:
#   nag-check-mtik-opt82-dupe.sh -H <host> [ -u <user> -p <pass> | -c <credsfile> ] \
#                       [-k] [-t <timeout>] [-h] [-V]
#
# NAGIOS COMMAND EXAMPLE:
#   $USER1$/nag-check-mtik-opt82-dupe.sh -H $HOSTADDRESS$ -u $ARG1$ -p $ARG2$ -k -t 20
#
# ROUTER PREREQS:
#   /ip service set www-ssl disabled=no certificate=...
#   /user group add name=rest-ro policy=read,rest-api,!write,!sensitive,!ftp
#   /user add name=... group=rest-ro password=...
#
# DEPENDENCIES: bash, curl, jq, mktemp
###############################################################################

set -o pipefail 2>/dev/null || true

# -----------------------------------------------------------------------------
# Idempotency / sourcing guard (allows future extraction into modules/)
# -----------------------------------------------------------------------------
[ -n "${_CHECK_DUPE_OPTION82_SH:-}" ] && return
_CHECK_DUPE_OPTION82_SH=1

# -----------------------------------------------------------------------------
# Configuration defaults (overridable by env or CLI)
# -----------------------------------------------------------------------------
SCRIPT_NAME="$(basename "$0")"
SCRIPT_DIR=$(cd "$(dirname "$0" 2>/dev/null || echo .)" && pwd)
DEFAULT_CREDS_CANDIDATES=(
   "$SCRIPT_DIR/api.creds"
)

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
$SCRIPT_NAME - Nagios check for duplicate MikroTik DHCP active-agent-circuit-id (Option 82)

Usage:
  $SCRIPT_NAME -H <host> [ -u <user> -p <pass> | -c <credsfile> ] [-k] [-t <sec>] [-h] [-V]

Options:
  -H HOST     MikroTik router hostname or IP address (required)
  -u USER     Username for the RO REST API user
  -p PASS     Password / API key for the user
  -c FILE     Credentials file containing MIKROTIK_USER= and MIKROTIK_API_KEY=
  -k          Insecure (curl -k for self-signed certificates)
  -t SEC      Timeout in seconds (default: 30)
  -h          Show this help
  -V          Show version

Credentials may also be provided via MIKROTIK_USER / MIKROTIK_API_KEY
environment variables (or MIKROTIK_CREDS_FILE pointing at a file).

Exit codes follow Nagios standards:
  0 = OK (no duplicates)
  2 = CRITICAL (duplicates found)
  3 = UNKNOWN (query error, missing args, etc.)

See README.md for Nagios command examples and credential file format.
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
      case "$line" in
         MIKROTIK_USER=*)
            val="${line#MIKROTIK_USER=}"
            val="${val#\"}"; val="${val%\"}"
            val="${val#\'}"; val="${val%\'}"
            MIKROTIK_USER="$val"
            ;;
         MIKROTIK_API_KEY=*)
            val="${line#MIKROTIK_API_KEY=}"
            val="${val#\"}"; val="${val%\"}"
            val="${val#\'}"; val="${val%\'}"
            MIKROTIK_API_KEY="$val"
            ;;
      esac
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
   local timeout="${5:-30}"

   local url tmpfile http_code body

   url="$(build_leases_url "$host")"
   tmpfile="$(mktemp /tmp/check-mtik-opt82-dupe.XXXXXX)" || {
      err "Error: Failed to create temporary file for curl response"
      return 2
   }

   # Build curl args carefully (avoid logging the key). Use timeout for Nagios.
   local curl_args=(-s -o "$tmpfile" -w "%{http_code}" -u "${user}:${apikey}" --max-time "$timeout" --connect-timeout "$timeout")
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
      err "First 200 chars: $(printf '%s' "$body" | cut -c1-200)"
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
# Main
# -----------------------------------------------------------------------------
main() {
   local host=""
   local user=""
   local pass=""
   local creds_file=""
   local insecure="no"
   local timeout=30
   local arg

   # Parse options (short options for standard Nagios usage; long also accepted for convenience)
   while [ $# -gt 0 ]; do
      arg="$1"
      case "$arg" in
         -h|--help)
            print_usage
            exit 0
            ;;
         -V|--version)
            echo "$SCRIPT_NAME 1.0.0"
            exit 0
            ;;
         -H|--host)
            host="$2"
            shift 2
            ;;
         -u|--user)
            user="$2"
            shift 2
            ;;
         -p|--password|--api-key)
            pass="$2"
            shift 2
            ;;
         -c|--creds)
            creds_file="$2"
            shift 2
            ;;
         -k|--insecure)
            insecure="yes"
            shift
            ;;
         -t|--timeout)
            timeout="$2"
            shift 2
            ;;
         -*)
            err "Error: Unknown option: $arg"
            print_usage
            exit 3
            ;;
         *)
            # Unknown positional
            err "Error: Unexpected argument: $arg"
            print_usage
            exit 3
            ;;
      esac
   done

   if ! preflight; then
      echo "UNKNOWN - missing dependencies (curl, jq)"
      exit 3
   fi

   if [ -z "$host" ]; then
      echo "UNKNOWN - -H <host> is required"
      print_usage
      exit 3
   fi

   # Credentials: prefer direct -u/-p, then -c, then env vars. No auto file default unless via -c.
   if [ -n "$user" ] && [ -n "$pass" ]; then
      MIKROTIK_USER="$user"
      MIKROTIK_API_KEY="$pass"
   elif [ -n "$creds_file" ]; then
      if [ ! -r "$creds_file" ]; then
         echo "UNKNOWN - creds file not readable: $creds_file"
         exit 3
      fi
      if ! load_creds "$creds_file" >/dev/null 2>&1; then
         echo "UNKNOWN - failed to load credentials from $creds_file"
         exit 3
      fi
   elif [ -n "${MIKROTIK_USER:-}" ] && [ -n "${MIKROTIK_API_KEY:-}" ]; then
      : # use env
   else
      echo "UNKNOWN - credentials required. Provide via -u USER -p PASS or -c FILE or MIKROTIK_USER/MIKROTIK_API_KEY env"
      exit 3
   fi

   local u="${MIKROTIK_USER}"
   local k="${MIKROTIK_API_KEY}"

   # Fetch leases (with timeout and insecure)
   local leases_json
   if ! leases_json=$(fetch_leases "$host" "$u" "$k" "$insecure" "$timeout" 2>/dev/null); then
      echo "UNKNOWN - failed to query DHCP leases on $host (connectivity, auth, REST API, or timeout)"
      exit 3
   fi

   # Analyze for duplicates (reuses the existing finder)
   local dups
   dups=$(find_duplicate_circuit_groups "$leases_json")

   local num_circuits
   num_circuits=$(printf '%s' "$dups" | jq 'length')
   local total_dup_leases
   total_dup_leases=$(printf '%s' "$dups" | jq '[ .[].count ] | add // 0')

   if [ "$num_circuits" -eq 0 ]; then
      printf 'OK: No duplicate Circuit IDs found | dup_circuit_ids=0 dup_leases=0\n'
      exit 0
   fi

   # CRITICAL with summary + compact detail (long output)
   printf 'CRITICAL - %s Circuit IDs have %s duplicate leases | dup_circuit_ids=%s dup_leases=%s\n' \
      "$num_circuits" "$total_dup_leases" "$num_circuits" "$total_dup_leases"

   # Detail: Circuit ID STR and dup count (one line per, compact for Nagios limited display)
   printf '%s' "$dups" | jq -r '.[] | "\(.circuit_str): \(.count) duplicates"'

   exit 2
}

# If the script is executed directly (not sourced), run main.
# Uses ${0##*/} for better portability across shells.
case "${0##*/}" in
   nag-check-mtik-opt82-dupe.sh|nag-check-mtik-opt82-dupe)
      main "$@"
      ;;
esac
