#!/usr/bin/env bash
# Install the nvidia-mig sysext on TrueNAS.
#
# Installs nvidia-mig.raw (a lightweight MIG tooling + service sysext) on top
# of whatever NVIDIA driver is already present — it does NOT touch /usr or the
# driver. No reboot required.
#
#   sudo ./install-mig-sysext.sh
#
# The driver is handled by a separate project. To run a newer NVIDIA driver
# than TrueNAS ships (or any specific/legacy/custom one), install it first via
# nvidia-driver-support:
#   https://github.com/truenas-community-sysexts/nvidia-driver-support
# Then run this to layer MIG on top.
#
# The one-liner is get.sh on main, which runs this script from the newest
# release a hardware test approved for the box's TrueNAS train:
#   curl -fsSL https://raw.githubusercontent.com/truenas-community-sysexts/nvidia-mig-support/main/get.sh | sudo bash
#
# MIG support requires a driver new enough to expose it. Anything at or above
# the driver shipped in the latest TrueNAS 25 (major >= 570) is treated as
# MIG-capable; older drivers are refused unless --force.
#
# Usage:
#   sudo ./install-mig-sysext.sh                              # install MIG
#   sudo ./install-mig-sysext.sh --check                      # status probe
#   sudo ./install-mig-sysext.sh --dry-run                    # validate, skip mutations
#   sudo ./install-mig-sysext.sh --release=v42                # pin a release tag
#   sudo ./install-mig-sysext.sh --sysext=/tmp/nvidia-mig.raw # local MIG sysext
#   sudo ./install-mig-sysext.sh --pool=fast
#
# Flags:
#   --sysext=PATH         Local nvidia-mig.raw (skips the download)
#   --release=TAG         Download nvidia-mig.raw from this exact release tag.
#                         With no --release the newest release a hardware test
#                         approved for this box's TrueNAS train is used, and the
#                         install stops if there is none (get.sh, the one-liner,
#                         picks it the same way).
#   --pool=NAME           ZFS pool for persistent storage
#   --persist-path=PATH   Exact directory for persistent storage
#   --force               Bypass the MIG driver-support pre-flight (install
#                         even when the running driver is below major 570)
#   --check               Read-only probe of an existing install. Reports the
#                         state of: NVIDIA driver sysext, MIG sysext
#                         (file/symlink/merge), persist dir, PREINIT entry,
#                         service. Exits 1 on failure.
#   --dry-run             Validate URLs + downloaded sysext but skip every
#                         mutation. Each skipped step is logged as
#                         `[dry-run] would: ...`. Mutually exclusive with --check.
#   -h, --help            Show this help and exit
#
# Pool selection priority: --persist-path > --pool > existing config dir >
# only data pool > interactive prompt (multi-pool) > error (no tty + ambiguous).

set -euo pipefail

REPO="truenas-community-sysexts/nvidia-mig-support"
MIG_ASSET="nvidia-mig.raw"
SYSEXT_DIR="/usr/share/truenas/sysext-extensions"
LIVE_NVIDIA="${SYSEXT_DIR}/nvidia.raw"
STOCK_NVIDIA="$LIVE_NVIDIA"
MIN_DRIVER_MAJOR=570

MIG_SRC=""
RELEASE_TAG=""
POOL_NAME=""
PERSIST_PATH=""
FORCE=false
CHECK_MODE=false
DRY_RUN=false

for arg in "$@"; do
    case "$arg" in
        --sysext=*) MIG_SRC="${arg#*=}" ;;
        --release=*) RELEASE_TAG="${arg#*=}" ;;
        --pool=*) POOL_NAME="${arg#*=}" ;;
        --persist-path=*) PERSIST_PATH="${arg#*=}" ;;
        --force) FORCE=true ;;
        --check) CHECK_MODE=true ;;
        --dry-run) DRY_RUN=true ;;
        -h|--help)
            sed -n '2,53p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "Unknown arg: $arg" >&2; exit 2 ;;
    esac
done

if $CHECK_MODE && $DRY_RUN; then
    echo "ERROR: --check and --dry-run are mutually exclusive" >&2
    exit 2
fi

# Run a command in real mode; print `[dry-run] would: …` in dry-run mode.
# For redirections or compound shell logic, gate manually with
# `if $DRY_RUN; then ... else ... fi`.
#
# The dry-run message goes to stderr so helpers whose stdout is captured don't
# end up with would-be log lines bleeding into their return value.
if_real() {
    if $DRY_RUN; then
        printf '[dry-run] would: %s\n' "$*" >&2
    else
        "$@"
    fi
}

# BEGIN approved-release (a verbatim copy lives in get.sh and in
# scripts/install-mig-sysext.sh, each a self-contained curl|bash script;
# tests/test_release_selection.py fails CI when the copies differ)

# TrueNAS version of this box, read from the middleware. Retried: midclt can
# be briefly unavailable right after boot.
detect_truenas_version() {
    local v i
    for i in 1 2 3; do
        v=$(midclt call system.info 2>/dev/null | python3 -c '
import sys, json
try:
    print(json.load(sys.stdin)["version"])
except Exception:
    pass' 2>/dev/null) || true
        if [ -n "$v" ]; then printf '%s\n' "$v"; return 0; fi
        [ "$i" -lt 3 ] && sleep 1
    done
    return 1
}

# Train key of a TrueNAS version: the major version from 26 on (27.0.0-RC.1
# and 27.1.2 are both train 27), major.minor before that (25.10.7 is 25.10,
# 25.04.2.6 is 25.04). Fails on anything else.
truenas_train_key() {
    local v="$1" major minor
    major="${v%%.*}"
    case "$major" in ''|*[!0-9]*) return 1 ;; esac
    if [ "$major" -ge 26 ]; then
        printf '%s\n' "$major"
        return 0
    fi
    case "$v" in *.*) ;; *) return 1 ;; esac
    minor="${v#*.}"
    minor="${minor%%[!0-9]*}"
    [ -n "$minor" ] || return 1
    printf '%s.%s\n' "$major" "$minor"
}

