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
PROJECT_ROOT=$(cd -P "$PROJECT_PATH" && pwd -P && printf x)
PROJECT_ROOT=${PROJECT_ROOT%x}
PROJECT_ROOT=${PROJECT_ROOT%$'\n'}

domain=$(detect_domain "$PROJECT_PATH") || log_error "Could not determine domain for $PROJECT_PATH"
ws=$(get_domain_workspace "$domain")
log_info "Detected domain: $domain (→ $ws)"

# ── Copy a managed file back, where it is the project's own file to copy ──
# A project's copy may be a link, or sit under a linked directory. Anything
# that reads it, `cp` included, follows those links, so each is a path by which
# another file's CONTENT reaches the managed doc and the sync pull request.
# What stays inside the project is the project's own config and is copied;
# anything else is refused by name.
# copy_file <src_in_project> <dest_in_repo>
#
# 0 when the file was copied, 1 when it was skipped for a harmless reason, and
# 2 when it was REFUSED, so the caller can tell "everything already matched"
# from "nothing was allowed through". It owns every skip decision: the loop
# below used to repeat the same three checks before calling, which made all
# three branches here unreachable, and the reasons they print were never
# printed once.
copy_file() {
    local src_in_project="$1"
    local dest_in_repo="$2"
    local target_inside final
    local source_file="$src_in_project"

    # A link that does not resolve fails `-e` as surely as an absent file, and
    # the two mean different things: one is a file this project does not keep,
    # the other is a managed name pointing at nothing. Only the first is
    # harmless, so only the first answers 1.
    if [ -L "$src_in_project" ] && [ ! -e "$src_in_project" ]; then
        log_warn "skip (link does not resolve): $(basename "$src_in_project") → $(readlink "$src_in_project")"
        return 2
    fi

    if [ ! -e "$src_in_project" ]; then
        log_warn "skip (not in project): $(basename "$src_in_project")"
        return 1
    fi

    if [ -L "$src_in_project" ]; then
        # Already points at the managed file: the project reads the repo's copy
        # directly, so there is nothing to carry back.
        if [ "$(resolve_link_target "$src_in_project")" = "$(canonical_entry "$dest_in_repo")" ]; then
            log_info "skip (symlink already up to date): $(basename "$src_in_project")"
            return 1
        fi
    fi

    # Containment is asked of EVERY managed file, not only of one whose final
    # component is a link: a registered name may carry a directory part, and
    # that directory may itself be a link out of the project. Measured: with
    # `.claude` linked at a dotfiles directory, `.claude/settings.json` is a
    # regular file by every test the final component can answer, and its
    # content was published.
    #
    # The chain has to END at a regular file inside the project. The end, not
    # the first hop: a link to a neighbour that is itself a link out of the
    # project passes a one-hop test, and the kernel follows the whole chain
    # regardless. A dot-dot that survived resolution means a parent on the way
    # is gone, so containment cannot be proven, and a chain that does not
    # settle is refused too.
    if ! final=$(resolve_link_chain "$src_in_project"); then
        # Fail closed. The kernel normally refuses an over-long or looping
        # chain before this script sees it, which the `-e` test above reports
        # as "not in project"; this keeps a chain the resolver cannot settle
        # from being copied if it ever gets here.
        log_warn "skip (link chain does not settle): $(basename "$src_in_project")"
        return 2
    fi
    case "$final" in
        *"/../"*|*"/..") target_inside=0 ;;
        "$PROJECT_ROOT"/*) target_inside=1 ;;
        *) target_inside=0 ;;
    esac
    if [ "$target_inside" -eq 0 ]; then
        log_warn "skip (reaches outside the project): $(basename "$src_in_project") → $final"
        return 2
    fi
    if [ ! -f "$final" ]; then
        log_warn "skip (not a regular file): $(basename "$src_in_project") → $final"
        return 2
    fi
    source_file="$final"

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

    # `set -e` does not reach here: copy_file runs as an `if` condition, so a
    # failed cp would fall through to the success line and the caller would
    # count the file as synced. A missing destination directory in the config
    # repo is the realistic way this happens.
    if ! cp "$source_file" "$dest_in_repo"; then
        # 2, not 1: a file that failed to copy is a file this sync does not
        # carry, and the summary has to say so rather than report a match.
        log_warn "skip (copy failed): $(basename "$src_in_project")"
        return 2
    fi
    log_ok "synced: $(basename "$src_in_project")"
}

# ── Work in the repo so git commands target the right tree ──
cd "$REPO_ROOT"

# ── Sync each managed file ──
# get_domain_files returns the repo-side (dest) path. get_domain_file_src
# resolves the corresponding project-side filename (handles source>dest mappings).
synced_any=0
refused_any=0
while IFS= read -r f; do
    [ -n "$f" ] || continue
    proj_f=$(get_domain_file_src "$domain" "$f")
    src="$PROJECT_PATH/$proj_f"
    dst="$REPO_ROOT/$ws/$f"
    # `if`, not a bare call: a skip answers non-zero, and under `set -e` a bare
    # call would end the run on the first file that did not need syncing.
    if copy_file "$src" "$dst"; then
        synced_any=1
    else
        copy_status=$?
        if [ "$copy_status" -eq 2 ]; then
            refused_any=1
        fi
    fi
done < <(get_domain_files "$domain")

if [ "$synced_any" -eq 0 ]; then
    # A refusal is not a match. Saying "all files match" over a run that copied
    # nothing because everything was refused is the one line a reader would
    # take as an all-clear.
    if [ "$refused_any" -eq 1 ]; then
        log_warn "Nothing synced: every managed file was skipped for a reason above, not because it matched."
    else
        log_info "Nothing to sync — all files match."
    fi
    exit 0
fi

if [ "$refused_any" -eq 1 ]; then
    log_warn "Some managed files were not carried into this sync. Read the skips above."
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
