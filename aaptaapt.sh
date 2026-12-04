#!/usr/bin/env bash
# =============================================================================
# aaptaapt.sh - apt update / upgrade / verify / reboot for a list of Ubuntu
#               hosts over SSH. Runs on macOS (stock bash 3.2) and Linux.
#
# Version history:
#   v1  2026-12-04  Initial release.
# =============================================================================

VERSION="1"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IPS_FILE="$SCRIPT_DIR/ips.txt"
SSH_USER="root"
SSH_PORT="22"
SSH_KEY=""
CONNECT_TIMEOUT="5"     # seconds before a silent host is given up on
MAX_PARALLEL="20"       # hosts handled at the same time
LOCK_TIMEOUT="120"      # seconds to wait for a busy apt/dpkg lock on a host
REBOOT_WAIT="300"       # seconds to wait for rebooted hosts to come back
FORCE_PASSWORD="0"

usage() {
    cat <<EOF
aaptaapt.sh v$VERSION - patch Ubuntu hosts over SSH

Usage: ./aaptaapt.sh [options] [host ...]

Hosts are read from ips.txt next to the script (one per line, # comments ok).
If hosts are given on the command line, only those are used for this run.
If no hosts are found anywhere, the script asks for them.

Options:
  -u USER   SSH user (default: root; other users need passwordless sudo)
  -p PORT   SSH port (default: 22)
  -i FILE   SSH private key file (default: ssh-agent / ~/.ssh defaults)
  -P        Skip key authentication and ask for a password right away
  -f FILE   Host list file (default: ips.txt next to the script)
  -t SEC    Connect timeout per host (default: $CONNECT_TIMEOUT)
  -j N      Hosts handled in parallel (default: $MAX_PARALLEL)
  -w SEC    How long to wait for rebooted hosts (default: $REBOOT_WAIT)
  -h        Show this help
EOF
}

while getopts "u:p:i:f:t:j:w:Ph" opt; do
    case "$opt" in
        u) SSH_USER="$OPTARG" ;;
        p) SSH_PORT="$OPTARG" ;;
        i) SSH_KEY="$OPTARG" ;;
        f) IPS_FILE="$OPTARG" ;;
        t) CONNECT_TIMEOUT="$OPTARG" ;;
        j) MAX_PARALLEL="$OPTARG" ;;
        w) REBOOT_WAIT="$OPTARG" ;;
        P) FORCE_PASSWORD="1" ;;
        h) usage; exit 0 ;;
        *) usage; exit 2 ;;
    esac
done
shift $((OPTIND - 1))

# ----------------------------------------------------------------------------
# Output helpers
# ----------------------------------------------------------------------------
if [ -t 1 ]; then
    C_RED=$'\033[1;31m'; C_GRN=$'\033[1;32m'; C_YEL=$'\033[1;33m'
    C_CYN=$'\033[1;36m'; C_BLD=$'\033[1m';    C_OFF=$'\033[0m'
else
    C_RED=""; C_GRN=""; C_YEL=""; C_CYN=""; C_BLD=""; C_OFF=""
fi

header() { printf '\n%s== %s ==%s\n' "$C_CYN" "$1" "$C_OFF"; }
info()   { printf '%s\n' "$1"; }
die()    { printf '%sERROR:%s %s\n' "$C_RED" "$C_OFF" "$1" >&2; exit 2; }

# Strict prompt: only the full words "yes" or "no" are accepted.
ask_yes_no() {
    local ans
    while true; do
        printf '%s%s%s [yes/no]: ' "$C_BLD" "$1" "$C_OFF"
        if ! IFS= read -r ans; then
            printf '\n'
            return 1
        fi
        case "$ans" in
            yes) return 0 ;;
            no)  return 1 ;;
            *)   info "Please type the full word 'yes' or 'no'." ;;
        esac
    done
}