# Every page of the repo's releases, appended to $1 as one JSON array per
# page. Only a full page can have more behind it; anything else (short page,
# API error object) ends the loop, and the selection reports API errors.
fetch_release_pages() {
    local out="$1" page=1 page_json page_len
    : > "$out"
    while :; do
        page_json=$(curl -sS --max-time 30 "https://api.github.com/repos/${REPO}/releases?per_page=100&page=${page}") \
            || { echo "ERROR: Failed to query GitHub releases" >&2; return 1; }
        printf '%s\n' "$page_json" >> "$out"
        page_len=$(printf '%s' "$page_json" | python3 -c "
import sys, json
try:
    doc = json.load(sys.stdin)
except Exception:
    print(0)
else:
    print(len(doc) if isinstance(doc, list) else 0)
")
        [ "$page_len" -eq 100 ] || break
        page=$((page + 1))
    done
}

# Newest release approved for train $2 on a box running TrueNAS $1, chosen
# from the release pages in $3. Prints its tag; explains on stderr and fails
# when there is none.
select_approved_release() {
    # On stdin, not in -c: sudo's log_subcmds (on in TrueNAS 24.10 to 25.10)
    # kills any command with an argument of 4096 bytes or more.
    VERSION="$1" TRAIN="$2" REPO="$REPO" RELEASES_FILE="$3" python3 - <<'PY'
# BEGIN release-selection (extracted verbatim by tests/test_release_selection.py;
# no line may be exactly PY, which would end the heredoc)
import sys, json, os, re
# RELEASES_FILE holds one JSON array per fetched API page, concatenated.
decoder = json.JSONDecoder()
with open(os.environ['RELEASES_FILE'], encoding='utf-8') as f:
    text = f.read()
data = []
pos = 0
while pos < len(text):
    if text[pos].isspace():
        pos += 1
        continue
    try:
        doc, pos = decoder.raw_decode(text, pos)
    except ValueError:
        print('Failed to parse GitHub API response', file=sys.stderr)
        sys.exit(1)
    if isinstance(doc, dict) and 'message' in doc:
        msg = doc['message']
        if 'rate limit' in msg.lower():
            print('GitHub API rate limit exceeded (60 requests/hour for unauthenticated calls).', file=sys.stderr)
            print('Wait a few minutes and try again.', file=sys.stderr)
        else:
            print(f'GitHub API error: {msg}', file=sys.stderr)
        sys.exit(1)
    elif isinstance(doc, list):
        data.extend(doc)
    else:
        print('Failed to parse GitHub API response', file=sys.stderr)
        sys.exit(1)
if not text.strip():
    print('Failed to parse GitHub API response', file=sys.stderr)
    sys.exit(1)
version = os.environ['VERSION']
train = os.environ['TRAIN']
repo = os.environ.get('REPO', '')
def preview_release(release):
    # This repo's v<N> tags carry no BETA/RC marker (one release serves every
    # train), so this never fires here; it keeps the approval gate below the
    # same expression as in the per-kernel repos (coral, hailo, memryx).
    tu = release.get('tag_name', '').upper()
    return ('-BETA' in tu) or ('-RC' in tu)
# Approval gate. promote.yml writes one verified-train line into the notes
# for each train whose hardware test signed the release off. A release with a
# line for this train is approved here; lines for other trains only are not.
# A full release with no line at all predates per-train sign-off and is
# grandfathered for every train. Nothing else qualifies: there is no fallback
# to an unverified build, on stable or preview boxes.
vt_re = re.compile(r'^[ \t]*<!--\s*verified-train:\s*([^\s>]+?)\s*-->', re.M)
def verified_trains(release):
    return set(vt_re.findall(release.get('body') or ''))
def approved(release):
    trains = verified_trains(release)
    if trains:
        return train in trains
    return not release.get('prerelease') and not preview_release(release)
def published(release):
    return release.get('published_at') or release.get('created_at') or ''
candidates = [r for r in data
              if not r.get('draft')
              and approved(r)]
if not candidates:
    print(f'No release is approved for TrueNAS train {train} yet (this box runs {version}).', file=sys.stderr)
    print('A hardware test on a train approves a release for that train only, and nothing', file=sys.stderr)
    print('unapproved is installed.', file=sys.stderr)
    pending = sorted([r for r in data if not r.get('draft')], key=published, reverse=True)
    if pending:
        print('Newest releases waiting for a hardware test on this train:', file=sys.stderr)
        for r in pending[:5]:
            t = r.get('tag_name', '?')
            mark = ' (prerelease)' if r.get('prerelease') else ''
            print(f'  {t}{mark}', file=sys.stderr)
    # Both labels: the label follows the train's channel in tracked-versions.json,
    # not the box's version (a 27 RC box is on the stable 27 train).
    print('Open hardware tests (each issue title names its train):', file=sys.stderr)
    print(f'  https://github.com/{repo}/issues?q=is%3Aissue+is%3Aopen+label%3Ahardware-test%2Cpreview-hardware-test', file=sys.stderr)
    sys.exit(1)
candidates.sort(key=published, reverse=True)
print(candidates[0]['tag_name'], end='')
# END release-selection
PY
}

# The release to use on this box when none is pinned with --release: the
# newest one approved for its train. Prints the tag.
approved_release_tag() {
    local version train pages tag
    version=$(detect_truenas_version) || {
        echo "ERROR: could not read the TrueNAS version (midclt call system.info)." >&2
        echo "       Run this as root on TrueNAS, or pin a release with --release=TAG." >&2
        return 1
    }
    train=$(truenas_train_key "$version") || {
        echo "ERROR: cannot derive a TrueNAS train from version '${version}'" >&2
        return 1
    }
    pages=$(mktemp) || return 1
    if fetch_release_pages "$pages" && tag=$(select_approved_release "$version" "$train" "$pages"); then
        rm -f "$pages"
        echo "TrueNAS ${version} (train ${train}): newest approved release is ${tag}" >&2
        printf '%s\n' "$tag"
        return 0
    fi
    rm -f "$pages"
    return 1
}
# END approved-release

# Resolve the release to install into RELEASE_TAG (no-op when --release
# pinned one): the newest release a hardware test approved for this box's
# TrueNAS train, never an unapproved one. Callers choose their own severity on
# failure; the selection has already explained why on stderr.
resolve_release_tag() {
    [ -n "$RELEASE_TAG" ] && return 0
    local tag
    tag=$(approved_release_tag) || return 1
    RELEASE_TAG="$tag"
    echo "Resolved release: ${RELEASE_TAG} (newest approved for this TrueNAS train)"
}

# Read the driver version embedded in a sysext .raw via libnvidia-ml.so.X.Y.Z.
read_raw_driver_version() {
    [ -f "$1" ] || return 0
    unsquashfs -l "$1" 2>/dev/null \
        | grep -oE 'libnvidia-ml\.so\.[0-9]+\.[0-9]+\.[0-9]+' \
        | head -1 \
        | sed 's/^libnvidia-ml\.so\.//' || true
}

# --- Resolve persistent storage location ---
# resolve_persist_dir is duplicated verbatim in install-mig-sysext.sh and
# configure-mig.sh. Inline (rather than sourced from a sibling file) so each
# script remains a self-contained curl|bash artifact. Keep these copies in
# sync when changing the function.
resolve_persist_dir() {
    PERSIST_DIR=""
    local d p
    local -a existing=() pools=() choices=()
    local header n i

    if [ -n "${PERSIST_PATH:-}" ]; then
        PERSIST_DIR="$PERSIST_PATH"
        return 0
    fi
    if [ -n "${POOL_NAME:-}" ]; then
        PERSIST_DIR="/mnt/${POOL_NAME}/.config/nvidia-gpu"
        return 0
    fi

    for d in /mnt/*/.config/nvidia-gpu; do
        [ -d "$d" ] && existing+=("$d")
    done

    while IFS= read -r p; do
        [ -n "$p" ] && [ "$p" != "boot-pool" ] && pools+=("$p")
    done < <(zpool list -H -o name 2>/dev/null)

    if [ "${#pools[@]}" -eq 0 ]; then
        echo "ERROR: no data pool found (only boot-pool). Pass --pool=NAME or --persist-path=PATH." >&2
        return 1
    fi

    if [ "${#existing[@]}" -eq 1 ]; then
        PERSIST_DIR="${existing[0]}"
        echo "Using existing nvidia-gpu config: $PERSIST_DIR"
        return 0
    fi
    if [ "${#existing[@]}" -eq 0 ] && [ "${#pools[@]}" -eq 1 ]; then
        PERSIST_DIR="/mnt/${pools[0]}/.config/nvidia-gpu"
        echo "Auto-selected pool: ${pools[0]} → $PERSIST_DIR"
        return 0
    fi

    if [ "${#existing[@]}" -gt 1 ]; then
        header="Found existing nvidia-gpu configs on multiple pools:"
        choices=("${existing[@]}")
    else
        header="No existing nvidia-gpu config. Multiple data pools available:"
        for p in "${pools[@]}"; do
            choices+=("/mnt/${p}/.config/nvidia-gpu")
        done
    fi

    if ! { : </dev/tty; } 2>/dev/null; then
        echo "ERROR: $header" >&2
        echo "       No controlling terminal for prompt. Pass --pool=NAME or --persist-path=PATH." >&2
        return 1
    fi

    echo "$header"
    for i in "${!choices[@]}"; do
        echo "  [$((i+1))] ${choices[$i]}"
    done
    while true; do
        printf "Pick one (1-%d): " "${#choices[@]}"
        read -r n </dev/tty || return 1
        if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#choices[@]}" ]; then
            PERSIST_DIR="${choices[$((n-1))]}"
            echo "Selected: $PERSIST_DIR"
            return 0
        fi
        echo "  Invalid. Enter 1-${#choices[@]}."
    done
}

# --- Read-only check mode ---
# True when every NVIDIA GPU looks like it is still in graphics mode and none
# has MIG enabled. Workstation and Max-Q Edition cards ship that way, and MIG
# can't be enabled until displaymodeselector switches them to compute mode.
# No nvidia-smi query reports the mode, so this reads the PCI class: 0x0300 is a
# VGA controller, 0x0302 (seen on a switched card) a 3D controller. It is a hint,
# so callers only warn. Duplicated verbatim in install-mig-sysext.sh and
# configure-mig.sh; keep the copies in sync.
gpu_in_graphics_mode() {
    local sysfs="${1:-/sys/bus/pci/devices}" smi="${2:-/usr/bin/nvidia-smi}"
    local dev class modes found=false
    for dev in "$sysfs"/*; do
        [ "$(cat "$dev/vendor" 2>/dev/null)" = "0x10de" ] || continue
        class=$(cat "$dev/class" 2>/dev/null || true)
        case "$class" in
            0x0300*) found=true ;;
            0x0302*) return 1 ;;
        esac
    done
    $found || return 1
    modes=$("$smi" --query-gpu=mig.mode.current --format=csv,noheader 2>/dev/null || true)
    ! grep -q '^Enabled' <<< "$modes"
}

do_check() {
    local pass=0 warn=0 fail=0
    local mark_ok="OK" mark_warn="--" mark_fail="!!"
    local -a status_lines=() hint_lines=()

    record_pass() { status_lines+=("  [${mark_ok}] $1"); pass=$((pass+1)); }
    record_warn() {
        status_lines+=("  [${mark_warn}] $1"); warn=$((warn+1))
        [ -n "${2:-}" ] && hint_lines+=("       → $2")
    }
    record_fail() {
        status_lines+=("  [${mark_fail}] $1"); fail=$((fail+1))
        [ -n "${2:-}" ] && hint_lines+=("       → $2")
    }

    echo "=== install-mig-sysext status ==="
    echo ""

    # NVIDIA driver sysext merged — MIG layers on it; without it nothing works.
    # awk reads all of its input: an early-exiting grep -q would SIGPIPE
    # systemd-sysext, and pipefail would turn a match into a failure.
    if systemd-sysext list 2>/dev/null | awk '$1 == "nvidia" {f = 1} END {exit !f}'; then
        record_pass "Sysext 'nvidia' merged into /usr"
    else
        record_fail "Sysext 'nvidia' not merged" \
            "MIG sysext layers on the driver — without it nothing works"
    fi

    # Driver version: gate on running/stock driver >= MIN_DRIVER_MAJOR.
    local sysext_drv=""
    if command -v unsquashfs >/dev/null 2>&1 && [ -f "$LIVE_NVIDIA" ]; then
        sysext_drv=$(read_raw_driver_version "$LIVE_NVIDIA")
    fi
    if [ -n "$sysext_drv" ]; then
        local drv_major=${sysext_drv%%.*}
        if [ "$drv_major" -ge "$MIN_DRIVER_MAJOR" ]; then
            record_pass "Driver ${sysext_drv} >= MIG minimum ${MIN_DRIVER_MAJOR}.x"
        else
            record_fail "Driver ${sysext_drv} < ${MIN_DRIVER_MAJOR}.x (MIG support starts at ${MIN_DRIVER_MAJOR}.x)" \
                "install a newer driver via the nvidia-driver-support repo"
        fi
    else
        record_warn "Could not detect driver version in ${LIVE_NVIDIA}" \
            "unsquashfs missing or sysext file unreadable"
    fi

    # Kernel module loaded.
    if lsmod 2>/dev/null | awk '$1 == "nvidia" {f = 1} END {exit !f}'; then
        record_pass "Kernel module 'nvidia' loaded"
    else
        record_fail "Kernel module 'nvidia' not loaded" \
            "reboot — a fresh install can't load a new module while the old one is in use"
    fi

    # Display mode: only reported when it looks wrong.
    if gpu_in_graphics_mode; then
        record_warn "GPU looks like it is in graphics mode (PCI class VGA); MIG needs compute mode" \
            "Workstation and Max-Q Edition cards: see docs/architecture.md, Workstation Edition one-time setup"
    fi

    # MIG sysext file on persist dir
    if [ -n "${PERSIST_DIR:-}" ] && [ -f "${PERSIST_DIR}/nvidia-mig.raw" ]; then
        record_pass "MIG sysext present at ${PERSIST_DIR}/nvidia-mig.raw"
    elif [ -n "${PERSIST_DIR:-}" ]; then
        record_fail "MIG sysext missing at ${PERSIST_DIR}/nvidia-mig.raw" \
            "re-run install-mig-sysext.sh"
    fi

    # /etc/extensions/ symlink for MIG
    if [ -L /etc/extensions/nvidia-mig.raw ]; then
        local target
        target=$(readlink -f /etc/extensions/nvidia-mig.raw 2>/dev/null || true)
        if [ -n "$target" ] && [ -f "$target" ]; then
            record_pass "/etc/extensions/nvidia-mig.raw symlink resolves to ${target}"
        else
            record_fail "/etc/extensions/nvidia-mig.raw symlink dangling (target missing)" \
                "re-run install — persistent copy was removed"
        fi
    elif [ -f /etc/extensions/nvidia-mig.raw ]; then
        record_warn "/etc/extensions/nvidia-mig.raw is a regular file, not a symlink" \
            "install creates a symlink to the persistent copy — re-run install"
    else
        record_fail "/etc/extensions/nvidia-mig.raw missing" \
            "re-run install"
    fi

    # MIG sysext merged
    if systemd-sysext list 2>/dev/null | awk '$1 == "nvidia-mig" {f = 1} END {exit !f}'; then
        record_pass "MIG sysext 'nvidia-mig' merged into /usr"
    else
        record_fail "MIG sysext 'nvidia-mig' not currently merged" \
            "check 'systemctl status systemd-sysext' or re-run install"
    fi

    # Persist dir
    if [ -n "${PERSIST_DIR:-}" ] && [ -d "${PERSIST_DIR}" ]; then
        record_pass "Persistent config at ${PERSIST_DIR}"
    else
        record_fail "No persistent config under /mnt/*/.config/nvidia-gpu/" \
            "re-run install with --pool=NAME or --persist-path=PATH"
    fi

    # mig.conf (optional — only present if user ran configure-mig)
    if [ -n "${PERSIST_DIR:-}" ] && [ -f "${PERSIST_DIR}/mig.conf" ]; then
        record_pass "MIG profile config at ${PERSIST_DIR}/mig.conf"
    elif [ -n "${PERSIST_DIR:-}" ]; then
        record_warn "No ${PERSIST_DIR}/mig.conf yet" \
            "run 'sudo configure-mig' to set up MIG profiles"
    fi

    # PREINIT entry: the on-pool nvidia-mig-preinit.sh self-heal script.
    if command -v midclt >/dev/null 2>&1; then
        local mig_entry
        mig_entry=$(midclt call initshutdownscript.query 2>/dev/null \
            | python3 -c "
import sys, json
try:
    for s in json.load(sys.stdin):
        haystack = (s.get('command') or '') + ' ' + (s.get('script') or '')
        if 'nvidia-mig-preinit' in haystack:
            print(f\"{s.get('when','?')}|{s.get('enabled','?')}\")
            break
except Exception:
    pass" 2>/dev/null || true)
        if [ -z "$mig_entry" ]; then
            record_fail "No PREINIT entry registered for nvidia-mig-preinit.sh" \
                "re-run install — middleware registration missing"
        else
            local when enabled
            IFS='|' read -r when enabled <<<"$mig_entry"
            if [ "$when" = "PREINIT" ] && [ "$enabled" = "True" ]; then
                record_pass "PREINIT 'nvidia-mig-preinit' registered (PREINIT, enabled)"
            else
                record_warn "PREINIT entry for nvidia-mig-setup state: when=${when}, enabled=${enabled}" \
                    "re-run install to normalize"
            fi
        fi
    else
        record_warn "midclt not available — skipping middleware check" \
            "this script must run on TrueNAS SCALE"
    fi

    # nvidia-mig-setup.service status
    if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files nvidia-mig-setup.service >/dev/null 2>&1; then
        local svc_state
        svc_state=$(systemctl is-active nvidia-mig-setup.service 2>/dev/null || true)
        case "$svc_state" in
            active)
                record_pass "nvidia-mig-setup.service active"
                ;;
            inactive)
                record_warn "nvidia-mig-setup.service inactive" \
                    "service is oneshot — inactive after successful run is normal; check 'systemctl status' for details"
                ;;
            failed)
                record_fail "nvidia-mig-setup.service failed" \
                    "run 'journalctl -u nvidia-mig-setup.service -b' to investigate"
                ;;
            *)
                record_warn "nvidia-mig-setup.service state: ${svc_state:-unknown}"
                ;;
        esac
    else
        record_warn "nvidia-mig-setup.service not found" \
            "MIG sysext provides this unit — it may not be merged"
    fi

    # configure-mig command
    if command -v configure-mig >/dev/null 2>&1; then
        record_pass "configure-mig command available (bundled in nvidia-mig.raw)"
    else
        record_warn "configure-mig command not found in PATH" \
            "nvidia-mig.raw may not be currently merged"
    fi

    # docker.service ordering: nvidia-mig-setup.service declares
    # Before=docker.service so dockerd waits for MIG instance creation before the
    # unless-stopped restart of GPU/MIG containers — otherwise they crash on boot
    # with "device handle from UUID: Not Found". Query the loaded docker config
    # (the Before= edge surfaces symmetrically as docker.service's After=).
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl show docker.service -p After 2>/dev/null | awk '/nvidia-mig-setup.service/ {f = 1} END {exit !f}'; then
            record_pass "docker.service ordered after nvidia-mig-setup.service (GPU apps wait for MIG instances)"
        elif grep -qs 'Before=docker.service' /usr/lib/systemd/system/nvidia-mig-setup.service; then
            record_warn "nvidia-mig-setup.service declares Before=docker.service but it's not loaded yet" \
                "run 'sudo systemctl daemon-reload' (applied automatically on next boot)"
        else
            record_fail "docker.service not ordered after nvidia-mig-setup.service" \
                "GPU/MIG apps may crash on boot (UUID Not Found) — update nvidia-mig.raw and re-run install"
        fi
    fi

    # Apps' NVIDIA toggle (docker.config.nvidia). Empirically the apps
    # subsystem doesn't accept this toggle for some time after boot —
    # we don't know why, but it typically resolves within ~10 min.
    # configure-mig handles the wait automatically; this check just
    # surfaces the current state as a warn (not a fail) so the user
    # knows whether they need to do anything before running configure-mig.
    if command -v midclt >/dev/null 2>&1; then
        local nvidia_toggle uptime_s
        nvidia_toggle=$(midclt call docker.config 2>/dev/null \
            | python3 -c "
import sys, json
try:
    d = json.load(sys.stdin)
    print('true' if d.get('nvidia') else 'false')
except Exception:
    pass" 2>/dev/null)
        uptime_s=$(awk '{print int($1)}' /proc/uptime 2>/dev/null || echo 0)
        if [ "$nvidia_toggle" = "true" ]; then
            record_pass "Apps' NVIDIA toggle is on (docker.config.nvidia=true)"
        elif [ "$nvidia_toggle" = "false" ]; then
            if [ "${uptime_s:-0}" -lt 600 ]; then
                record_warn "Apps' NVIDIA toggle is off (uptime $((uptime_s / 60)) min — subsystem may not accept writes yet)" \
                    "configure-mig will wait for it; or set manually: sudo midclt call docker.update {\"nvidia\": true}"
            else
                record_warn "Apps' NVIDIA toggle is off (docker.config.nvidia=false)" \
                    "configure-mig will set it; or run 'sudo midclt call docker.update {\"nvidia\": true}' manually"
            fi
        else
            record_warn "Could not read docker.config.nvidia" \
                "midclt query returned unexpected output"
        fi
    fi

    echo "Checks: ${pass} pass, ${warn} warn, ${fail} fail"
    echo ""
    printf '%s\n' "${status_lines[@]}"
    if [ "${#hint_lines[@]}" -gt 0 ]; then
        echo ""
        printf '%s\n' "${hint_lines[@]}"
    fi
    [ "$fail" -eq 0 ]
}

