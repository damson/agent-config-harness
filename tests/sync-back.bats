#!/usr/bin/env bats
#
# Tests for bin/sync-back.sh — detection, no-op behavior, and the full
# branch/commit/push/PR flow. The flow tests run in consumer mode against a
# throwaway git repo with a local bare origin, and stub `gh`/`glab`/`claude`
# on PATH, so nothing touches this checkout or a real remote.

load helpers/common

setup() {
    cd "$REPO_ROOT"
    FIX=""
    # The default-base tests pin main, which a shell exporting SYNC_BASE
    # (as a gitflow consumer's might) would otherwise override.
    unset SYNC_BASE
}

teardown() {
    if [ -n "${FIX:-}" ] && [ -d "$FIX" ]; then
        rm -rf "$FIX"
    fi
}

# Build: a consumer config repo ($CONSUMER, one registered domain `acme`)
# cloned from a local bare origin so push is real, a project dir ($PROJ) whose
# config drifted from the workspace copy, and a stub dir ($STUB) whose `gh` and
# `glab` record their argv instead of reaching a forge. Physical paths (pwd -P)
# because macOS mktemp hands out a symlinked /var path.
make_flow_fixture() {
    FIX=$(cd "$(mktemp -d)" && pwd -P)

    CONSUMER="$FIX/consumer"
    git init -q --bare "$FIX/origin.git"
    git clone -q "$FIX/origin.git" "$CONSUMER"
    git -C "$CONSUMER" config user.email test@example.com
    git -C "$CONSUMER" config user.name test
    mkdir -p "$CONSUMER/config" "$CONSUMER/workspace/acme"
    printf 'acme = workspace/acme : CLAUDE.md\n' > "$CONSUMER/config/domains.conf"
    printf '# Acme\n\n- Old rule.\n' > "$CONSUMER/workspace/acme/CLAUDE.md"
    git -C "$CONSUMER" add -A
    git -C "$CONSUMER" commit -qm init
    git -C "$CONSUMER" push -qu origin HEAD

    PROJ="$FIX/proj/acme"
    mkdir -p "$PROJ"
    printf '# Acme\n\n- New rule.\n' > "$PROJ/CLAUDE.md"

    STUB="$FIX/stub"
    mkdir -p "$STUB"
    printf '#!/bin/sh\necho "$*" >> "%s/gh.args"\n'   "$STUB" > "$STUB/gh"
    printf '#!/bin/sh\necho "$*" >> "%s/glab.args"\n' "$STUB" > "$STUB/glab"
    chmod +x "$STUB/gh" "$STUB/glab"
}

# A curated PATH for tests that need a tool ABSENT: `gh` is preinstalled on the
# CI runner and on developer machines, so no subtractive PATH can hide it.
# Symlink exactly the tools the script and lib/common.sh use into one dir.
make_toolbox() {
    TOOLBOX="$FIX/toolbox"
    mkdir -p "$TOOLBOX"
    local t
    for t in bash sh env dirname basename awk grep sed sort cut wc tr head \
             readlink cmp cp git date mktemp cat rm jq; do
        ln -s "$(command -v "$t")" "$TOOLBOX/$t"
    done
}

@test "sync-back: errors on missing project path" {
    run ./bin/sync-back.sh
    [ "$status" -ne 0 ]
    assert_contains "$output" "Usage"
}

@test "sync-back: errors on nonexistent path" {
    run ./bin/sync-back.sh "/no/such/path/exists/here-xyz"
    [ "$status" -ne 0 ]
    assert_contains "$output" "not found"
}

@test "sync-back: errors on unknown domain" {
    local fake_project
    fake_project=$(mktemp -d)
    mkdir -p "$fake_project/unrelated-domain-xyz"
    run ./bin/sync-back.sh "$fake_project/unrelated-domain-xyz"
    [ "$status" -ne 0 ]
    rm -rf "$fake_project"
}

