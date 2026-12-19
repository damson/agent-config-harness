#!/usr/bin/env bash
#
# AI Setup — External Skill Installer
#
# Installs the third-party skill bundles registered in
# config/external-skills.conf. They ship with their own vendor CLI and are not
# vendored into user-dev/skills/ — see docs/external-skills.md.
#
# Usage:
#   ./bin/install-external-skills.sh            # prompt per provider (TTY only)
#   ./bin/install-external-skills.sh --list     # report status, install nothing
#   ./bin/install-external-skills.sh --yes      # install everything missing
#   ./bin/install-external-skills.sh --refresh  # re-run installed providers too
#   ./bin/install-external-skills.sh --lock     # record what is installed, install nothing
#   ./bin/install-external-skills.sh --only <id> [--yes] [--refresh]
#
# Installing is always optional. A provider whose CLI is absent is reported and
# skipped, never treated as a failure — that is the normal state in CI and on a
# fresh machine.
#
# WITHOUT --refresh an installed provider is left alone, which is what makes
# setup cheap to re-run. That is also how a bundle goes stale: the vendor
# installer is never invoked a second time, so it can sit frozen for months
# while upstream moves and still report a tick. --refresh is the way to run it
# again, and --list says how old each install is.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "$SCRIPT_DIR/../lib/common.sh"

mode="prompt"      # prompt | list | yes
only=""
refresh=0          # 1 = act on providers that are already installed

# An install older than this is reported as stale. Age is a proxy for drift and
# not drift itself, so this is a warning, never a failure, and it is overridable
# because a sensible interval is the vendor's business rather than ours.
STALE_DAYS="${EXTERNAL_SKILLS_STALE_DAYS:-30}"
# A nonnumeric value makes `[ "$age" -ge "$STALE_DAYS" ]` error, and because it
# runs as an `if` condition `set -e` does not stop anything: the test reads
# false and every provider reports `installed` for ever. A threshold nobody can
# see is worse than a wrong one, so say so and fall back.
case "$STALE_DAYS" in
    ''|*[!0-9]*)
        log_warn "EXTERNAL_SKILLS_STALE_DAYS='$STALE_DAYS' is not a whole number of days; using 30"
        STALE_DAYS=30 ;;
esac

while [ $# -gt 0 ]; do
    case "$1" in
        --list)  mode="list" ;;
        --yes|-y) mode="yes" ;;
        --refresh) refresh=1 ;;
        --lock)  mode="lock" ;;
        --only)
            shift
            [ $# -gt 0 ] || log_error "--only needs a provider id"
            only="$1"
            ;;
        --help|-h)
            sed -n '2,27p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) log_error "Unknown argument: $1 (try --help)" ;;
    esac
    shift
done

if [ -n "$only" ] && ! external_skill_exists "$only"; then
    log_error "Unknown provider: $only. Registered: $(list_external_skills | tr '\n' ' ')"
fi

# Whole days since <path> was last modified, or nothing if it cannot be read.
# BSD and GNU stat reject each other's flags, and a Linux box with coreutils
# from brew answers to -c, so try both rather than branching on uname.
# The NEWEST mtime at or just inside a path.
#
# A directory's own mtime changes when an entry is added, renamed or removed,
# and NOT when a file inside it is overwritten. An installer that rewrites
# SKILL.md in place therefore leaves the probe directory looking untouched, and
# a bundle refreshed five minutes ago goes on reporting stale for ever. Depth is
# bounded because this runs on every status check and a skills tree can be big,
# and the cost of that bound is worth naming: a refresh that touches only a file
# three or more levels down is invisible here. The directory's own mtime is the
# floor and not a fallback, because removing or renaming an entry moves the
# directory and no file, and a files-only maximum would call that untouched.
newest_epoch() {
    local best entry m
    best=$(mtime_epoch "$1") || best=0
    if [ -d "$1" ]; then
        while IFS= read -r entry; do
            m=$(mtime_epoch "$entry") || continue
            [ "$m" -gt "$best" ] && best=$m
        done <<EOF
$(find "$1" -maxdepth 2 -type f 2>/dev/null)
EOF
    fi
    [ "$best" -gt 0 ] || return 1
    printf '%s\n' "$best"
}

age_days() {
    local m now
    m=$(newest_epoch "$1") || return 1
    now=$(date +%s)
    printf '%s\n' $(( (now - m) / 86400 ))
}

# An epoch second as YYYY-MM-DD. GNU takes -d @, BSD takes -r. GNU is tried
# first for the reason mtime_epoch gives below; BSD rejects -d outright, which
# is a clean miss.
epoch_date() {
    date -d "@$1" +%Y-%m-%d 2>/dev/null || date -r "$1" +%Y-%m-%d 2>/dev/null
}