is_number() { case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

for n in "$SSH_PORT" "$CONNECT_TIMEOUT" "$MAX_PARALLEL" "$LOCK_TIMEOUT" "$REBOOT_WAIT"; do
    is_number "$n" || die "Numeric option expected, got '$n'."
done
[ "$MAX_PARALLEL" -ge 1 ] || die "-j must be at least 1."
[ -z "$SSH_KEY" ] || [ -r "$SSH_KEY" ] || die "Key file '$SSH_KEY' is not readable."
command -v ssh >/dev/null 2>&1 || die "ssh client not found in PATH."

# ----------------------------------------------------------------------------
# Work area (removed on exit; never holds passwords)
# ----------------------------------------------------------------------------
TMP="$(mktemp -d "${TMPDIR:-/tmp}/aaptaapt.XXXXXX")" || die "Cannot create temp dir."
mkdir -p "$TMP/mode" "$TMP/out"

cleanup() {
    local pids
    pids="$(jobs -p)"
    [ -n "$pids" ] && kill $pids 2>/dev/null
    rm -rf "$TMP"
}
trap cleanup EXIT
trap 'printf "\nInterrupted.\n"; exit 130' INT TERM

# ----------------------------------------------------------------------------
# Host list
# ----------------------------------------------------------------------------
HOSTS=()
HOST_RE='^[A-Za-z0-9][A-Za-z0-9._:-]*$'

host_in_list() {  # host list...
    local needle="$1" x
    shift
    for x in "$@"; do [ "$x" = "$needle" ] && return 0; done
    return 1
}

add_host() {
    local h="$1"
    [ -z "$h" ] && return 0
    if ! [[ "$h" =~ $HOST_RE ]]; then
        printf '%sSkipping invalid entry:%s %s\n' "$C_YEL" "$C_OFF" "$h"
        return 0
    fi
    host_in_list "$h" ${HOSTS[@]+"${HOSTS[@]}"} || HOSTS+=("$h")
}

FILE_HOSTS=()
read_hosts_file() {
    local line
    [ -f "$IPS_FILE" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%%#*}"
        line="$(printf '%s' "$line" | tr -d ' \t\r')"
        [ -z "$line" ] && continue
        FILE_HOSTS+=("$line")
    done < "$IPS_FILE"
}
read_hosts_file

if [ "$#" -gt 0 ]; then
    for h in "$@"; do add_host "$h"; done
elif [ "${#FILE_HOSTS[@]}" -gt 0 ]; then
    for h in "${FILE_HOSTS[@]}"; do add_host "$h"; done
else
    info "No hosts found in $IPS_FILE."
    printf 'Enter IP addresses (separated by spaces or commas): '
    IFS= read -r typed || typed=""
    for h in $(printf '%s' "$typed" | tr ',;' '  '); do add_host "$h"; done
fi

[ "${#HOSTS[@]}" -gt 0 ] || die "No hosts to work on."

# Offer to remember hosts that are not in the file yet.
NEW_HOSTS=()
for h in "${HOSTS[@]}"; do
    host_in_list "$h" ${FILE_HOSTS[@]+"${FILE_HOSTS[@]}"} || NEW_HOSTS+=("$h")
done
if [ "${#NEW_HOSTS[@]}" -gt 0 ]; then
    info "Not yet in $IPS_FILE: ${NEW_HOSTS[*]}"
    if ask_yes_no "Add these to $(basename "$IPS_FILE")?"; then
        # Make sure the file ends with a newline before appending.
        if [ -s "$IPS_FILE" ] && [ -n "$(tail -c 1 "$IPS_FILE")" ]; then
            printf '\n' >> "$IPS_FILE"
        fi
        for h in "${NEW_HOSTS[@]}"; do printf '%s\n' "$h" >> "$IPS_FILE"; done
        info "Saved."
    fi
fi

LOG_DIR="$SCRIPT_DIR/logs/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$LOG_DIR" || die "Cannot create log dir $LOG_DIR."

# ----------------------------------------------------------------------------
# Remote scripts (sent over stdin to "bash -s" on each host)
# ----------------------------------------------------------------------------
if [ "$SSH_USER" = "root" ]; then
    REMOTE_CMD="bash -s"
else
    REMOTE_CMD="sudo -n bash -s"
fi

# Shared helpers. Everything runs inside main() with stdin closed, so apt and
# dpkg can never swallow the rest of the script.
cat > "$TMP/prelude.sh" <<EOF
LOCK_TIMEOUT=$LOCK_TIMEOUT
EOF
cat >> "$TMP/prelude.sh" <<'EOF'
export DEBIAN_FRONTEND=noninteractive LC_ALL=C LANG=C
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
sim_list() {  # prefix -> one line per package that an upgrade would install
    local sim rc
    sim=$(apt-get -s -o Debug::NoLocking=true --with-new-pkgs upgrade 2>&1); rc=$?
    echo "@@SIM_RC=$rc"
    printf '%s\n' "$sim" | awk -v p="$1" '
        $1 == "Inst" {
            name = $2
            if ($3 ~ /^\[/) { old = $3; gsub(/[][]/, "", old); new = $4 }
            else            { old = "(new)"; new = $3 }
            sub(/^\(/, "", new); sub(/\)$/, "", new)
            sec = ($0 ~ /-security/) ? "security" : "-"
            print p " " name " " old " " new " " sec
        }'
}
host_info() {
    echo "@@BOOTID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"
    echo "@@KERNEL=$(uname -r)"
}
reboot_info() {
    if [ -f /var/run/reboot-required ]; then
        echo "@@REBOOT=1"
        [ -f /var/run/reboot-required.pkgs ] && \
            sort -u /var/run/reboot-required.pkgs | sed 's/^/@@REBOOT_PKG /'
    else
        echo "@@REBOOT=0"
    fi
}
EOF

{ cat "$TMP/prelude.sh"; cat <<'EOF'; } > "$TMP/probe.sh"
main() {
    host_info
    echo "@@PROBE_OK"
}
main </dev/null
EOF

{ cat "$TMP/prelude.sh"; cat <<'EOF'; } > "$TMP/update.sh"
main() {
    local out rc try
    echo "@@OS=$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}")"
    host_info
    try=0
    while :; do
        out=$(apt-get update -q 2>&1); rc=$?
        try=$((try + 1))
        if printf '%s\n' "$out" | grep -q 'Could not get lock' && [ "$try" -lt 6 ]; then
            sleep 10
            continue
        fi
        break
    done
    printf '%s\n' "$out"
    echo "@@UPDATE_RC=$rc"
    printf '%s\n' "$out" | grep -E '^(W|E):' | sed 's/^/@@UPDATE_MSG /'
    sim_list "@@PKG"
    echo "@@UPGRADABLE_TOTAL=$(apt list --upgradable 2>/dev/null | grep -c 'upgradable from')"
    reboot_info
    echo "@@END"
}
main </dev/null
EOF

{ cat "$TMP/prelude.sh"; cat <<'EOF'; } > "$TMP/upgrade.sh"
main() {
    local audit
    apt-get -y -q \
        -o DPkg::Lock::Timeout="$LOCK_TIMEOUT" \
        -o Dpkg::Options::=--force-confdef \
        -o Dpkg::Options::=--force-confold \
        --with-new-pkgs upgrade 2>&1
    echo "@@UPGRADE_RC=$?"
    audit=$(dpkg --audit 2>&1)
    if [ -n "$audit" ]; then
        echo "@@AUDIT_BAD=1"
        printf '%s\n' "$audit"
    else
        echo "@@AUDIT_BAD=0"
    fi
    apt-get check -q >/dev/null 2>&1
    echo "@@CHECK_RC=$?"
    sim_list "@@LEFT"
    host_info
    reboot_info
    echo "@@END"
}
main </dev/null
EOF

{ cat "$TMP/prelude.sh"; cat <<'EOF'; } > "$TMP/reboot.sh"
main() {
    nohup sh -c 'sleep 2; systemctl reboot || reboot' >/dev/null 2>&1 &
    echo "@@REBOOT_SENT"
}
main </dev/null
EOF

# ----------------------------------------------------------------------------
# SSH plumbing
# ----------------------------------------------------------------------------
# Passwords live only in shell variables of this process and are handed to ssh
# through the environment (SSH_ASKPASS helper or sshpass -e). Nothing on disk.
PASS_HOSTS=()
PASS_VALUES=()
PASS_METHOD=""

set_host_password() { PASS_HOSTS+=("$1"); PASS_VALUES+=("$2"); }

get_host_password() {
    local i=$(( ${#PASS_HOSTS[@]} - 1 ))
    while [ "$i" -ge 0 ]; do
        if [ "${PASS_HOSTS[$i]}" = "$1" ]; then
            printf '%s' "${PASS_VALUES[$i]}"
            return 0
        fi
        i=$((i - 1))
    done
    return 1
}

pick_password_method() {
    [ -n "$PASS_METHOD" ] && return 0
    local ver major minor
    ver="$(ssh -V 2>&1 | sed -n 's/^OpenSSH_\([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2/p')"
    major="${ver%% *}"; minor="${ver##* }"
    # SSH_ASKPASS_REQUIRE exists since OpenSSH 8.4.
    if is_number "$major" && is_number "$minor" && \
       { [ "$major" -gt 8 ] || { [ "$major" -eq 8 ] && [ "$minor" -ge 4 ]; }; }; then
        PASS_METHOD="askpass"
        printf '#!/bin/sh\nprintf "%%s\\n" "$AAPT_SSH_PASS"\n' > "$TMP/askpass.sh"
        chmod 700 "$TMP/askpass.sh"
    elif command -v sshpass >/dev/null 2>&1; then
        PASS_METHOD="sshpass"
    else
        return 1
    fi
}

SSH_OPTS=(
    -o "ConnectTimeout=$CONNECT_TIMEOUT"
    -o ConnectionAttempts=1
    -o ServerAliveInterval=15
    -o ServerAliveCountMax=4
    -o StrictHostKeyChecking=accept-new
    -o LogLevel=ERROR
    -p "$SSH_PORT"
    -l "$SSH_USER"
)
[ -n "$SSH_KEY" ] && SSH_OPTS+=(-i "$SSH_KEY" -o IdentitiesOnly=yes)

PW_OPTS=(
    -o BatchMode=no
    -o PubkeyAuthentication=no
    -o PreferredAuthentications=password,keyboard-interactive
    -o NumberOfPasswordPrompts=1
)

# ssh_run HOST  (remote script on stdin, output on stdout)
ssh_run() {
    local h="$1" mode pw
    mode="$(cat "$TMP/mode/$h" 2>/dev/null)"
    if [ "$mode" = "pass" ]; then
        pw="$(get_host_password "$h")"
        if [ "$PASS_METHOD" = "askpass" ]; then
            AAPT_SSH_PASS="$pw" SSH_ASKPASS="$TMP/askpass.sh" \
            SSH_ASKPASS_REQUIRE=force DISPLAY="${DISPLAY:-:0}" \
                ssh "${SSH_OPTS[@]}" "${PW_OPTS[@]}" "$h" "$REMOTE_CMD"
        else
            SSHPASS="$pw" sshpass -e \
                ssh "${SSH_OPTS[@]}" "${PW_OPTS[@]}" "$h" "$REMOTE_CMD"
        fi
    else
        ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$h" "$REMOTE_CMD"
    fi
}

# run_parallel FUNC HOST...  (at most MAX_PARALLEL at once)
run_parallel() {
    local fn="$1" n=0 h
    shift
    for h in "$@"; do
        "$fn" "$h" &
        n=$((n + 1))
        [ $((n % MAX_PARALLEL)) -eq 0 ] && wait
    done
    wait
}

marker()      { sed -n "s/^@@$2=//p" "$1" 2>/dev/null | head -n 1; }
count_lines() { grep -c "^@@$2 " "$1" 2>/dev/null; }
finished()    { grep -q '^@@END$' "$1" 2>/dev/null; }

job_probe() {
    ssh_run "$1" < "$TMP/probe.sh" > "$TMP/out/$1.probe" 2> "$TMP/out/$1.probe.err"
}

# Prints: ok | auth | hostkey | sudo | down
classify_probe() {
    local out="$TMP/out/$1.probe" err="$TMP/out/$1.probe.err"
    if grep -q '^@@PROBE_OK' "$out" 2>/dev/null; then
        echo ok
    elif grep -qE 'HOST IDENTIFICATION HAS CHANGED|Host key verification failed' "$err" 2>/dev/null; then
        echo hostkey
    elif grep -q '^sudo:' "$err" 2>/dev/null; then
        echo sudo
    elif grep -qiE 'permission denied|too many authentication failures|no more authentication methods' "$err" 2>/dev/null; then
        echo auth
    else
        echo down
    fi
}

probe_reason() {
    local r
    r="$(grep -v '^[[:space:]]*$' "$TMP/out/$1.probe.err" 2>/dev/null | tail -n 1 | tr -d '\r')"
    printf '%s' "${r:-no response}"
}

# ----------------------------------------------------------------------------
# Phase 1: reachability and authentication
# ----------------------------------------------------------------------------
header "Connecting to ${#HOSTS[@]} host(s) as $SSH_USER (timeout ${CONNECT_TIMEOUT}s)"

LIVE=()       # hosts we can work on
SKIPPED=()    # hosts we cannot work on
SKIP_WHY=()   # matching reasons
AUTH_TODO=()  # hosts that need a password

skip_host() { SKIPPED+=("$1"); SKIP_WHY+=("$2"); }

sort_probe_results() {  # HOST...  -> fills LIVE / SKIPPED / AUTH_TODO
    local h
    AUTH_TODO=()
    for h in "$@"; do
        case "$(classify_probe "$h")" in
            ok)      LIVE+=("$h")
                     printf '  %-40s %sreachable%s\n' "$h" "$C_GRN" "$C_OFF" ;;
            auth)    AUTH_TODO+=("$h") ;;
            hostkey) skip_host "$h" "SSH host key changed or not verifiable"
                     printf '  %-40s %shost key problem%s\n' "$h" "$C_RED" "$C_OFF" ;;
            sudo)    skip_host "$h" "sudo needs a password for $SSH_USER"
                     printf '  %-40s %ssudo needs a password%s\n' "$h" "$C_RED" "$C_OFF" ;;
            *)       skip_host "$h" "unreachable: $(probe_reason "$h")"
                     printf '  %-40s %sunreachable%s (%s)\n' "$h" "$C_RED" "$C_OFF" "$(probe_reason "$h")" ;;
        esac
    done
}