@test "sync-back: wires a post-PR benchmark comment via gh and glab" {
    # Static check: the script must contain the PR-comment branch for both tools
    # and must honor AI_SETUP_SKIP_EVAL so CI runs don't hit the Claude CLI.
    grep -q 'gh pr comment'    ./bin/sync-back.sh
    grep -q 'glab mr note'     ./bin/sync-back.sh
    grep -q 'AI_SETUP_SKIP_EVAL' ./bin/sync-back.sh
}

@test "sync-back: no-op when files match" {
    # Set up a fake project that mirrors the workspace exactly.
    # mobile domain maps AGENTS.md (project) → project/CLAUDE.md (repo), so the
    # project must have AGENTS.md with the same content as repo's project/CLAUDE.md.
    local tmp fake_project
    tmp=$(mktemp -d)
    fake_project="$tmp/acme-mobile"
    mkdir -p "$fake_project"
    cp "$REPO_ROOT/workspace/mobile/project/CLAUDE.md" "$fake_project/AGENTS.md"
    cp "$REPO_ROOT/workspace/mobile/CLAUDE.md"      "$fake_project/CLAUDE.md"
    cp "$REPO_ROOT/workspace/mobile/.cursorrules"    "$fake_project/.cursorrules"

    run ./bin/sync-back.sh "$fake_project"
    [ "$status" -eq 0 ]
    assert_contains "$output" "Nothing to sync"
    rm -rf "$tmp"
}

@test "sync-back: syncs, branches, commits, pushes and opens the PR via gh" {
    make_flow_fixture
    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "synced: CLAUDE.md"

    # The drifted content was committed on a sync branch that reached the
    # origin. (The working tree is back on the original branch, so the file
    # there deliberately shows the pre-sync content.)
    local branch
    branch=$(git -C "$FIX/origin.git" for-each-ref --format='%(refname:short)' 'refs/heads/ai-config/sync-acme-*')
    [ -n "$branch" ]
    [ "$(git -C "$CONSUMER" show "$branch:workspace/acme/CLAUDE.md")" = "$(cat "$PROJ/CLAUDE.md")" ]

    # The PR went to the stub, against main, and the checkout returned to
    # the original branch with eval explicitly skipped.
    assert_contains "$(cat "$STUB/gh.args")" "pr create --base main --head $branch"
    assert_contains "$output" "Skipping benchmark comment"
    [ "$(git -C "$CONSUMER" branch --show-current)" != "$branch" ]
}

@test "sync-back: appends a counter when today's sync branch already exists" {
    make_flow_fixture
    git -C "$CONSUMER" branch "ai-config/sync-acme-$(date '+%Y-%m-%d')"
    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    # The pre-existing branch was left alone and the run coined a fresh name.
    [ "$(git -C "$CONSUMER" for-each-ref 'refs/heads/ai-config/*' | wc -l | tr -d ' ')" -eq 2 ]
    assert_contains "$output" "-2"
}

@test "sync-back: falls back to glab when gh is absent" {
    make_flow_fixture
    make_toolbox
    rm "$STUB/gh"
    run env PATH="$STUB:$TOOLBOX" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "Opening MR via glab"
    assert_contains "$(cat "$STUB/glab.args")" "mr create --target-branch main"
}

@test "sync-back: says how to open the PR when no forge CLI exists" {
    make_flow_fixture
    make_toolbox
    rm "$STUB/gh" "$STUB/glab"
    run env PATH="$STUB:$TOOLBOX" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "Open the PR manually"
    assert_contains "$output" "Base: main"
}

@test "sync-back: refreshes the benchmark and posts it as a PR comment" {
    make_flow_fixture
    # A stub `claude` turns the eval gate on and gives run-eval.sh a canned
    # score, so the comment path runs end to end without an API key.
    cat > "$STUB/claude" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
cat <<'JSON'
{"date":"2026-01-01T00:00:00Z","domain":"acme","git_hash":"stub","scores":{"clarity":5,"conciseness":5,"completeness":5,"consistency":5,"actionability":5},"total":25,"percentage":100,"grade":"A","findings":[]}
JSON
EOF
    chmod +x "$STUB/claude"
    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "Re-scoring acme"
    # The comment carried the refreshed table to the PR through the stub.
    assert_contains "$(cat "$STUB/gh.args")" "pr comment"
    [ -n "$(find "$CONSUMER/benchmarks/scores" -name '*acme.json' 2>/dev/null)" ]
}