# Resolve persist dir up front. In --check mode, swallow errors and continue
# with PERSIST_DIR="" so the check can still report all other items.
if $CHECK_MODE; then
    resolve_persist_dir 2>/dev/null || PERSIST_DIR=""
    do_check
    exit $?
fi

# ─────────────────────────────────────────────────────────────────────────
# Install path begins here.
# ─────────────────────────────────────────────────────────────────────────

command -v unsquashfs >/dev/null 2>&1 || { echo "ERROR: unsquashfs not found (squashfs-tools)" >&2; exit 1; }

[ "$(id -u 2>/dev/null)" = "0" ] || { echo "ERROR: must run as root" >&2; exit 1; }

# --- Pre-flight: driver present and new enough for MIG ---
# MIG layers on the running NVIDIA driver. We don't install or swap it — that's
# the nvidia-driver-support project's job — but MIG only works on a driver new
# enough to expose it (>= the one in the latest TrueNAS 25, major >= 570).
if [ ! -f "$STOCK_NVIDIA" ]; then
    echo "ERROR: $STOCK_NVIDIA not found — TrueNAS doesn't appear to have an NVIDIA sysext." >&2
    echo "       The MIG sysext depends on an NVIDIA driver being present." >&2
    exit 1
fi

DRIVER_VER=$(read_raw_driver_version "$STOCK_NVIDIA")
if [ -z "$DRIVER_VER" ]; then
    echo "WARN: could not detect driver version inside $STOCK_NVIDIA — proceeding (no support gate)."