if [ "$FORCE_PASSWORD" = "1" ]; then
    AUTH_TODO=("${HOSTS[@]}")
else
    for h in "${HOSTS[@]}"; do echo key > "$TMP/mode/$h"; done
    run_parallel job_probe "${HOSTS[@]}"
    sort_probe_results "${HOSTS[@]}"
fi

while [ "${#AUTH_TODO[@]}" -gt 0 ]; do
    if ! pick_password_method; then
        info "Password login needs OpenSSH 8.4 or newer, or sshpass. Neither was found."
        for h in "${AUTH_TODO[@]}"; do skip_host "$h" "key rejected, password login not available"; done
        break
    fi
    printf '\n%sPassword needed for:%s %s\n' "$C_YEL" "$C_OFF" "${AUTH_TODO[*]}"
    printf 'SSH password for %s (leave empty to skip these hosts): ' "$SSH_USER"
    pw=""
    IFS= read -r -s pw || pw=""
    printf '\n'
    if [ -z "$pw" ]; then
        for h in "${AUTH_TODO[@]}"; do skip_host "$h" "authentication failed, skipped by user"; done
        break
    fi
    TRY=("${AUTH_TODO[@]}")
    for h in "${TRY[@]}"; do
        echo pass > "$TMP/mode/$h"
        set_host_password "$h" "$pw"
    done
    pw=""
    run_parallel job_probe "${TRY[@]}"
    sort_probe_results "${TRY[@]}"
    if [ "${#AUTH_TODO[@]}" -gt 0 ]; then
        printf '%sPassword rejected by:%s %s\n' "$C_RED" "$C_OFF" "${AUTH_TODO[*]}"
    fi