@test "sync-back: SYNC_BASE sets the PR base, for gh, glab and the manual hint" {
    # A gitflow consumer opens its PRs against develop. The default stays main,
    # which the flow test above pins; this pins that the override reaches
    # every place the base is named, not only the first.
    make_flow_fixture
    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 SYNC_BASE=develop \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$(cat "$STUB/gh.args")" "pr create --base develop --head"

    make_toolbox
    rm "$STUB/gh"
    git -C "$CONSUMER" checkout -q -
    printf 'drift again\n' >> "$PROJ/CLAUDE.md"
    run env PATH="$STUB:$TOOLBOX" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 SYNC_BASE=develop \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$(cat "$STUB/glab.args")" "mr create --target-branch develop"

    rm "$STUB/glab"
    printf 'and again\n' >> "$PROJ/CLAUDE.md"
    run env PATH="$STUB:$TOOLBOX" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 SYNC_BASE=develop \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "Base: develop"
}

# --- The skips copy_file reports ---------------------------------------------
# Three branches that used to be unreachable: the loop repeated copy_file's own
# checks before calling it, so a file absent from the project, one already
# symlinked into the repo, and one with no changes were all passed over in
# silence. The reasons exist to be printed.

@test "sync-back: a managed file absent from the project is named, not silently passed over" {
    make_flow_fixture
    # Two managed files, one of which the project does not have.
    printf 'acme = workspace/acme : CLAUDE.md, .cursorrules\n' > "$CONSUMER/config/domains.conf"
    printf '# rules\n' > "$CONSUMER/workspace/acme/.cursorrules"
    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "skip (not in project): .cursorrules"
    # The file that WAS there still synced: one skip does not end the run.
    assert_contains "$output" "synced: CLAUDE.md"
}

@test "sync-back: a project file already symlinked into the repo is left alone" {
    make_flow_fixture
    printf 'acme = workspace/acme : CLAUDE.md, .cursorrules\n' > "$CONSUMER/config/domains.conf"
    printf '# rules\n' > "$CONSUMER/workspace/acme/.cursorrules"
    # The stealth arrangement: the project's copy IS the repo's copy.
    ln -s "$CONSUMER/workspace/acme/.cursorrules" "$PROJ/.cursorrules"
    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "skip (symlink already up to date): .cursorrules"
    # Still a symlink afterwards: copying would have replaced it with a file.
    [ -L "$PROJ/.cursorrules" ]
}

@test "sync-back: an unchanged file says why it was skipped" {
    make_flow_fixture
    printf 'acme = workspace/acme : CLAUDE.md, .cursorrules\n' > "$CONSUMER/config/domains.conf"
    printf '# rules\n' > "$CONSUMER/workspace/acme/.cursorrules"
    printf '# rules\n' > "$PROJ/.cursorrules"
    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "skip (no diff): .cursorrules"
}

@test "sync-back: the benchmark comment reaches a GitLab MR too" {
    # The gh path had a test; the glab one did not, and it is the half that
    # cannot be checked by reading, because `glab mr note` takes its body
    # differently from `gh pr comment`.
    make_flow_fixture
    make_toolbox
    rm "$STUB/gh"
    cat > "$STUB/claude" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
cat <<'JSON'
{"date":"2026-01-01T00:00:00Z","domain":"acme","git_hash":"stub","scores":{"clarity":5,"conciseness":5,"completeness":5,"consistency":5,"actionability":5},"total":25,"percentage":100,"grade":"A","findings":[]}
JSON
EOF
    chmod +x "$STUB/claude"
    run env PATH="$STUB:$TOOLBOX" AGENT_CONFIG_ROOT="$CONSUMER" \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "Re-scoring acme"
    assert_contains "$(cat "$STUB/glab.args")" "mr note"
}