else
    DRIVER_MAJOR=${DRIVER_VER%%.*}
    echo "NVIDIA driver in $STOCK_NVIDIA: $DRIVER_VER"
    if [ "$DRIVER_MAJOR" -lt "$MIN_DRIVER_MAJOR" ]; then
        echo "" >&2
        echo "ERROR: driver $DRIVER_VER is below the MIG-supported minimum $MIN_DRIVER_MAJOR.x." >&2
        echo "       MIG is only supported on $MIN_DRIVER_MAJOR.x and above (the driver shipped" >&2
        echo "       in the latest TrueNAS 25 and newer)." >&2
        echo "       Install a newer driver first via nvidia-driver-support:" >&2
        echo "         https://github.com/${REPO%/*}/nvidia-driver-support" >&2
        echo "       Or pass --force to install MIG anyway (it likely won't configure)." >&2
        $FORCE || exit 1
        echo "       --force given, continuing anyway." >&2
    fi
fi

# --- Pre-flight: compute mode (warning only) ---
if gpu_in_graphics_mode; then
    echo "" >&2
    echo "WARN: the NVIDIA GPU looks like it is in graphics mode (PCI class VGA)." >&2
    echo "      Workstation and Max-Q Edition cards need a one-time switch to compute" >&2
    echo "      mode before MIG can be enabled. That turns off the card's video outputs," >&2
    echo "      so make sure you have SSH access first. Steps:" >&2
    echo "        docs/architecture.md (Workstation Edition one-time setup) in" >&2
    echo "        https://github.com/truenas-community-sysexts/nvidia-mig-support" >&2
    echo "      GPUs without MIG support (GeForce, for example) can't be switched." >&2
    echo "" >&2