done

# ----------------------------------------------------------------------------
# Phase 2: apt update (always) and list of pending packages
# ----------------------------------------------------------------------------
TO_UPGRADE=()
TOTAL_PENDING=0

job_update() {
    ssh_run "$1" < "$TMP/update.sh" > "$LOG_DIR/$1.update.log" 2>&1
    printf '  %-40s update finished\n' "$1"
}

print_pkgs() {  # file marker
    grep "^@@$2 " "$1" | awk '{
        printf "      %-42s %s -> %s%s\n", $2, $3, $4, ($5 == "security" ? "   [security]" : "")
    }'
}

if [ "${#LIVE[@]}" -gt 0 ]; then
    header "Running apt-get update on ${#LIVE[@]} host(s)"
    run_parallel job_update "${LIVE[@]}"

    header "Pending patches per host"
    for h in "${LIVE[@]}"; do
        f="$LOG_DIR/$h.update.log"
        if ! finished "$f"; then
            printf '%s%s%s  %sUPDATE DID NOT FINISH%s (see %s)\n' "$C_BLD" "$h" "$C_OFF" "$C_RED" "$C_OFF" "$f"
            echo "update did not finish" > "$TMP/out/$h.updfail"
            continue
        fi
        os="$(marker "$f" OS)"
        n="$(count_lines "$f" PKG)"
        sec="$(grep -c '^@@PKG .* security$' "$f")"
        total="$(marker "$f" UPGRADABLE_TOTAL)"
        echo "$n" > "$TMP/out/$h.pending"
        TOTAL_PENDING=$((TOTAL_PENDING + n))
        if [ "$n" -gt 0 ]; then
            TO_UPGRADE+=("$h")
            printf '%s%s%s  (%s)  %s%s pending%s, %s security\n' "$C_BLD" "$h" "$C_OFF" "$os" "$C_YEL" "$n" "$C_OFF" "$sec"
            print_pkgs "$f" PKG
        else
            printf '%s%s%s  (%s)  %sup to date%s\n' "$C_BLD" "$h" "$C_OFF" "$os" "$C_GRN" "$C_OFF"
        fi
        if is_number "$total" && [ "$total" -gt "$n" ]; then
            printf '      %snote:%s %s more package(s) are upgradable but held, phased or kept back by apt\n' \
                "$C_YEL" "$C_OFF" "$((total - n))"
        fi
        if [ "$(marker "$f" UPDATE_RC)" != "0" ] || [ "$(count_lines "$f" UPDATE_MSG)" -gt 0 ]; then
            printf '      %sapt-get update reported problems, the list may be incomplete:%s\n' "$C_RED" "$C_OFF"
            grep '^@@UPDATE_MSG ' "$f" | sed 's/^@@UPDATE_MSG /        /' | head -n 5
        fi
        if [ "$(marker "$f" SIM_RC)" != "0" ]; then
            printf '      %sapt could not calculate the upgrade (broken packages?), see %s%s\n' "$C_RED" "$f" "$C_OFF"
        fi
        if [ "$(marker "$f" REBOOT)" = "1" ]; then
            printf '      %snote:%s a reboot is already pending on this host\n' "$C_YEL" "$C_OFF"
        fi
    done
