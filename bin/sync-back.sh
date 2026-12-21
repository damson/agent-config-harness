#!/usr/bin/env bash
#
# AI Setup — Sync Back
#
# Copies AI config changes from an active project back into the ai-setup repo,
# creates a feature branch, commits, and opens a PR against SYNC_BASE
# (develop unless set; a trunk consumer sets main). Never pushes to a
# protected branch.
#
# Usage:
#   ./bin/sync-back.sh /path/to/active/project
#
# Domain is auto-detected from the project path against config/domains.conf.
# Only files listed for that domain are synced.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "$SCRIPT_DIR/../lib/common.sh"

if [ $# -lt 1 ]; then
    log_error "Usage: $(basename "$0") <project_path>"
fi

PROJECT_PATH="$1"
BASE="${SYNC_BASE:-develop}"
[ -d "$PROJECT_PATH" ] || log_error "Project path not found: $PROJECT_PATH"

# Containment is tested against the project's PHYSICAL path: on macOS a
# /var project reaches the same files as /private/var, and a prefix test
# between the two forms answers "outside" for a link that never left.
PROJECT_ROOT=$(cd "$PROJECT_PATH" && pwd -P)

domain=$(detect_domain "$PROJECT_PATH") || log_error "Could not determine domain for $PROJECT_PATH"
ws=$(get_domain_workspace "$domain")
log_info "Detected domain: $domain (→ $ws)"

# ── Copy a managed file back, where the project's copy is a file at all ──
# A file in the project may be a symlink: into this repo, which is the stealth
# arrangement and needs no copy, or somewhere else entirely. `cp` dereferences,
# so a link is a path by which another file's CONTENT reaches the managed doc
# and the sync pull request. Where the link stays inside the project it is the
# project's own config and is copied; anything else is refused by name.
# copy_file <src_in_project> <dest_in_repo>
#
# 0 when the file was copied, 1 when it was skipped, so the caller can count
# what actually moved. It owns every skip decision: the loop below used to
# repeat the same three checks before calling, which made all three branches
# here unreachable, and the reasons they print were never printed once.
copy_file() {
    local src_in_project="$1"
    local dest_in_repo="$2"
    local target_inside final
    local source_file="$src_in_project"

    if [ ! -e "$src_in_project" ]; then
        log_warn "skip (not in project): $(basename "$src_in_project")"
        return 1
    fi

    if [ -L "$src_in_project" ]; then
        local target
        target=$(resolve_link_target "$src_in_project")

        # Already points at the managed file: the project reads the repo's copy
        # directly, so there is nothing to carry back.
        if [ "$target" = "$(canonical_entry "$dest_in_repo")" ]; then
            log_info "skip (symlink already up to date): $(basename "$src_in_project")"
            return 1
        fi

        # Otherwise only a link whose chain ENDS at a regular file inside the
        # project may be copied. The end, not this first hop: a link to a
        # neighbour that is itself a link out of the project passes a one-hop
        # test, and `cp` follows the whole chain regardless. A dot-dot that
        # survived resolution means a parent on the way is gone, so containment
        # cannot be proven, and a chain that does not settle is refused too.
        if final=$(resolve_link_chain "$src_in_project"); then
            case "$final" in
                *"/../"*|*"/..") target_inside=0 ;;
                "$PROJECT_ROOT"/*) if [ -f "$final" ]; then target_inside=1; else target_inside=0; fi ;;
                *) target_inside=0 ;;
            esac
        else
            # Fail closed. The kernel normally refuses an over-long or looping
            # chain before this script sees it, which the `-e` test above
            # reports as "not in project"; this arm is what keeps a chain the
            # resolver cannot settle from being copied if it ever gets here.
            final="$target (chain does not settle)"
            target_inside=0
        fi
        if [ "$target_inside" -eq 0 ]; then
            log_warn "skip (symlink leaves the project): $(basename "$src_in_project") → $final"
            return 1
        fi
        source_file="$final"
    fi

    # Read the path that was CHECKED, not the link that was handed in. A link is
    # checked by resolving strings and read by the kernel, and the two agree
    # only as far as the resolution was faithful: a name ending in a newline
    # does not survive a command substitution, and BSD readlink cannot report
    # one at all, so the string is not always the name. Copying the checked path
    # makes that difference harmless, because the worst it can then do is sync a
    # neighbour inside the project rather than anything outside it. For a
    # regular file the two are the same path.
    if cmp -s "$source_file" "$dest_in_repo" 2>/dev/null; then
        log_info "skip (no diff): $(basename "$src_in_project")"
        return 1
    fi

    cp "$source_file" "$dest_in_repo"
    log_ok "synced: $(basename "$src_in_project")"
}

# ── Work in the repo so git commands target the right tree ──
cd "$REPO_ROOT"

# ── Sync each managed file ──
# get_domain_files returns the repo-side (dest) path. get_domain_file_src
# resolves the corresponding project-side filename (handles source>dest mappings).
synced_any=0
while IFS= read -r f; do
    [ -n "$f" ] || continue
    proj_f=$(get_domain_file_src "$domain" "$f")
    src="$PROJECT_PATH/$proj_f"
    dst="$REPO_ROOT/$ws/$f"
    # `if`, not a bare call: a skip answers 1, and under `set -e` a bare call
    # would end the run on the first file that did not need syncing.
    if copy_file "$src" "$dst"; then
        synced_any=1
    fi
done < <(get_domain_files "$domain")

if [ "$synced_any" -eq 0 ]; then
    log_info "Nothing to sync — all files match."
    exit 0
fi

# ── Git flow: branch, commit, PR ──
require git "brew install git"

current_branch=$(git rev-parse --abbrev-ref HEAD)
date_tag=$(date '+%Y-%m-%d')
new_branch="ai-config/sync-${domain}-${date_tag}"

# If branch exists, append a counter
suffix=1
while git show-ref --quiet --verify "refs/heads/$new_branch"; do
    suffix=$((suffix + 1))
    new_branch="ai-config/sync-${domain}-${date_tag}-$suffix"
done

log_info "Creating branch: $new_branch"
git checkout -b "$new_branch"

git add "$ws"
project_name=$(basename "$PROJECT_PATH")
git commit -m "sync: $domain config from $project_name"

log_info "Pushing branch..."
git push -u origin "$new_branch"

# ── PR creation: detect gh vs glab ──
pr_tool=""
if command -v gh >/dev/null 2>&1; then
    log_info "Opening PR via gh..."
    gh pr create --base "$BASE" --head "$new_branch" \
        --title "ai-config: sync $domain from $project_name" \
        --body "Auto-generated by \`just sync\`. Synced files in \`$ws/\` from \`$project_name\`."
    pr_tool="gh"
elif command -v glab >/dev/null 2>&1; then
    log_info "Opening MR via glab..."
    glab mr create --target-branch "$BASE" --source-branch "$new_branch" \
        --title "ai-config: sync $domain from $project_name" \
        --description "Auto-generated by \`just sync\`. Synced files in \`$ws/\` from \`$project_name\`." \
        --fill --yes
    pr_tool="glab"
else
    log_warn "Neither 'gh' nor 'glab' installed. Open the PR manually:"
    printf '  Branch: %s\n  Base: %s\n' "$new_branch" "$BASE"
fi

# ── Post full benchmark as a comment on the new PR/MR ──
# Refresh the synced domain's score first so the comment reflects this PR's state.
# Skip if AI_SETUP_SKIP_EVAL is set or Claude CLI is unavailable (e.g. CI).
if [ -n "$pr_tool" ] && [ "${AI_SETUP_SKIP_EVAL:-0}" != "1" ] && command -v claude >/dev/null 2>&1; then
    log_info "Re-scoring $domain to refresh benchmark..."
    "$HARNESS_ROOT/evals/run-eval.sh" "$domain" || log_warn "Eval failed; comment will use last-known scores."

    comment_body=$(mktemp)
    {
        printf '## Benchmark: full domain scores\n\n'
        printf 'Refreshed after this PR. See `evals/results/` for full findings per domain.\n\n'
        printf '```\n'
        "$HARNESS_ROOT/benchmarks/report.sh"
        printf '```\n'
    } >"$comment_body"

    case "$pr_tool" in
        gh)
            gh pr comment "$new_branch" --body-file "$comment_body" \
                || log_warn "Could not post PR comment."
            ;;
        glab)
            glab mr note "$new_branch" --message "$(cat "$comment_body")" \
                || log_warn "Could not post MR note."
            ;;
    esac
    rm -f "$comment_body"
else
    [ -n "$pr_tool" ] && log_info "Skipping benchmark comment (eval disabled or claude CLI missing)."
fi

log_ok "Returning to $current_branch"
git checkout "$current_branch"
