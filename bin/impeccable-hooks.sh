#!/usr/bin/env bash
#
# AI Setup: impeccable design hook, per project
#
# The impeccable skill and its design-detector hook install once per machine
# (see install-external-skills.sh): the hook sits in the user's Claude Code
# settings. Whether it fires in a project is that project's own setting,
# hook.enabled in .impeccable/config.json, which `impeccable hooks on` writes.
# The same command removes the per-project entries older impeccable versions
# wrote into .claude/settings.local.json, which would run the detector twice.
# The hook fires by default where no config says otherwise, so this repairs
# those duplicates, and turns an explicit `off` back on only in a project named
# on the command line.
#
# Usage:
#   ./bin/impeccable-hooks.sh                 # every frontend project found (prompts)
#   ./bin/impeccable-hooks.sh --list          # report status, change nothing
#   ./bin/impeccable-hooks.sh --yes           # repair duplicated hooks without prompting
#   ./bin/impeccable-hooks.sh <path> [<path>] # only these projects
#
# IMPECCABLE_CLI overrides the CLI, default the installed skill's launcher.
#
# "Frontend project" is not hardcoded: a domain counts when its own guide tells
# the reader to use impeccable, and projects are its workspace folders under
# $HOME. Adding the rule to another domain's CLAUDE.md brings it in here too.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "$SCRIPT_DIR/../lib/common.sh"

mode="prompt"
paths=()

while [ $# -gt 0 ]; do
    case "$1" in
        --list)   mode="list" ;;
        --yes|-y) mode="yes" ;;
        --help|-h)
            sed -n '2,21p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        -*) log_error "Unknown argument: $1 (try --help)" ;;
        *)  paths+=("$1") ;;
    esac
    shift
done

# ── Which domains want impeccable ─────────────────────────
# Read it from each domain's own guide rather than keeping a second list here.
frontend_domains() {
    local d ws guide
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        ws=$(get_domain_workspace "$d")
        guide="$REPO_ROOT/$ws/CLAUDE.md"
        [ -f "$guide" ] || continue
        grep -qi 'impeccable' "$guide" && printf '%s\n' "$d"
    done < <(list_domains)
}