fi

# ----------------------------------------------------------------------------
# Phase 3: upgrade (strict yes/no) and verification
# ----------------------------------------------------------------------------
UPGRADED=()

job_upgrade() {
    ssh_run "$1" < "$TMP/upgrade.sh" > "$LOG_DIR/$1.upgrade.log" 2>&1
    printf '  %-40s upgrade finished\n' "$1"
}

if [ "${#TO_UPGRADE[@]}" -gt 0 ]; then
    printf '\n%s package(s) pending on %s host(s): %s\n' "$TOTAL_PENDING" "${#TO_UPGRADE[@]}" "${TO_UPGRADE[*]}"
    if ask_yes_no "Run apt upgrade on these ${#TO_UPGRADE[@]} host(s) now?"; then
        header "Upgrading ${#TO_UPGRADE[@]} host(s), this can take a while"
        run_parallel job_upgrade "${TO_UPGRADE[@]}"
        UPGRADED=("${TO_UPGRADE[@]}")

        header "Verification"
        for h in "${UPGRADED[@]}"; do
            f="$LOG_DIR/$h.upgrade.log"
            problems=""
            if ! finished "$f"; then
                problems="connection lost or upgrade did not finish"
            else
                rc="$(marker "$f" UPGRADE_RC)"
                left="$(count_lines "$f" LEFT)"
                [ "$rc" != "0" ] && problems="$problems; apt-get upgrade exit code $rc"
                [ "$(marker "$f" AUDIT_BAD)" != "0" ] && problems="$problems; dpkg reports half-installed packages"
                [ "$(marker "$f" CHECK_RC)" != "0" ] && problems="$problems; apt-get check reports broken dependencies"
                [ "$left" -gt 0 ] && problems="$problems; $left package(s) still not installed"
                problems="${problems#; }"
            fi
            if [ -z "$problems" ]; then
                printf '%s%s%s  %sOK%s  all %s package(s) installed\n' \
                    "$C_BLD" "$h" "$C_OFF" "$C_GRN" "$C_OFF" "$(cat "$TMP/out/$h.pending")"
                echo ok > "$TMP/out/$h.verdict"
            else
                printf '%s%s  FAILED: %s%s\n' "$C_RED" "$h" "$problems" "$C_OFF"
                print_pkgs "$f" LEFT
                grep -E '^(E:|dpkg: error)' "$f" | tail -n 5 | sed 's/^/      /'
                printf '      full log: %s\n' "$f"
                echo "$problems" > "$TMP/out/$h.verdict"
            fi
        done
    else
        info "Upgrade skipped."
    fi
