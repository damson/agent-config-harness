#!/usr/bin/env bash
#
# AI Setup — Global Environment Configuration
#
# Links the centralised configs (user-dev/*) into the locations Claude, Cursor,
# and other agents expect, plus wires every skill under user-dev/skills/ into
# ~/.claude/skills/. Reports (but never installs) the third-party skill bundles
# registered in config/external-skills.conf. Also installs git aliases
# (spull/scommit) and a pre-push hook that blocks direct pushes to main and
# develop on this repo.
#
# Idempotent: safe to re-run.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "$SCRIPT_DIR/../lib/common.sh"

LOG_FILE="$REPO_ROOT/SETUP_LOG.md"

log_info "Starting AI Setup..."

# Link a file into place without destroying an adopter's existing config.
# A regular file at the destination is someone's real content: move it aside to
# a timestamped backup and say so. A symlink (whoever it points at) is just a
# previous wiring — replace it silently, as re-runs always have.
# A symlink into a DIFFERENT repo means this machine's live config is a
# consumer repo vendoring the harness. Repointing it here would silently swap
# real config for the shipped example templates — the run must be made from
# that repo instead (its own `just setup` is also the recovery).
# Ownership is judged on RESOLVED paths: readlink returns the stored string,
# which would let `$REPO_ROOT/../elsewhere` wear an owned prefix and would
# make an owned-but-relative target look foreign. Absolutize against the
# link's own directory and canonicalize the parent where it exists; a target
# whose parent is gone is judged as stored (and its dot-dots refused below).
resolve_link_target() {
    local dest="$1" target dir
    target="$(readlink "$dest")"
    case "$target" in
        /*) : ;;
        *) target="$(dirname "$dest")/$target" ;;
    esac
    if dir="$(cd "$(dirname "$target")" 2>/dev/null && pwd -P)"; then
        printf '%s/%s' "$dir" "$(basename "$target")"
    else
        printf '%s' "$target"
    fi
}

OWNED_REPO_ROOT="$(cd "$REPO_ROOT" && pwd -P)"
OWNED_HARNESS_ROOT="$(cd "$HARNESS_ROOT" && pwd -P)"

# link_is_owned <path> — true when <path> is a symlink whose RESOLVED target
# lies inside a tree this run owns. The single ownership predicate: every
# caller that decides whether it may write over, or delete, a link asks this,
# so the write path and the prune path can no longer disagree about what
# "ours" means.
link_is_owned() {
    local dest="$1" current
    [ -L "$dest" ] || return 1
    current="$(resolve_link_target "$dest")"
    case "$current" in
        # Dot-dots that survived resolution mean ownership cannot be proven.
        *"/../"*|*"/..") return 1 ;;
        "$OWNED_REPO_ROOT"/*|"$OWNED_HARNESS_ROOT"/*) return 0 ;;
    esac
    return 1
}

refuse_foreign_link() {
    local dest="$1" current
    [ -L "$dest" ] || return 0
    # Not `link_is_owned "$dest" && return 0`: when the test is false the
    # AND-list is what fails, and it would take the script down under set -e.
    if link_is_owned "$dest"; then return 0; fi
    current="$(resolve_link_target "$dest")"
    [ "${AGENT_SETUP_FORCE:-}" = "1" ] || log_error \
"$dest already links outside this repo ($current) — another config repo owns it.
Run 'just setup' from that repo, or re-run with AGENT_SETUP_FORCE=1 to take over."
}

# True when the two paths name the same directory entry, which is what
# ~/workspace/<domain> linking into this repo produces. Writing there would
# back the source away, or, where the source is itself a symlink, replace it
# with a link to itself. The entries are compared, not what they resolve to:
# a link that merely points at the source is a different entry and is
# rewritten as usual.
same_entry() {
    local a="$1" b="$2" adir bdir
    adir=$(cd "${a%/*}" 2>/dev/null && pwd -P) || adir=""
    bdir=$(cd "${b%/*}" 2>/dev/null && pwd -P) || bdir=""
    [ -n "$adir" ] && [ "$adir/${a##*/}" = "$bdir/${b##*/}" ]
}

# A skip hides nothing except one case: a source that is a link out of this
# repo, which the foreign-link refusal would otherwise have reported. An `if`
# with no else returns 0, so a caller under `set -e` is safe.
warn_if_foreign_source() {
    if [ -L "$1" ] && ! link_is_owned "$1"; then
        log_warn "$1 is this repo's own file and links outside it; left as it is"
    fi
}