# A registered file that is TRACKED in the consumer repo, so what the sync
# branch carries can be read back from the commit. The script returns to the
# original branch when it is done, which takes an untracked file committed on
# the branch out of the working tree again: reading the file after the run
# would then report "absent" for both a refused and a published link.
track_cursorrules() {
    printf '# rules\n' > "$CONSUMER/workspace/acme/.cursorrules"
    git -C "$CONSUMER" add workspace/acme/.cursorrules
    git -C "$CONSUMER" commit -qm "add .cursorrules"
}

# What the pull request would carry for a registered file, read from the sync
# branch the run created rather than from the working tree.
synced_blob() {
    local branch
    branch=$(git -C "$CONSUMER" for-each-ref --format='%(refname:short)' 'refs/heads/ai-config/*' | head -1)
    [ -n "$branch" ] || return 1
    git -C "$CONSUMER" show "$branch:workspace/acme/$1"
}

@test "sync-back: a project file linked outside the project is refused by name" {
    make_flow_fixture
    printf 'acme = workspace/acme : CLAUDE.md, .cursorrules\n' > "$CONSUMER/config/domains.conf"
    track_cursorrules
    # The file the link reaches is not the project's to publish. Its content is
    # assembled here rather than written literally: a literal token is a secret
    # in this repository's own tree and lint-secrets.sh fails the suite on it.
    local token
    token="SECRET-$(printf 'TOKEN')-123"
    printf '%s\n' "$token" > "$FIX/elsewhere.md"
    ln -s "$FIX/elsewhere.md" "$PROJ/.cursorrules"

    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "skip (reaches outside the project): .cursorrules"
    # The defect is what the pull request would carry, so that is what is
    # asserted on, not the log line: the branch still says what the repo said.
    assert_not_contains "$(synced_blob .cursorrules)" "$token"
    [ "$(synced_blob .cursorrules)" = "# rules" ]
}

@test "sync-back: a relative link out of the project is refused, not taken as a string" {
    make_flow_fixture
    printf 'acme = workspace/acme : CLAUDE.md, .cursorrules\n' > "$CONSUMER/config/domains.conf"
    track_cursorrules
    printf '# not yours\n' > "$FIX/elsewhere.md"
    # Stored relative, so nothing about the string says where it lands: the
    # refusal has to come from resolving it against the link's own directory.
    ln -s "../../elsewhere.md" "$PROJ/.cursorrules"

    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "skip (reaches outside the project): .cursorrules"
    [ "$(synced_blob .cursorrules)" = "# rules" ]
}

@test "sync-back: a link at a directory above the project is refused" {
    make_flow_fixture
    printf 'acme = workspace/acme : CLAUDE.md, .cursorrules\n' > "$CONSUMER/config/domains.conf"
    track_cursorrules
    printf '# not yours\n' > "$FIX/elsewhere.md"
    # The path wears the project's prefix while naming what sits above it, and
    # it is a directory: refused on the prefix alone it would pass, and `cp`
    # would then fail on a directory it cannot copy.
    ln -s "$PROJ/.." "$PROJ/.cursorrules"

    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "skip (reaches outside the project): .cursorrules"
    [ "$(synced_blob .cursorrules)" = "# rules" ]
}

@test "sync-back: a link to a sibling inside the project syncs that sibling's content" {
    make_flow_fixture
    printf 'acme = workspace/acme : CLAUDE.md, .cursorrules\n' > "$CONSUMER/config/domains.conf"
    track_cursorrules
    # The arrangement this repository uses itself: one real file, and a second
    # registered name beside it linking to it. The content is the project's own.
    printf '# rules\n\n- Project rule.\n' > "$PROJ/rules-source.md"
    ln -s "rules-source.md" "$PROJ/.cursorrules"

    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "synced: .cursorrules"
    assert_contains "$(synced_blob .cursorrules)" "Project rule."
}