elif [ "${#LIVE[@]}" -gt 0 ]; then
    printf '\n%sNothing to upgrade.%s\n' "$C_GRN" "$C_OFF"
fi

# ----------------------------------------------------------------------------
# Phase 4: reboot (strict yes/no)
# ----------------------------------------------------------------------------
latest_log() {  # newest finished log for a host
    if finished "$LOG_DIR/$1.upgrade.log"; then
        printf '%s' "$LOG_DIR/$1.upgrade.log"
    else
        printf '%s' "$LOG_DIR/$1.update.log"
    fi
}

NEED_REBOOT=()
for h in ${LIVE[@]+"${LIVE[@]}"}; do
    [ "$(marker "$(latest_log "$h")" REBOOT)" = "1" ] && NEED_REBOOT+=("$h")
done

DO_REBOOT=()
if [ "${#NEED_REBOOT[@]}" -gt 0 ]; then
    header "Reboot required"
    for h in "${NEED_REBOOT[@]}"; do
        pkgs="$(grep '^@@REBOOT_PKG ' "$(latest_log "$h")" | sed 's/^@@REBOOT_PKG //' | tr '\n' ' ')"
        printf '  %s%-40s%s %s\n' "$C_YEL" "$h" "$C_OFF" "${pkgs:+because of: $pkgs}"
    done
    if [ "${#NEED_REBOOT[@]}" -eq 1 ]; then
        ask_yes_no "Reboot ${NEED_REBOOT[0]} now?" && DO_REBOOT=("${NEED_REBOOT[@]}")
    elif ask_yes_no "Reboot ALL ${#NEED_REBOOT[@]} hosts now, at the same time?"; then
        DO_REBOOT=("${NEED_REBOOT[@]}")
    elif ask_yes_no "Choose host by host instead?"; then
        for h in "${NEED_REBOOT[@]}"; do
            ask_yes_no "Reboot $h now?" && DO_REBOOT+=("$h")
        done
    fi