fi

# --- Resolve persist dir + ensure it exists ---
# Validate --persist-path shape: nvidia-mig-setup only finds its config under
# /mnt/*/.config/nvidia-gpu, so any other location silently breaks MIG
# persistence after a reboot or TrueNAS update. Refuse early. --pool resolves
# to this shape automatically.
if [ -n "$PERSIST_PATH" ]; then
    PERSIST_PATH_REAL=$(realpath -m "$PERSIST_PATH" 2>/dev/null || echo "$PERSIST_PATH")
    if [[ ! "$PERSIST_PATH_REAL" =~ ^/mnt/[^/]+/\.config/nvidia-gpu/?$ ]]; then
        echo "ERROR: --persist-path must be /mnt/<pool>/.config/nvidia-gpu (got: ${PERSIST_PATH})" >&2
        echo "  MIG persistence only scans /mnt/*/.config/nvidia-gpu," >&2
        echo "  so any other location silently breaks it after a reboot or update." >&2
        echo "  Pass --pool=<name> instead (it resolves to /mnt/<name>/.config/nvidia-gpu)." >&2
        exit 2
    fi
fi
resolve_persist_dir || exit 1
if_real mkdir -p "$PERSIST_DIR"

# --- Fetch nvidia-mig.raw if not provided ---
# The tag is resolved before anything downloads so the raw, its .sha256
# sidecar, and the PREINIT script staged later all come from one release
# instead of straddling a publish that lands mid-install.
MIG_TMP=""
MIG_NEW=""
# Single cleanup trap for any tempfile we create; armed before the download
# so an interrupt mid-transfer doesn't orphan a multi-MB file in /tmp. It
# also covers the raw staged in PERSIST_DIR before its rename (MIG_NEW); in
# dry-run that only holds the mktemp template, so it is never removed there.
# The `[ -z ] ||` shape matters: `[ -n ] &&` returns 1 when MIG_TMP is empty,
# and under set -e a failing EXIT trap turns a successful --sysext install
# into exit 1. Signals exit explicitly so the script cannot keep running
# against a file the trap just deleted.
cleanup_tmp() {
    [ -z "${MIG_TMP:-}" ] || rm -f "$MIG_TMP"
    $DRY_RUN || [ -z "${MIG_NEW:-}" ] || rm -f "$MIG_NEW"
}
trap cleanup_tmp EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [ -z "$MIG_SRC" ]; then
    resolve_release_tag || {
        echo "ERROR: cannot resolve a release approved for this TrueNAS train; pass --release=TAG to pin one explicitly" >&2
        exit 1
    }
    MIG_URL="https://github.com/${REPO}/releases/download/${RELEASE_TAG}/${MIG_ASSET}"
    # Sidecar first (it is tiny; a missing one fails before the raw transfer).
    # Buffered like MIG_LISTING below, then hash-field compare rather than
    # `sha256sum -c`: the download lands in a mktemp name that can't match the
    # filename recorded in the sidecar. The hex guard keeps a soft-404 HTML
    # page from reading as a mismatch.
    _sidecar=$(curl -fsSL --retry 3 --max-time 30 "${MIG_URL}.sha256") || _sidecar=""
    _expected=$(printf '%s\n' "$_sidecar" | awk '{print $1; exit}')
    if ! [[ "$_expected" =~ ^[0-9a-f]{64}$ ]]; then
        echo "ERROR: no usable ${MIG_ASSET}.sha256 on release ${RELEASE_TAG} (does that release exist and carry the sidecar?)" >&2
        exit 1
    fi
    MIG_TMP=$(mktemp -t nvidia-mig.raw.XXXXXX)
    echo "Downloading ${MIG_URL}"
    curl -fL --retry 3 --connect-timeout 15 -o "$MIG_TMP" "$MIG_URL" \
        || { echo "ERROR: failed to download nvidia-mig.raw" >&2; exit 1; }
    _actual=$(sha256sum "$MIG_TMP" | awk '{print $1}')
    if [ "$_expected" != "$_actual" ]; then
        echo "ERROR: SHA256 mismatch for ${MIG_ASSET}: expected ${_expected}, got ${_actual}" >&2
        exit 1
    fi
    echo "SHA256 verified: ${_actual}"
    MIG_SRC="$MIG_TMP"