# ── Candidate projects ────────────────────────────────────
# Every immediate child of ~/<workspace-path> that is a git repo. Registry paths
# are repo-relative (workspace/web-react); the same leaf under $HOME is where the
# real projects live, which is the convention `just setup` already links against.
discover_projects() {
    local d ws proj
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        while IFS= read -r ws; do
            [ -n "$ws" ] || continue
            [ -d "$HOME/$ws" ] || continue
            for proj in "$HOME/$ws"/*/; do
                [ -d "$proj/.git" ] || [ -f "$proj/.git" ] || continue
                printf '%s\n' "${proj%/}"
            done
        done < <(get_domain_workspaces "$d")
    done < <(frontend_domains)
}

# Not IMPECCABLE_BIN: the vendor launcher reads that name as its engine path.
IMPECCABLE_CLI="${IMPECCABLE_CLI:-$HOME/.claude/skills/impeccable/scripts/impeccable}"

# on | off | duplicated | unreadable, read the way the vendor reads it: the
# hook fires by default, config.local.json overrides config.json, and off is
# only an explicit hook.enabled false. Off wins over a leftover entry, since a
# disabled hook does nothing however many entries call it. Duplicated is an
# entry an older version wrote into .claude/settings.local.json, which runs the
# detector a second time next to the user-level hook; only a hook command
# counts, never a permission that happens to name impeccable. -I keeps a
# json.py in the caller's directory from loading.
hook_probe() {
    python3 -I - "$@" <<'PY'
import json, os, sys

def load(path):
    try:
        with open(path) as f:
            return json.load(f)
    except FileNotFoundError:
        return {}

def runs_impeccable(path):
    try:
        settings = load(path)
    except Exception:
        return False
    hooks = settings.get("hooks") if isinstance(settings, dict) else None
    for groups in (hooks or {}).values() if isinstance(hooks, dict) else []:
        for group in groups if isinstance(groups, list) else []:
            entries = group.get("hooks") if isinstance(group, dict) else None
            for entry in entries if isinstance(entries, list) else []:
                if isinstance(entry, dict) and "impeccable" in str(entry.get("command", "")):
                    return True
    return False

def enabled(config):
    hook = config.get("hook") if isinstance(config, dict) else None
    return hook.get("enabled") if isinstance(hook, dict) else None

mode, project = sys.argv[1], sys.argv[2]
if mode == "shared":
    print("yes" if runs_impeccable(os.path.join(project, ".claude/settings.json")) else "no")
    sys.exit()
try:
    local = enabled(load(os.path.join(project, ".impeccable/config.local.json")))
    shared = enabled(load(os.path.join(project, ".impeccable/config.json")))
except Exception:
    print("unreadable")
    sys.exit()
if (local if local is not None else shared) is False:
    print("off")
elif runs_impeccable(os.path.join(project, ".claude/settings.local.json")):
    print("duplicated")
else:
    print("on")
PY
}

hook_state() { hook_probe state "$1"; }

# A committed .claude/settings.json entry runs the detector twice too, and
# `hooks on` leaves team-shared settings alone, so it can only be reported.
shared_entry() { [ "$(hook_probe shared "$1")" = yes ]; }

describe() {
    case "$1" in
        on)         echo "hook on" ;;
        off)        echo "hook off (hook.enabled is false in .impeccable/config.json or config.local.json)" ;;
        duplicated) echo "hook duplicated by a per-project entry in .claude/settings.local.json" ;;
        *)          echo "unreadable .impeccable/config.json or config.local.json" ;;
    esac
}

# Duplicated is always repaired. Off is the project's own choice, so it is
# turned on only in a project named on the command line.
needs_action() {
    case "$1" in
        duplicated) return 0 ;;
        off)        [ "$explicit" -eq 1 ] ;;
        *)          return 1 ;;
    esac
}

# The installed skill's own CLI, so the version is whatever the registry
# pinned. It may still download its engine on first use, checked against the
# checksums the skill ships.
install_hook() {
    local proj="$1"
    log_info "Running 'impeccable hooks on' in $proj"
    ( cd "$proj" && "$IMPECCABLE_CLI" hooks on )
}

require python3 "your system package manager (it reads each project's impeccable config)"

# ── Resolve targets ───────────────────────────────────────
targets=()
explicit=0
if [ "${#paths[@]}" -gt 0 ]; then
    explicit=1
    for p in "${paths[@]}"; do
        [ -d "$p" ] || log_error "Not a directory: $p"
        targets+=("$(cd "$p" && pwd)")
    done
else
    while IFS= read -r p; do
        [ -n "$p" ] && targets+=("$p")
    done < <(discover_projects)
fi

if [ "${#targets[@]}" -eq 0 ]; then
    log_warn "No frontend projects found. Pass a path explicitly, or check that a domain guide mentions impeccable."
    exit 0
fi

report() {
    local proj="$1" state="$2" name
    name=$(basename "$proj")
    if [ "$state" = on ]; then log_ok "$name: $(describe "$state")"; else log_info "$name: $(describe "$state")"; fi
    shared_entry "$proj" && log_warn "$name: .claude/settings.json (committed) also runs the impeccable hook; remove it there"
    return 0
}

# ── --list ────────────────────────────────────────────────
if [ "$mode" = "list" ]; then
    log_info "── impeccable design hook ──"
    for proj in "${targets[@]}"; do
        report "$proj" "$(hook_state "$proj" || echo unreadable)"
    done
    exit 0
fi

if [ ! -x "$IMPECCABLE_CLI" ]; then
    log_warn "impeccable is not installed ($IMPECCABLE_CLI): run 'just skills-install --only impeccable' first."
    exit 0
fi

# Unattended and not --yes: report only, so a script or CI run changes nothing.
if [ "$mode" = "prompt" ] && [ ! -t 0 ]; then
    for proj in "${targets[@]}"; do
        state=$(hook_state "$proj" || echo unreadable)
        needs_action "$state" && log_info "$(basename "$proj"): $(describe "$state"): run 'just impeccable-hooks'"
    done
    exit 0
fi

installed=0
for proj in "${targets[@]}"; do
    state=$(hook_state "$proj" || echo unreadable)
    if ! needs_action "$state"; then
        report "$proj" "$state"
        continue
    fi
    if [ "$mode" = "prompt" ]; then
        printf "%s: %s. Run 'impeccable hooks on' there? It writes .impeccable/config.json and records your consent. [y/N] " \
            "$(basename "$proj")" "$(describe "$state")"
        read -r reply </dev/tty || reply=""
        case "$reply" in [yY]*) ;; *) log_info "skipped $(basename "$proj")"; continue ;; esac
    fi
    if install_hook "$proj"; then
        installed=$((installed + 1))
        # Read it back: hooks on keeps a config.local.json enabled:false, so a
        # project can stay off after a successful run.
        state=$(hook_state "$proj" || echo unreadable)
        if [ "$state" = on ]; then
            log_ok "$(basename "$proj"): hook on"
        else
            log_warn "$(basename "$proj"): still $(describe "$state")"
        fi
    else
        log_warn "$(basename "$proj"): hooks on failed, see the output above"
    fi
done

if [ "$installed" -gt 0 ]; then
    log_info "Run '/impeccable init' once inside a session in each project: it writes the"
    log_info "PRODUCT.md and DESIGN.md brief the skill reads on every later run, and it is a"
    log_info "slash command, so it cannot be scripted from here."
fi