fi

job_reboot() {
    ssh_run "$1" < "$TMP/reboot.sh" > "$TMP/out/$1.reboot" 2>&1
}

if [ "${#DO_REBOOT[@]}" -gt 0 ]; then
    header "Rebooting ${#DO_REBOOT[@]} host(s)"
    run_parallel job_reboot "${DO_REBOOT[@]}"
    WAITING=()
    for h in "${DO_REBOOT[@]}"; do
        if grep -q '^@@REBOOT_SENT' "$TMP/out/$h.reboot" 2>/dev/null; then
            printf '  %-40s reboot command sent\n' "$h"
            marker "$(latest_log "$h")" BOOTID > "$TMP/out/$h.bootid"
            echo sent > "$TMP/out/$h.rebooted"
            WAITING+=("$h")
        else
            printf '  %s%-40s reboot command FAILED%s\n' "$C_RED" "$h" "$C_OFF"
            echo failed > "$TMP/out/$h.rebooted"
        fi
    done

    if [ "${#WAITING[@]}" -gt 0 ] && [ "$REBOOT_WAIT" -gt 0 ]; then
        info "Waiting up to ${REBOOT_WAIT}s for the host(s) to come back..."
        deadline=$((SECONDS + REBOOT_WAIT))
        while [ "${#WAITING[@]}" -gt 0 ] && [ "$SECONDS" -lt "$deadline" ]; do
            sleep 10
            run_parallel job_probe "${WAITING[@]}"
            STILL=()
            for h in "${WAITING[@]}"; do
                newid="$(marker "$TMP/out/$h.probe" BOOTID)"
                if [ -n "$newid" ] && [ "$newid" != "$(cat "$TMP/out/$h.bootid")" ]; then
                    printf '  %-40s %sback up%s, kernel %s\n' "$h" "$C_GRN" "$C_OFF" "$(marker "$TMP/out/$h.probe" KERNEL)"
                    echo back > "$TMP/out/$h.rebooted"
                else
                    STILL+=("$h")
                fi
            done
            WAITING=(${STILL[@]+"${STILL[@]}"})
        done
        for h in ${WAITING[@]+"${WAITING[@]}"}; do
            printf '  %s%-40s NOT BACK after %ss%s\n' "$C_RED" "$h" "$REBOOT_WAIT" "$C_OFF"
            echo timeout > "$TMP/out/$h.rebooted"
        done
    fi