# A path's mtime in epoch seconds, or nothing.
#
# GNU FIRST, and the order is load-bearing: BSD's `-f` selects an output format
# while GNU's `-f` means --file-system, so `stat -f %m` SUCCEEDS on Linux and
# prints a mount point. Trying BSD first therefore does not fall through on
# Linux, it takes a non-numeric answer and carries on. BSD rejects `-c` as an
# illegal option, so GNU-first fails cleanly in the other direction. The digit
# check is the belt: a wrong answer here reads as a date, and a wrong date is
# exactly the lie the caller exists to prevent.
mtime_epoch() {
    local m
    m=$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null) || return 1
    case "$m" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$m"
}

# The best date a skill directory can offer about itself: what its own
# frontmatter claims, falling back to when it was written. A vendor that stamps
# its skills tells you more than a filesystem can.
#
# The fallback reads `newest_epoch`, not the directory's own mtime, for the
# reason given above it: an installer that rewrites SKILL.md in place leaves
# the directory untouched, so a directory mtime would hold the stamp still
# across a refresh. The lock exists to show a bundle that has stopped moving as
# lines that do not change while their neighbours do, and a stamp that cannot
# move makes a refreshed bundle read exactly like an abandoned one.
skill_stamp() {
    local f="$1/SKILL.md" v m
    if [ -f "$f" ]; then
        # awk, not sed: BSD sed has no \| alternation in a basic regex and
        # fails by matching NOTHING, so every stamp silently became the file's
        # mtime and the lock reported today's date for a two-month-old bundle.
        # The markers wrap the awk program and nothing else: kcov counts every
        # line of a foreign literal as bash that never ran, and no test can
        # move them. `#` opens a comment in awk as well, so they sit inside the
        # quotes; the line that closes the substitution is bash and stays
        # measured, so a regression in the shell around the program still shows.
        v=$(awk '
            # kcov-ignore-start
            /^---$/ { n++; next }
            n == 1 && /^[[:space:]]*(last-updated|version):/ {
                sub(/^[^:]*:[[:space:]]*/, ""); gsub(/["'"'"']/, ""); print; exit }
            # kcov-ignore-end
            ' "$f")
        if [ -n "$v" ]; then
            printf '%s\n' "$v"
            return 0
        fi
    fi
    m=$(newest_epoch "$1") || m=""
    if [ -z "$m" ]; then
        printf 'unknown\n'
        return 0
    fi
    epoch_date "$m"
}

# Record what is installed, so drift is visible as a diff rather than only in a
# status command nobody ran. This is machine-local state committed on purpose,
# the same bargain as the benchmark score snapshots: a bundle that stopped
# moving shows up as lines that do not change while their neighbours do, which
# is the one signal neither a probe nor an age can give.
write_lock() {
    local out="$REPO_ROOT/config/external-skills.lock" body id probe parent s name
    [ -d "$REPO_ROOT/config" ] || { log_warn "no config/ under $REPO_ROOT; lock not written"; return 0; }
    body=$(mktemp)

    while IFS= read -r id; do
        [ -n "$id" ] || continue
        probe=$(get_external_probe "$id")
        if [ -e "$probe" ]; then
            printf 'provider %-46s %s\n' "$id" "$(skill_stamp "$probe")" >>"$body"
        else
            printf 'provider %-46s absent\n' "$id" >>"$body"
        fi
    done < <(list_external_skills)

    # A bundle installs its skills as siblings of its probe path. Symlinked
    # entries belong to the consuming repo and are already tracked in git, so
    # recording them here would duplicate what a diff already shows.
    while IFS= read -r parent; do
        [ -d "$parent" ] || continue
        for s in "$parent"/*/; do
            s="${s%/}"
            [ -d "$s" ] || continue
            [ -L "$s" ] && continue
            # A folder with no SKILL.md is not a skill: another tool's state
            # (a sync bucket, a cache) whose stamp moves on its own schedule.
            [ -f "$s/SKILL.md" ] || continue
            name=$(basename "$s")
            printf 'skill    %-46s %s\n' "$name" "$(skill_stamp "$s")" >>"$body"
        done
    done < <(while IFS= read -r id; do
                 [ -n "$id" ] || continue
                 dirname "$(get_external_probe "$id")"
             done < <(list_external_skills) | LC_ALL=C sort -u)

    {
        printf '# Generated by install-external-skills.sh --lock. Do not edit by hand.\n'
        printf '# Machine-local, committed deliberately: a bundle that has stopped moving\n'
        printf '# shows up here as lines that do not change while their neighbours do.\n'
        printf '# A stamp is the skill'"'"'s own last-updated or version where it has one,\n'
        printf '# otherwise the date of the newest file at or just inside it.\n'
        printf '#\n'
        LC_ALL=C sort -u "$body"
    } > "$out"
    rm -f "$body"
    log_ok "wrote $out ($(grep -cv '^#' "$out") entries)"
}

# status <id> → prints one of: installed | stale | missing | tool-missing
#
# `stale` is still installed: the install path treats it as present unless
# --refresh is given, so a plain `--yes` never starts reinstalling things behind
# the user's back. It exists so that --list stops answering "installed" to a
# question nobody asked, which is whether the bundle is CURRENT.
status_of() {
    local id="$1" probe requires age
    probe=$(get_external_probe "$id")
    requires=$(get_external_requires "$id")
    if [ -e "$probe" ]; then
        age=$(age_days "$probe") || age=""
        if [ -n "$age" ] && [ "$age" -ge "$STALE_DAYS" ]; then
            printf 'stale\n'
        else
            printf 'installed\n'
        fi
    elif ! command -v "$requires" >/dev/null 2>&1; then
        printf 'tool-missing\n'
    else
        printf 'missing\n'
    fi
}

providers=()
while IFS= read -r id; do
    [ -n "$id" ] || continue
    [ -z "$only" ] || [ "$id" = "$only" ] || continue
    providers+=("$id")
done < <(list_external_skills)

# ── --list: report and exit ───────────────────────────────
if [ "$mode" = "lock" ]; then
    write_lock
    exit 0
fi

if [ "$mode" = "list" ]; then
    log_info "── External skills ──"
    for id in "${providers[@]}"; do
        case "$(status_of "$id")" in
            installed)
                log_ok "$id: installed ($(get_external_probe "$id"))" ;;
            stale)
                log_warn "$id: stale — last changed $(age_days "$(get_external_probe "$id")") days ago; refresh with: $(get_external_install "$id")" ;;
            missing)
                log_info "$id: missing — install with: $(get_external_install "$id")" ;;
            tool-missing)
                log_info "$id: '$(get_external_requires "$id")' not on PATH — see $(get_external_docs "$id")" ;;
        esac
    done
    exit 0
fi

# ── No TTY and no --yes: never prompt, never install ──────
# bin/setup.sh calls this path, and setup runs unattended in CI.
if [ "$mode" = "prompt" ] && [ ! -t 0 ]; then
    pending=0
    stale=0
    for id in "${providers[@]}"; do
        case "$(status_of "$id")" in
            missing) pending=$((pending + 1)) ;;
            stale)   stale=$((stale + 1)) ;;
        esac
    done
    if [ "$pending" -gt 0 ]; then
        log_info "$pending external skill provider(s) not installed. Run 'just skills-install' to add them."
    fi
    # Said even when nothing is missing: a stale bundle is invisible precisely
    # because the thing that would have reported it says "installed".
    if [ "$stale" -gt 0 ]; then
        log_warn "$stale external skill provider(s) over $STALE_DAYS days old. Re-run with --refresh to update them."
    fi
    exit 0
fi

# ── Install ───────────────────────────────────────────────
installed=0
for id in "${providers[@]}"; do
    state=$(status_of "$id")
    verb="Install"
    case "$state" in
        installed|stale)
            if [ "$refresh" -eq 0 ]; then
                log_ok "$id: already installed"
                continue
            fi
            # `status_of` only reports tool-missing when the probe is ABSENT,
            # so an installed provider whose CLI has since left PATH arrives
            # here as installed. Running its command would fail and be reported
            # as a broken installer rather than as the missing tool it is.
            if ! command -v "$(get_external_requires "$id")" >/dev/null 2>&1; then
                log_info "$id: '$(get_external_requires "$id")' not on PATH — cannot refresh. See $(get_external_docs "$id")"
                continue
            fi
            # Every registered installer overwrites in place, so re-running one
            # is how a bundle gets current. Nothing here removes a skill the
            # vendor has since retired: that file is in no catalogue any more,
            # so no installer will ever touch it again, and --list cannot see
            # it either. Those are the one case that needs a human.
            verb="Refresh"
            ;;
        tool-missing)
            log_info "$id: '$(get_external_requires "$id")' not on PATH — skipped. See $(get_external_docs "$id")"
            continue
            ;;
    esac

    cmd=$(get_external_install "$id")

    if [ "$mode" = "prompt" ]; then
        printf '%s %s? [y/N] ' "$verb" "$id"
        read -r answer
        case "$answer" in
            [yY]|[yY][eE][sS]) ;;
            *) log_info "$id: skipped"; continue ;;
        esac
    fi

    log_info "$id: running: $cmd"
    if bash -c "$cmd"; then
        log_ok "$id: $([ "$verb" = "Refresh" ] && printf refreshed || printf installed)"
        installed=$((installed + 1))
    else
        # A vendor CLI failing is the vendor's problem, not a setup failure.
        # Report it and carry on so one bad provider cannot block the rest.
        log_warn "$id: install command failed — see $(get_external_docs "$id")"
    fi
done

log_ok "External skills: $installed $([ "$refresh" -eq 1 ] && printf 'installed or refreshed' || printf 'installed') this run."