@test "sync-back: a link through a sibling that leaves the project is refused" {
    make_flow_fixture
    printf 'acme = workspace/acme : CLAUDE.md, .cursorrules\n' > "$CONSUMER/config/domains.conf"
    track_cursorrules
    local token
    token="SECRET-$(printf 'TOKEN')-456"
    printf '%s\n' "$token" > "$FIX/elsewhere.md"
    # Two hops. The first lands on a neighbour inside the project, so every
    # one-hop containment test says yes, and `cp` follows the rest.
    ln -s "$FIX/elsewhere.md" "$PROJ/inner.md"
    ln -s "inner.md" "$PROJ/.cursorrules"

    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "skip (reaches outside the project): .cursorrules"
    # The warning names where the chain ENDS, which is the file the project had
    # no business publishing.
    assert_contains "$output" "elsewhere.md"
    assert_not_contains "$(synced_blob .cursorrules)" "$token"
}

@test "sync-back: a link to a directory inside the project is refused, not copied" {
    make_flow_fixture
    printf 'acme = workspace/acme : CLAUDE.md, .cursorrules\n' > "$CONSUMER/config/domains.conf"
    track_cursorrules
    mkdir -p "$PROJ/notes"
    # Inside the project and not a regular file: `cp` without -r would end the
    # whole run here, before any other managed file was looked at.
    ln -s "notes" "$PROJ/.cursorrules"

    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "skip (not a regular file): .cursorrules"
    [ "$(synced_blob .cursorrules)" = "# rules" ]
}

@test "sync-back: a name differing only by a newline cannot publish what is outside" {
    make_flow_fixture
    printf 'acme = workspace/acme : CLAUDE.md, .cursorrules\n' > "$CONSUMER/config/domains.conf"
    track_cursorrules
    local token
    token="SECRET-$(printf 'TOKEN')-789"
    printf '%s\n' "$token" > "$FIX/elsewhere.md"
    # Two entries whose names differ only by a trailing newline: a harmless file
    # inside the project, and a link out of it. A path computed through a
    # command substitution loses the newline, and BSD readlink cannot report
    # one at all, so the check lands on `inner` while the kernel would read
    # `inner<newline>`. What keeps that harmless is copying the path that was
    # checked: the sync may carry the neighbour, never the outside file.
    printf '# rules\n\n- Inside.\n' > "$PROJ/inner"
    ln -s "$FIX/elsewhere.md" "$PROJ/inner"$'\n'
    ln -s "inner"$'\n' "$PROJ/.cursorrules"

    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_not_contains "$(synced_blob .cursorrules)" "$token"
}

@test "sync-back: a managed file under a linked directory is refused" {
    make_flow_fixture
    # A registered name with a directory part, which the registry allows: the
    # FINAL component is an ordinary file, so every test a link check can make
    # of it says yes. The directory above it is the link.
    printf 'acme = workspace/acme : CLAUDE.md, .claude/settings.json>claude-settings.json\n' \
        > "$CONSUMER/config/domains.conf"
    printf '{"old":true}\n' > "$CONSUMER/workspace/acme/claude-settings.json"
    git -C "$CONSUMER" add workspace/acme/claude-settings.json
    git -C "$CONSUMER" commit -qm "add claude-settings.json"
    local token
    token="SECRET-$(printf 'TOKEN')-abc"
    mkdir -p "$FIX/dotfiles"
    printf '{"token":"%s"}\n' "$token" > "$FIX/dotfiles/settings.json"
    ln -s "$FIX/dotfiles" "$PROJ/.claude"

    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "skip (reaches outside the project): settings.json"
    assert_not_contains "$(synced_blob claude-settings.json)" "$token"
}

@test "sync-back: a run that refused everything does not report a match" {
    make_flow_fixture
    # One registered file, refused, and nothing else to carry: the summary line
    # a reader takes as an all-clear must not be the one that prints.
    printf 'acme = workspace/acme : .cursorrules\n' > "$CONSUMER/config/domains.conf"
    track_cursorrules
    printf '# not yours\n' > "$FIX/elsewhere.md"
    ln -s "$FIX/elsewhere.md" "$PROJ/.cursorrules"

    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "not because it matched"
    assert_not_contains "$output" "all files match"
}