fi

# ----------------------------------------------------------------------------
# Summary
# ----------------------------------------------------------------------------
header "Summary"
EXIT_CODE=0
printf '%s%-40s %-10s %-22s %s%s\n' "$C_BLD" "HOST" "PENDING" "UPGRADE" "REBOOT" "$C_OFF"

for h in ${LIVE[@]+"${LIVE[@]}"}; do
    if [ -f "$TMP/out/$h.updfail" ]; then
        printf '%s%-40s %-10s %-22s %s%s\n' "$C_RED" "$h" "?" "update failed" "-" "$C_OFF"
        EXIT_CODE=1
        continue
    fi
    pending="$(cat "$TMP/out/$h.pending" 2>/dev/null)"
    color="$C_GRN"
    if [ -f "$TMP/out/$h.verdict" ]; then
        if [ "$(cat "$TMP/out/$h.verdict")" = "ok" ]; then
            up="installed"
        else
            up="FAILED"; color="$C_RED"; EXIT_CODE=1
        fi
    elif [ "${pending:-0}" -gt 0 ]; then
        up="skipped"; color="$C_YEL"
    else
        up="nothing to do"
    fi
    case "$(cat "$TMP/out/$h.rebooted" 2>/dev/null)" in
        back)    rb="rebooted, back up" ;;
        sent)    rb="reboot sent" ;;
        failed)  rb="REBOOT FAILED"; color="$C_RED"; EXIT_CODE=1 ;;
        timeout) rb="NOT BACK YET"; color="$C_RED"; EXIT_CODE=1 ;;
        *)  if host_in_list "$h" ${NEED_REBOOT[@]+"${NEED_REBOOT[@]}"}; then
                rb="required, not done"; [ "$color" = "$C_GRN" ] && color="$C_YEL"
            else
                rb="not needed"
            fi ;;
    esac
    printf '%s%-40s %-10s %-22s %s%s\n' "$color" "$h" "$pending" "$up" "$rb" "$C_OFF"
done

i=0
while [ "$i" -lt "${#SKIPPED[@]}" ]; do
    printf '%s%-40s %s%s\n' "$C_RED" "${SKIPPED[$i]}" "${SKIP_WHY[$i]}" "$C_OFF"
    EXIT_CODE=1
    i=$((i + 1))
done

printf '\nLogs: %s\n' "$LOG_DIR"
exit "$EXIT_CODE"

# Version: v1