link_file() {
    local src="$1" dest="$2" backup
    # `-ef` as well, which catches a hard link to the source under another
    # name: the entries differ there, and backing one up is not this script's
    # business either.
    if same_entry "$src" "$dest" || { [ ! -L "$dest" ] && [ "$src" -ef "$dest" ]; }; then
        warn_if_foreign_source "$src"
        return 0
    fi
    if [ -e "$dest" ] && [ ! -L "$dest" ]; then
        backup="$dest.bak.$(date '+%Y%m%d-%H%M%S')"
        mv "$dest" "$backup"
        log_warn "Existing $dest moved to $backup"
    fi
    refuse_foreign_link "$dest"
    # -n: a link already at the destination can point at a directory, and
    # without it `ln` writes inside that directory instead of replacing it.
    ln -sfn "$src" "$dest"
}

# Link only where nothing of the user's is in the way: an absent path, or a
# link this repo already owns. Anything else is reported and left alone, which
# is the rule for a place setup does not own (an alias folder, $HOME itself),
# where link_file's backup would move the user's own file aside.
link_if_free() {
    local src="$1" dest="$2"
    # An alias folder can link into this repo too, and then the destination is
    # the source: the ownership test below passes, because the source resolves
    # inside the repo, and `ln` would replace it with a link to itself.
    if same_entry "$src" "$dest"; then
        warn_if_foreign_source "$src"
        return 0
    fi
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        if ! link_is_owned "$dest"; then
            log_warn "$dest is not this repo's; left as it is"
            return 0
        fi
    fi
    ln -sfn "$src" "$dest"
}

# ── 1. Global links (user-dev = developer, user-pers = personal identity) ──
mkdir -p "$HOME/.claude"

link_file "$REPO_ROOT/user-dev/CLAUDE.md"      "$HOME/.claude/CLAUDE.md"
link_file "$REPO_ROOT/user-dev/preferences.md" "$HOME/.claude/preferences.md"
link_file "$REPO_ROOT/user-dev/statusline.sh"  "$HOME/.claude/statusline.sh"
chmod +x "$REPO_ROOT/user-dev/statusline.sh"
log_ok "Linked user-dev/* into ~/.claude/"

link_file "$REPO_ROOT/user-pers/user_tone_of_voice.md"  "$HOME/.claude/user_tone_of_voice.md"
link_file "$REPO_ROOT/user-pers/custom_instructions.md" "$HOME/.claude/custom_instructions.md"
log_ok "Linked user-pers/* into ~/.claude/"