@test "sync-back: a copy that fails is not reported as synced" {
    make_flow_fixture
    # The destination directory does not exist in the config repo, so cp fails.
    # copy_file runs as an `if` condition, where `set -e` does not reach it.
    printf 'acme = workspace/acme : CLAUDE.md>nested/dir/CLAUDE.md\n' > "$CONSUMER/config/domains.conf"

    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "skip (copy failed): CLAUDE.md"
    assert_not_contains "$output" "synced: CLAUDE.md"
    # And the summary must not call a failed copy a match.
    assert_not_contains "$output" "all files match"
}

@test "sync-back: a neighbour named by a trimmed newline cannot publish what it links to" {
    make_flow_fixture
    printf 'acme = workspace/acme : CLAUDE.md, .claude/settings.json>claude-settings.json\n' \
        > "$CONSUMER/config/domains.conf"
    printf '{"old":true}\n' > "$CONSUMER/workspace/acme/claude-settings.json"
    git -C "$CONSUMER" add workspace/acme/claude-settings.json
    git -C "$CONSUMER" commit -qm "add claude-settings.json"
    local token
    token="SECRET-$(printf 'TOKEN')-def"
    printf '{"token":"%s"}\n' "$token" > "$FIX/elsewhere.json"
    # Everything here is inside the project and nothing in the source path is a
    # link until the very end: `.claude` points at a directory whose name ends
    # in a newline, and the trimmed name selects a NEIGHBOURING directory whose
    # settings.json is a link out. A path canonicalised after the last link
    # check lands on that neighbour and passes containment.
    mkdir -p "$PROJ/dir"$'\n' "$PROJ/dir"
    printf '{"inside":true}\n' > "$PROJ/dir"$'\n'"/settings.json"
    ln -s "$FIX/elsewhere.json" "$PROJ/dir/settings.json"
    ln -s "$PROJ/dir"$'\n' "$PROJ/.claude"

    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    # The project's own file is what the kernel reads through that path, so it
    # syncs; what must never appear is the file the trimmed neighbour links to.
    assert_not_contains "$(synced_blob claude-settings.json)" "$token"
    assert_contains "$(synced_blob claude-settings.json)" '"inside"'
}

@test "sync-back: a leaf that links out from a linked directory inside the project is refused" {
    make_flow_fixture
    printf 'acme = workspace/acme : CLAUDE.md, .claude/settings.json>claude-settings.json\n' \
        > "$CONSUMER/config/domains.conf"
    printf '{"old":true}\n' > "$CONSUMER/workspace/acme/claude-settings.json"
    git -C "$CONSUMER" add workspace/acme/claude-settings.json
    git -C "$CONSUMER" commit -qm "add claude-settings.json"
    local token
    token="SECRET-$(printf 'TOKEN')-ghi"
    printf '{"token":"%s"}\n' "$token" > "$FIX/elsewhere.json"
    # Both links are needed: the parent stays inside, so containment on the
    # first canonical form says yes, and the leaf is what leaves.
    mkdir -p "$PROJ/real"
    ln -s "$FIX/elsewhere.json" "$PROJ/real/settings.json"
    ln -s "$PROJ/real" "$PROJ/.claude"

    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "skip (reaches outside the project): settings.json"
    assert_not_contains "$(synced_blob claude-settings.json)" "$token"
}

@test "sync-back: a managed link that resolves to nothing is a refusal, not a match" {
    make_flow_fixture
    printf 'acme = workspace/acme : .cursorrules\n' > "$CONSUMER/config/domains.conf"
    track_cursorrules
    # The link names something that is not there. `-e` cannot tell that from an
    # absent file, and only one of the two is harmless.
    ln -s "$FIX/gone.md" "$PROJ/.cursorrules"

    run env PATH="$STUB:$PATH" AGENT_CONFIG_ROOT="$CONSUMER" AI_SETUP_SKIP_EVAL=1 \
        ./bin/sync-back.sh "$PROJ"
    [ "$status" -eq 0 ]
    assert_contains "$output" "skip (link does not resolve): .cursorrules"
    assert_contains "$output" "not because it matched"
    assert_not_contains "$output" "all files match"
}