fi
[ -f "$MIG_SRC" ] || { echo "ERROR: MIG sysext source not found: $MIG_SRC" >&2; exit 1; }

# --- Sanity-check the MIG sysext contents ---
# Buffer the listing before grep -q — piping unsquashfs into `grep -q`
# SIGPIPEs the producer and trips pipefail's exit propagation.
if ! MIG_LISTING=$(unsquashfs -l "$MIG_SRC" 2>/dev/null); then
    echo "ERROR: unsquashfs -l failed on $MIG_SRC" >&2
    exit 1
fi
if ! grep -q 'extension-release.nvidia-mig' <<< "$MIG_LISTING"; then
    echo "ERROR: $MIG_SRC does not contain extension-release.nvidia-mig" >&2
    exit 1
fi

# ─────────────────────────────────────────────────────────────────────────
# Mutations begin here. Order:
#   1. Stage nvidia-mig.raw in PERSIST_DIR (safe — no system effect yet).
#   2. Symlink both sysexts into /etc/extensions, unmerge + re-merge.
#   3. Register the MIG service PREINIT.
# ─────────────────────────────────────────────────────────────────────────

echo ""
echo "=== Install plan ==="
echo "Persist dir:    $PERSIST_DIR"
echo "MIG sysext:     $MIG_SRC"
echo ""

