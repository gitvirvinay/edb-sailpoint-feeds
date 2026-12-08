#!/usr/bin/env bash
# Upload the published feed files (access_feed.csv, account_feed.csv) to an SFTP server with
# an SSH key. Server settings come from the SFTP_* lines in config/central.env.
# Runs on the central server, normally right after collect_all.sh, e.g. in cron:
#
#   30 1 * * * /opt/edb-sailpoint-feeds/scripts/collect_all.sh && /opt/edb-sailpoint-feeds/scripts/sftp_push.sh
#
# Usage: sftp_push.sh [-d LOCAL_DIR] [-p PATTERN] [-n]
#   -d DIR      directory holding the generated files (default SFTP_LOCAL_DIR, else OUTPUT_DIR)
#   -p PATTERN  file name pattern (default SFTP_PATTERN, else *.csv)
#   -n          dry run: list what would be uploaded, connect to nothing
#   -h          this help
#
# Each file is sent as NAME.part and renamed to NAME when complete, so the receiver never
# sees a half-written file. Local files are left untouched.
# Exit codes: 0 = uploaded (or nothing to upload), 2 = failed.
set -uo pipefail
LOG_NAME="sftp_push"

LOCAL_DIR_ARG="" PATTERN_ARG="" DRY=0
while getopts ":d:p:nh" opt; do
    case "$opt" in
        d) LOCAL_DIR_ARG="$OPTARG" ;;
        p) PATTERN_ARG="$OPTARG" ;;
        n) DRY=1 ;;
        h) sed -n '2,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        :) echo "option -$OPTARG needs an argument" >&2; exit 2 ;;
        *) echo "unknown option -$OPTARG (try -h)" >&2; exit 2 ;;
    esac
done

# shellcheck source=lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

: "${SFTP_PORT:=22}"
: "${SFTP_PATTERN:=*.csv}"
: "${SFTP_HOST_KEY_CHECK:=accept-new}"
: "${SFTP_CONNECT_TIMEOUT:=30}"
SRC_DIR="${LOCAL_DIR_ARG:-${SFTP_LOCAL_DIR:-${OUTPUT_DIR:-}}}"
PATTERN="${PATTERN_ARG:-$SFTP_PATTERN}"
SFTP_KEY="${SFTP_KEY/#\~/$HOME}"

for v in SFTP_HOST SFTP_USER SFTP_KEY SFTP_REMOTE_DIR; do
    [ -n "${!v:-}" ] || die "$v is not set in $CENTRAL_ENV"
done
[[ "$SFTP_PORT" =~ ^[0-9]+$ ]] || die "SFTP_PORT must be a number"
[ -n "$SRC_DIR" ] && [ -d "$SRC_DIR" ] || die "local directory not found: ${SRC_DIR:-<not set>} (use -d or OUTPUT_DIR)"
[ -r "$SFTP_KEY" ] || die "SSH key not readable: $SFTP_KEY"
command -v sftp >/dev/null || die "sftp client not found"

mapfile -d '' FILES < <(find "$SRC_DIR" -maxdepth 1 -type f -name "$PATTERN" -print0 | sort -z)
[ ${#FILES[@]} -gt 0 ] || { log "no files matching '$PATTERN' in $SRC_DIR - nothing to upload"; exit 0; }
log "${#FILES[@]} file(s) from $SRC_DIR -> $SFTP_USER@$SFTP_HOST:$SFTP_REMOTE_DIR"
if [ "$DRY" = 1 ]; then
    printf '  %s\n' "${FILES[@]}"
    log "dry run - nothing sent"
    exit 0
fi

PRIV="$(umask 077; mktemp -d)"
trap 'rm -rf "$PRIV"' EXIT
BATCH="$PRIV/batch"

# A leading "-" makes sftp carry on if that command fails (mkdir on an existing folder, rm of a
# file that is not there yet).
{
    path=""
    IFS='/' read -ra parts <<< "$SFTP_REMOTE_DIR"
    [[ "$SFTP_REMOTE_DIR" == /* ]] && path="/"
    for p in "${parts[@]}"; do
        [ -n "$p" ] || continue
        path="${path%/}/$p"; [[ "$SFTP_REMOTE_DIR" == /* ]] || path="${path#/}"
        echo "-mkdir \"$path\""
    done
    echo "cd \"$SFTP_REMOTE_DIR\""
    for f in "${FILES[@]}"; do
        n="$(basename "$f")"
        echo "put \"$f\" \"$n.part\""
        echo "-rm \"$n\""
        echo "rename \"$n.part\" \"$n\""
    done
} > "$BATCH"

sftp -b "$BATCH" -P "$SFTP_PORT" -i "$SFTP_KEY" \
    -o BatchMode=yes -o IdentitiesOnly=yes -o PasswordAuthentication=no \
    -o StrictHostKeyChecking="$SFTP_HOST_KEY_CHECK" \
    -o ConnectTimeout="$SFTP_CONNECT_TIMEOUT" \
    "$SFTP_USER@$SFTP_HOST" > "$PRIV/out" 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then
    sed 's/^/    /' "$PRIV/out" >&2
    die "SFTP upload failed (sftp exit $rc); files may be incomplete on the server (*.part)"
fi
log "uploaded ${#FILES[@]} file(s)"