# Merge the statusLine key into ~/.claude/settings.json (preserve existing keys).
SETTINGS="$HOME/.claude/settings.json"
if command -v jq >/dev/null 2>&1; then
    [ -f "$SETTINGS" ] || printf '{}\n' >"$SETTINGS"
    tmp="$(mktemp)"
    jq '.statusLine = {"type":"command","command":"~/.claude/statusline.sh"}' \
        "$SETTINGS" >"$tmp" && mv "$tmp" "$SETTINGS"
    log_ok "Configured statusLine in ~/.claude/settings.json"

    # The SessionStart hook that names a project's domains by its contents,
    # wired only where the config repo says what the domains contain. Any
    # earlier entry for it is replaced, so a rerun or a moved checkout leaves
    # exactly one, and every other hook in the file is kept as it was.
    if [ -f "$REPO_ROOT/config/domain-signals.conf" ]; then
        # %q, so a path holding a space or a quote stays one word in the command
        printf -v hook_cmd 'AGENT_CONFIG_ROOT=%q %q' "$REPO_ROOT" "$HARNESS_ROOT/bin/session-domains.sh"
        tmp="$(mktemp)"
        jq --arg cmd "$hook_cmd" '
            .hooks.SessionStart = (
                [ (.hooks.SessionStart // [])[]
                  | .hooks = [ (.hooks // [])[] | select((.command // "") | contains("session-domains.sh") | not) ]
                  | select((.hooks | length) > 0) ]
                + [ { "hooks": [ { "type": "command", "command": $cmd } ] } ]
            )' "$SETTINGS" >"$tmp" && mv "$tmp" "$SETTINGS"
        log_ok "Wired the domain-detection hook into ~/.claude/settings.json"
    fi
else
    log_info "jq not found — skipped statusLine wiring in settings.json"
fi

# ── 1b. Per-domain layers under ~/workspace/ ──────────────
# A domain's CLAUDE.md auto-loads when the working directory is inside its
# workspace folder. Driven by the registry, so adding a domain needs no edit
# here — only a line in config/domains.conf.
#
# Every top-level file the domain registers is linked beside its CLAUDE.md, so
# a relative link from that CLAUDE.md (to a guide, a gotchas file) resolves at
# the linked path and not only inside this repo. A file under a subfolder
# (`project/CLAUDE.md`) is a mirror of a project's own file, not something the
# layer routes to, and stays unlinked. Each alias folder that is a real
# directory, or absent, gets the same links as the canonical one, so a project
# kept under an alias loads the domain too.
for _domain in $(list_domains); do
    _ws=$(get_domain_workspace "$_domain")          # canonical subdir, e.g. workspace/mobile
    case "$_ws" in workspace/*) ;; *) continue ;; esac   # skip non-workspace domains
    [ -f "$REPO_ROOT/$_ws/CLAUDE.md" ] || continue
    while IFS= read -r _target; do
        case "$_target" in workspace/*) ;; *) continue ;; esac
        _leaf=${_target#workspace/}
        # One level only: a link written for workspace/<domain>/ assumes that
        # depth, and `..` would place the links outside ~/workspace/.
        case "$_leaf" in ""|*/*|..|.) log_warn "skipped $_target: not a folder directly under workspace/"; continue ;; esac
        # The canonical folder is setup's own; an alias folder is where the
        # user keeps projects, so nothing of theirs there is moved.
        if [ "$_target" = "$_ws" ]; then _link=link_file; else _link=link_if_free; fi
        # An alias folder is the user's, so anything there that cannot hold the
        # links is reported rather than touched. An alias folder that is itself
        # a link is not followed, to a directory or not: the links would land
        # in whatever folder it names. (~/workspace being a link is the user's
        # layout, and every folder under it, canonical included, follows it.)
        # A file fails `mkdir -p`, and under `set -e` that would end setup
        # before the docs and skills steps.
        if [ "$_target" != "$_ws" ]; then
            if [ -L "$HOME/workspace/$_leaf" ]; then
                log_warn "$HOME/workspace/$_leaf is a link; left as it is"
                continue
            fi
            if [ -e "$HOME/workspace/$_leaf" ] && [ ! -d "$HOME/workspace/$_leaf" ]; then
                log_warn "$HOME/workspace/$_leaf is not a directory; left as it is"
                continue
            fi
        fi
        mkdir -p "$HOME/workspace/$_leaf"
        "$_link" "$REPO_ROOT/$_ws/CLAUDE.md" "$HOME/workspace/$_leaf/CLAUDE.md"
        while IFS= read -r _f; do
            case "$_f" in ""|CLAUDE.md|*/*) continue ;; esac
            [ -f "$REPO_ROOT/$_ws/$_f" ] || continue
            "$_link" "$REPO_ROOT/$_ws/$_f" "$HOME/workspace/$_leaf/$_f"
        done < <(get_domain_files "$_domain")
        log_ok "Linked $_domain layer → ~/workspace/$_leaf/"
    done < <(get_domain_workspaces "$_domain")
done
unset _domain _ws _target _leaf _f _link

# ── 1c. ~/docs, so the layers' links into docs/ resolve ───
# ~/.claude/ and ~/workspace/<domain>/ sit at the same depth below $HOME as
# user-dev/ and workspace/<domain>/ sit below the repo, so every `../docs/…`
# and `../../docs/…` link in a linked file lands on ~/docs. Anything already at
# ~/docs that is not this repo's link is the user's, and is never moved or
# repointed: it is reported, and those links stay broken.
if [ -d "$REPO_ROOT/docs" ]; then
    if { [ -e "$HOME/docs" ] || [ -L "$HOME/docs" ]; } && ! link_is_owned "$HOME/docs"; then
        log_warn "$HOME/docs exists and is not this repo's link; links from the config into docs/ will not resolve"
    else
        # -n: on a rerun ~/docs is a link to a directory, and without it ln
        # would write a second link inside the repo's docs/
        ln -sfn "$REPO_ROOT/docs" "$HOME/docs"
        log_ok "Linked docs → ~/docs"
    fi
fi

# ── 2. Skills (every directory under user-dev/skills/) ────
mkdir -p "$HOME/.claude/skills"

# Grouped skills (user-dev/skills/<group>/<name>/) link in FLAT, under the leaf
# name — agents look for ~/.claude/skills/<name>/SKILL.md and do not descend.
while IFS= read -r skill_dir; do
    [ -n "$skill_dir" ] || continue
    skill_name=$(basename "$skill_dir")
    refuse_foreign_link "$HOME/.claude/skills/$skill_name"
    ln -sfn "$skill_dir" "$HOME/.claude/skills/$skill_name"
    log_ok "Linked skill: $skill_name"
done < <(list_skill_dirs)

# Prune links left by a skill that was renamed or deleted here. Without this a
# rename leaves the old name behind pointing at a path that no longer exists,
# and the agent still lists it. Only dangling links into a tree this run owns
# are removed; anything pointing elsewhere is the user's own.
#
# Judged with link_is_owned, the same predicate the write path uses. Matching
# readlink's raw string instead, as this loop used to, missed every link that
# resolves into the owned tree without being spelled that way: one stored
# relative, or reaching it through an intermediate symlink. Those are exactly
# the shapes the write path accepts, so the two ends disagreed and a stale
# link survived every run.
for skill_link in "$HOME/.claude/skills"/*; do
    [ -L "$skill_link" ] || continue
    [ -e "$skill_link" ] && continue
    if link_is_owned "$skill_link"; then
        rm -f "$skill_link"
        log_ok "Pruned stale skill link: $(basename "$skill_link")"
    fi
done

# ── 2b. External skills (third-party, vendor-installed) ───
# Reports what is missing and stops there. Setup must stay unattended-safe: the
# installer only prompts on a TTY, and only `just skills-install` installs.
"$SCRIPT_DIR/install-external-skills.sh" </dev/null

# ── 3. Git aliases (stealth pull / stealth commit) ────────
git config --global alias.spull  "!$HARNESS_ROOT/bin/git-stealth.sh pull"
git config --global alias.scommit "!$HARNESS_ROOT/bin/git-stealth.sh commit"
log_ok "Configured git aliases: spull, scommit"

# ── 4. Pre-push guard on this repo (block direct push to main/develop) ─
# Ask git where the hooks live rather than assuming "$REPO_ROOT/.git/hooks":
# inside a worktree .git is a FILE and the hooks sit in the common dir, so the
# hardcoded path matched nothing and the old `[ -d ]` guard skipped the install
# in silence — on a fresh clone set up from a worktree, no guard at all.
if HOOK_DIR="$(git -C "$REPO_ROOT" rev-parse --path-format=absolute --git-path hooks 2>/dev/null)"; then
    mkdir -p "$HOOK_DIR"
    cat >"$HOOK_DIR/pre-push" <<'HOOK_EOF'
#!/usr/bin/env bash
# ai-setup: refuse direct pushes to the protected branches.
# develop integrates feature work; main carries releases. Both land via PR.
while read -r local_ref local_sha remote_ref remote_sha; do
    case "$remote_ref" in
        refs/heads/main|refs/heads/develop)
            echo "✗ Direct pushes to ${remote_ref#refs/heads/} are blocked. Open a PR instead." >&2
            exit 1
            ;;
    esac
done
exit 0
HOOK_EOF
    chmod +x "$HOOK_DIR/pre-push"
    log_ok "Installed pre-push hook (blocks direct push to main/develop)"
else
    log_warn "Not a git repository — skipped the pre-push hook (main/develop are unguarded here)"
fi

# ── 5. Claude Code hooks (opt-in) ─────────────────────────
# We don't auto-install hooks because they modify agent behavior. If the user
# wants the in-session validation loop, they can run:
#   cp <harness>/config/templates/claude-hooks.json .claude/settings.json
# (or merge if .claude/settings.json already exists).
if [ ! -f "$REPO_ROOT/.claude/settings.json" ]; then
    log_info "Optional: enable Claude Code hooks with:"
    # Printed for a human to run, so it has to be a path that exists from where
    # they are. In a consumer repo the template lives under the harness, not
    # under the repo being managed.
    log_info "  cp ${HARNESS_ROOT}/config/templates/claude-hooks.json .claude/settings.json"
fi

# ── 6. Append setup log ───────────────────────────────────
{
    printf '## Setup: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    printf -- '- Machine: %s\n' "$(hostname)"
    printf -- '- Path: %s\n' "$REPO_ROOT"
    printf -- '- Domains: %s\n\n' "$(list_domains | tr '\n' ' ')"
} >> "$LOG_FILE"

log_ok "Setup complete. Run 'just check' to verify."