# Copy the MIG sysext to persistent storage so TrueNAS updates can be survived.
# --sysext may name the persistent copy itself (re-activating it after a major
# TrueNAS upgrade wiped the merge and the /etc/extensions symlink but left the
# pool untouched). cp refuses to copy a file onto itself, and the file is
# already in place, so skip it. -ef compares device + inode, so a symlink or
# hardlink to the persistent copy is caught too, not just the literal path.
if [ "$MIG_SRC" -ef "${PERSIST_DIR}/nvidia-mig.raw" ]; then
    echo "MIG sysext is already the persistent copy at ${PERSIST_DIR}/nvidia-mig.raw; skipping copy."
else
    # On a reinstall the existing raw is the live, loop-mounted image, so it
    # must not be rewritten in place: stage the new one in the same directory
    # and rename it over the old one. The rename is atomic, and the mounted
    # loop device keeps the old inode until the unmerge below. mktemp rather
    # than a fixed name, so the cleanup trap can never be pointed at a
    # --sysext source; dry-run prints the template instead of creating it.
    MIG_NEW="${PERSIST_DIR}/nvidia-mig.raw.XXXXXX"
    $DRY_RUN || MIG_NEW=$(mktemp "$MIG_NEW")
    if_real cp "$MIG_SRC" "$MIG_NEW"
    if_real mv -f "$MIG_NEW" "${PERSIST_DIR}/nvidia-mig.raw"
    MIG_NEW=""
    $DRY_RUN || echo "Copied MIG sysext to ${PERSIST_DIR}/nvidia-mig.raw"
fi

# Ensure /etc/extensions/ symlinks for both sysexts. nvidia.raw is the driver
# already present (stock or installed via nvidia-driver-support); nvidia-mig.raw
# points at the persistent copy.
echo "Ensuring /etc/extensions/ symlinks..."
if_real mkdir -p /etc/extensions
if_real ln -sf "$LIVE_NVIDIA" /etc/extensions/nvidia.raw
if_real ln -sf "${PERSIST_DIR}/nvidia-mig.raw" /etc/extensions/nvidia-mig.raw

# Unmerge + re-merge so the refreshed nvidia-mig.raw is picked up. The driver
# sysext is left untouched (no /usr write, no driver swap). INT/TERM are held
# off across the pair: exiting between them would leave both sysexts unmerged
# (driver userspace gone) until a reboot or a manual merge.
trap '' INT TERM
echo "Unmerging sysext..."
if_real systemd-sysext unmerge
echo "Re-merging sysext..."
if_real systemd-sysext merge
if_real systemctl daemon-reload
trap 'exit 130' INT
trap 'exit 143' TERM

# ─────────────────────────────────────────────────────────────────────────
# Register the MIG service PREINIT via midclt.
# ─────────────────────────────────────────────────────────────────────────
echo ""
echo "Registering PREINIT entry..."

# Idempotent register-or-update for a midclt initshutdownscript command. Match
# against an existing entry whose `command` or `script` contains $1 (the
# match-token); update if found, else create.
register_preinit() {
    local match_token="$1" cmd="$2" comment="$3" timeout="$4"

    local existing_id
    # `match_token` to Python via env to avoid quote injection.
    export MATCH_TOKEN="$match_token"
    existing_id=$(midclt call initshutdownscript.query 2>/dev/null \
        | python3 -c "
import sys, json, os
tok = os.environ['MATCH_TOKEN']
try:
    scripts = json.load(sys.stdin)
    for s in scripts:
        haystack = (s.get('command') or '') + ' ' + (s.get('script') or '')
        if tok in haystack:
            print(s['id'], end='')
            break
except Exception:
    pass
" 2>/dev/null)

    local json
    json="{\"type\": \"COMMAND\", \"command\": \"${cmd}\", \"when\": \"PREINIT\", \"enabled\": true, \"timeout\": ${timeout}, \"comment\": \"${comment}\"}"

    if $DRY_RUN; then
        if [ -n "$existing_id" ]; then
            echo "[dry-run] would: midclt call initshutdownscript.update ${existing_id} '${json}'"
        else
            echo "[dry-run] would: midclt call initshutdownscript.create '${json}'"
        fi
    elif [ -n "$existing_id" ]; then
        echo "  Updating existing entry (id ${existing_id}): ${cmd}"
        midclt call initshutdownscript.update "$existing_id" "$json" >/dev/null \
            || echo "  WARN: PREINIT update failed for ${cmd}"
    else
        echo "  Creating entry: ${cmd}"
        midclt call initshutdownscript.create "$json" >/dev/null \
            || echo "  WARN: PREINIT create failed for ${cmd}"
    fi
}

# Stage nvidia-mig-preinit.sh to $1. A sibling file wins when this script
# runs from a real checkout (developer edits must not be shadowed); piped
# curl|bash runs have no sibling, so they stage the copy bundled inside the
# already-verified raw, which matches the installed sysext exactly. The
# network fetch remains for raws that predate the bundling, pinned to the
# release (--release, or the newest one approved for this TrueNAS train). No
# fallback to main: main's copy is not the one a hardware test approved.
# Honors --dry-run. Returns non-zero if it can't obtain the file.
stage_mig_preinit() {
    local dest="$1" dir url
    # Deliberately not $PWD: when piped, BASH_SOURCE is no file, and a stray
    # nvidia-mig-preinit.sh in the caller's cwd must not override the raw.
    dir=""
    if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
        dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || dir=""
    fi
    if [ -n "$dir" ] && [ -f "${dir}/nvidia-mig-preinit.sh" ]; then
        # Run from the persist dir itself: the sibling is the destination,
        # and cp would refuse to copy it onto itself.
        if [ "${dir}/nvidia-mig-preinit.sh" -ef "$dest" ]; then
            echo "nvidia-mig-preinit.sh is already at ${dest}; skipping copy."
            return 0
        fi
        if_real cp "${dir}/nvidia-mig-preinit.sh" "$dest" || return 1
        return 0
    fi
    # Same buffered-listing idiom as the sanity check above (SIGPIPE).
    if grep -qF 'usr/share/nvidia-mig/nvidia-mig-preinit.sh' <<< "$MIG_LISTING"; then
        if $DRY_RUN; then
            echo "[dry-run] would: extract bundled nvidia-mig-preinit.sh from the raw to ${dest}" >&2
            return 0
        fi
        if unsquashfs -cat "$MIG_SRC" usr/share/nvidia-mig/nvidia-mig-preinit.sh \
            > "${dest}.tmp" 2>/dev/null; then
            mv "${dest}.tmp" "$dest" || return 1
            return 0
        fi
        rm -f "${dest}.tmp"
        echo "WARNING: failed to extract the bundled nvidia-mig-preinit.sh; trying the network" >&2
    fi
    resolve_release_tag || return 1
    if $DRY_RUN; then
        echo "[dry-run] would: fetch nvidia-mig-preinit.sh from release ${RELEASE_TAG} to ${dest}" >&2
        return 0
    fi
    url="https://raw.githubusercontent.com/${REPO}/${RELEASE_TAG}/scripts/nvidia-mig-preinit.sh"
    if curl -fsSL --retry 3 --max-time 60 -o "${dest}.tmp" "$url"; then
        mv "${dest}.tmp" "$dest" || return 1
        return 0
    fi
    rm -f "${dest}.tmp"
    return 1
}

# Stage the self-heal PREINIT onto the data pool so it survives the /usr+/etc
# wipe a major TrueNAS update performs (mirrors the driver's on-pool
# nvidia-preinit-driver.sh). It re-merges the MIG sysext on boot before starting
# the setup service — the older "systemctl start nvidia-mig-setup.service"
# PREINIT assumed the sysext was already merged, which is false after a major
# upgrade wipes the /etc/extensions symlink.
PREINIT_DEST="${PERSIST_DIR}/nvidia-mig-preinit.sh"
echo "Staging self-heal PREINIT to ${PREINIT_DEST}..."
if ! stage_mig_preinit "$PREINIT_DEST"; then
    echo "ERROR: failed to stage nvidia-mig-preinit.sh to ${PREINIT_DEST}" >&2
    echo "  (not found alongside this script or in the raw, and could not be fetched from release ${RELEASE_TAG:-<none>})" >&2
    exit 1
fi
if_real chmod 0755 "$PREINIT_DEST"

# Register the on-pool self-heal script by path. Match token "nvidia-mig" so an
# existing install's older "systemctl start nvidia-mig-setup.service" entry is
# replaced in place, not duplicated. The driver PREINIT (nvidia-preinit-driver.sh)
# does NOT contain "nvidia-mig", so it is unaffected.
register_preinit "nvidia-mig" \
    "$PREINIT_DEST" \
    "Self-heal + start MIG sysext (re-merge after TrueNAS update, then MIG setup)" \
    300

# NOTE on the Apps' NVIDIA toggle (docker.config.nvidia):
#
# We don't touch the docker.config.nvidia toggle here. The current state is
# whatever the user (or a previous uninstall) left it at — typically True on a
# system that's been using GPU apps. If it's False, configure-mig's precheck
# will set it to True before doing anything else.
#
# Hardware testing also showed that immediately after a fresh boot the apps
# subsystem doesn't accept docker.update writes for some time — the call
# returns success but the value doesn't persist. configure-mig's precheck polls
# through that window automatically.

# ─────────────────────────────────────────────────────────────────────────
# Done.
# ─────────────────────────────────────────────────────────────────────────

if $DRY_RUN; then
    echo ""
    echo "=== Dry-run complete; no system changes applied ==="
    echo ""
    echo "URL reachability, sysext sanity, midclt query, and PERSIST_DIR"
    echo "resolution all ran for real. Every mutation was logged as"
    echo "'[dry-run] would: ...' but not executed."
    echo ""
    echo "Re-run without --dry-run to apply."
    exit 0
fi

echo ""
echo "=== Verification ==="
systemd-sysext status || true
echo ""

OK=true
if [ ! -x /usr/bin/nvidia-mig-setup ]; then
    echo "FAIL: /usr/bin/nvidia-mig-setup not found after merge"
    OK=false
else
    echo "OK:   /usr/bin/nvidia-mig-setup present"
fi

if ! systemctl cat nvidia-mig-setup.service >/dev/null 2>&1; then
    echo "FAIL: nvidia-mig-setup.service not loaded"
    OK=false
else
    echo "OK:   nvidia-mig-setup.service loaded"
fi

if [ -x /usr/bin/nvidia-smi ]; then
    DRIVER=$(/usr/bin/nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null || echo unknown)
    echo "OK:   NVIDIA driver available, version ${DRIVER}"
else
    echo "FAIL: /usr/bin/nvidia-smi not available — nvidia sysext may not be merged"
    OK=false
fi

echo ""
if $OK && [ -f "${PERSIST_DIR}/mig.conf" ]; then
    # An existing mig.conf means MIG is already configured — don't send the user
    # to configure-mig (re-running it tears down and recreates instances for no
    # reason). The unmerge/merge above only swaps the tooling sysext; it does not
    # touch live MIG instances or running GPU apps, so MIG keeps working. The
    # self-heal PREINIT re-applies mig.conf on every boot.
    cat <<EOF
=== Install complete — MIG already configured ===

An existing config is present at ${PERSIST_DIR}/mig.conf, so MIG is already
set up — no configuration step is needed. The self-heal PREINIT re-applies it
on every boot (enable MIG, recreate instances).

  nvidia-smi -L                            # verify the current MIG instances
  sudo configure-mig                       # ONLY to change the MIG profile layout

If MIG isn't active right now (e.g. you just rebuilt the driver), re-apply
mig.conf without reconfiguring:

  sudo systemctl restart nvidia-mig-setup.service
EOF
elif $OK; then
    cat <<EOF
=== Install complete — ready to configure NOW (no reboot needed) ===

The NVIDIA driver is still running, so MIG can be set up immediately. The
config helper is bundled in the sysext at /usr/bin/configure-mig:

  sudo configure-mig                       # interactive prompt
  sudo configure-mig --mig=14,14,14,14     # non-interactive

It writes /mnt/<pool>/.config/nvidia-gpu/mig.conf, runs the MIG service,
then assigns MIG devices to catalog apps, or on TrueNAS 25.10.8+ and 27 prints the
settings for a custom app (catalog apps can't use a MIG device there).
EOF
else
    echo "=== Install completed with errors — see FAIL lines above ==="
    exit 1
fi
