#!/usr/bin/env bats
#
# Tests for bin/setup.sh — verifies symlinks and skills are wired correctly.

load helpers/common

setup() {
    cd "$REPO_ROOT"
    setup_test_home
}

teardown() {
    # Whatever `swap_tracked` replaced goes back here, so a test that fails
    # before its own restore cannot leave this repo holding a fixture. A signal
    # that kills bats outright is beyond any restore.
    local i
    for i in ${swapped_paths[@]+"${!swapped_paths[@]}"}; do
        [ -f "${swapped_copies[$i]}" ] || continue
        rm -f "${swapped_paths[$i]}"
        cp "${swapped_copies[$i]}" "${swapped_paths[$i]}"
    done
    teardown_test_home
}

# Keep a copy of one of this repo's own tracked files and register it for
# restoration, so the caller can put a fixture in its place. Only a file in
# this repo can be a link source, so a test about a symlinked source has no
# other way to build one.
swap_tracked() {
    local p="$1" n=${#swapped_paths[@]}
    swapped_paths[$n]="$p"
    swapped_copies[$n]="$BATS_TEST_TMPDIR/swap-$n"
    cp "$p" "${swapped_copies[$n]}"
}

@test "setup: creates ~/.claude/CLAUDE.md symlink" {
    run ./bin/setup.sh
    [ "$status" -eq 0 ]
    [ -L "$HOME/.claude/CLAUDE.md" ]
    [ "$(readlink "$HOME/.claude/CLAUDE.md")" = "$REPO_ROOT/user-dev/CLAUDE.md" ]
}

@test "setup: creates ~/.claude/preferences.md symlink" {
    ./bin/setup.sh >/dev/null
    [ -L "$HOME/.claude/preferences.md" ]
}

@test "setup: creates ~/.claude/user_tone_of_voice.md symlink" {
    ./bin/setup.sh >/dev/null
    [ -L "$HOME/.claude/user_tone_of_voice.md" ]
}

@test "setup: links every skill under user-dev/skills/" {
    ./bin/setup.sh >/dev/null
    while IFS= read -r skill_dir; do
        name=$(basename "$skill_dir")
        [ -L "$HOME/.claude/skills/$name" ]
        [ -e "$HOME/.claude/skills/$name" ]   # resolves
    done < <(list_skill_paths)
}

@test "setup: creates ~/workspace/mobile/CLAUDE.md symlink (personal Mobile layer)" {
    ./bin/setup.sh >/dev/null
    [ -L "$HOME/workspace/mobile/CLAUDE.md" ]
    [ -e "$HOME/workspace/mobile/CLAUDE.md" ]   # resolves
}

@test "setup: links a domain's other top-level files beside its CLAUDE.md" {
    ./bin/setup.sh >/dev/null
    [ "$(readlink "$HOME/workspace/mobile/.cursorrules")" = "$REPO_ROOT/workspace/mobile/.cursorrules" ]
    [ -e "$HOME/workspace/mobile/.cursorrules" ]
}

@test "setup: leaves a registered file under a subfolder unlinked" {
    ./bin/setup.sh >/dev/null
    [ ! -e "$HOME/workspace/mobile/project/CLAUDE.md" ]
}

@test "setup: links the domain into each alias folder too" {
    ./bin/setup.sh >/dev/null
    [ "$(readlink "$HOME/workspace/web/CLAUDE.md")" = "$REPO_ROOT/workspace/web-react/CLAUDE.md" ]
    [ "$(readlink "$HOME/workspace/web-react/CLAUDE.md")" = "$REPO_ROOT/workspace/web-react/CLAUDE.md" ]
}

@test "setup: links ~/docs to the repo's docs, and a rerun writes nothing inside it" {
    ./bin/setup.sh >/dev/null
    ./bin/setup.sh >/dev/null
    [ "$(readlink "$HOME/docs")" = "$REPO_ROOT/docs" ]
    [ -e "$HOME/docs/external-skills.md" ]
    [ ! -e "$REPO_ROOT/docs/docs" ]
}

@test "setup: leaves a ~/docs link that points elsewhere, and still finishes" {
    mkdir -p "$HOME/elsewhere"
    ln -s "$HOME/elsewhere" "$HOME/docs"
    run ./bin/setup.sh
    [ "$status" -eq 0 ]
    [ "$(readlink "$HOME/docs")" = "$HOME/elsewhere" ]
    [ -L "$HOME/.claude/skills/$(basename "$(list_skill_paths | head -1)")" ]
}

@test "setup: never moves a real file in an alias folder" {
    mkdir -p "$HOME/workspace/web"
    echo mine > "$HOME/workspace/web/CLAUDE.md"
    run ./bin/setup.sh
    [ "$status" -eq 0 ]
    [ ! -L "$HOME/workspace/web/CLAUDE.md" ]
    [ "$(cat "$HOME/workspace/web/CLAUDE.md")" = mine ]
    [ -z "$(find "$HOME/workspace/web" -name 'CLAUDE.md.bak.*')" ]
}

@test "setup: a relative link into docs/ resolves from the linked global CLAUDE.md" {
    ./bin/setup.sh >/dev/null
    # ~/.claude/../docs is where a `../docs/x.md` link written in user-dev/ lands
    [ -e "$HOME/.claude/../docs/external-skills.md" ]
}

@test "setup: never moves a real ~/docs directory" {
    mkdir -p "$HOME/docs"
    echo mine > "$HOME/docs/notes.md"
    run ./bin/setup.sh
    [ "$status" -eq 0 ]
    [ ! -L "$HOME/docs" ]
    [ "$(cat "$HOME/docs/notes.md")" = mine ]
    # nothing written into the user's folder either: `ln` onto a real
    # directory puts the link inside it
    [ ! -e "$HOME/docs/docs" ]
    [ -z "$(find "$HOME" -maxdepth 1 -name 'docs.bak.*')" ]
    # `[[ ]]` cannot fail a bats test on bash 3.2 unless it is the last command
    echo "$output" | grep -qF "$HOME/docs exists and is not this repo's link"
}

@test "setup: wires the domain-detection hook once, keeping other SessionStart hooks" {
    mkdir -p "$HOME/.claude"
    printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"echo mine"}]}]}}\n' \
        > "$HOME/.claude/settings.json"
    ./bin/setup.sh >/dev/null
    ./bin/setup.sh >/dev/null
    [ "$(jq '[.hooks.SessionStart[].hooks[] | select(.command | contains("session-domains.sh"))] | length' "$HOME/.claude/settings.json")" -eq 1 ]
    [ "$(jq '[.hooks.SessionStart[].hooks[] | select(.command == "echo mine")] | length' "$HOME/.claude/settings.json")" -eq 1 ]
}

@test "setup: the wired hook command runs as written" {
    ./bin/setup.sh >/dev/null
    cmd=$(jq -r '.hooks.SessionStart[].hooks[] | select(.command | contains("session-domains.sh")) | .command' "$HOME/.claude/settings.json")
    p="$(mktemp -d)"
    git -C "$p" init -q
    printf '{ "dependencies": { "express": "5.0.0" } }\n' > "$p/package.json"
    run bash -c "printf '{\"cwd\": \"%s\"}' '$p' | $cmd"
    rm -rf "$p"
    [ "$status" -eq 0 ]
    echo "$output" | grep -qF -- "- backend-node:"
}

@test "setup: backs up a pre-existing real file before linking over it" {
    mkdir -p "$HOME/.claude"
    printf 'my own config\n' > "$HOME/.claude/CLAUDE.md"
    run ./bin/setup.sh
    [ "$status" -eq 0 ]
    # The link landed…
    [ -L "$HOME/.claude/CLAUDE.md" ]
    [ "$(readlink "$HOME/.claude/CLAUDE.md")" = "$REPO_ROOT/user-dev/CLAUDE.md" ]
    # …and the original content survived in a timestamped backup, with a warning.
    local backup
    backup=$(find "$HOME/.claude" -maxdepth 1 -name 'CLAUDE.md.bak.*' | head -1)
    [ -n "$backup" ]
    assert_contains "$(cat "$backup")" "my own config"
    assert_contains "$output" "$backup"
}

@test "setup: replaces a pre-existing own-repo symlink without creating a backup" {
    mkdir -p "$HOME/.claude"
    ln -s "$REPO_ROOT/user-dev/CLAUDE.md" "$HOME/.claude/preferences.md"   # stale but ours
    run ./bin/setup.sh
    [ "$status" -eq 0 ]
    [ -L "$HOME/.claude/preferences.md" ]
    [ "$(readlink "$HOME/.claude/preferences.md")" = "$REPO_ROOT/user-dev/preferences.md" ]
    local leftover
    leftover=$(find "$HOME/.claude" -maxdepth 1 -name 'preferences.md.bak.*')
    [ -z "$leftover" ]
}

@test "setup: refuses to repoint a symlink owned by another config repo" {
    mkdir -p "$HOME/.claude" "$HOME/other-config-repo/user-dev"
    echo "the real global rules" > "$HOME/other-config-repo/user-dev/CLAUDE.md"
    ln -s "$HOME/other-config-repo/user-dev/CLAUDE.md" "$HOME/.claude/CLAUDE.md"
    run ./bin/setup.sh
    [ "$status" -ne 0 ]
    assert_contains "$output" "another config repo owns it"
    # the foreign link survives untouched
    [ "$(readlink "$HOME/.claude/CLAUDE.md")" = "$HOME/other-config-repo/user-dev/CLAUDE.md" ]
}

@test "setup: AGENT_SETUP_FORCE=1 takes over a foreign symlink" {
    mkdir -p "$HOME/.claude" "$HOME/other-config-repo/user-dev"
    ln -s "$HOME/other-config-repo/user-dev/CLAUDE.md" "$HOME/.claude/CLAUDE.md"
    run env AGENT_SETUP_FORCE=1 ./bin/setup.sh
    [ "$status" -eq 0 ]
    [ "$(readlink "$HOME/.claude/CLAUDE.md")" = "$REPO_ROOT/user-dev/CLAUDE.md" ]
}

@test "setup: refuses to repoint a skill link owned by another repo" {
    mkdir -p "$HOME/.claude/skills" "$HOME/other-config-repo/skills/refresh-domain-benchmark"
    ln -s "$HOME/other-config-repo/skills/refresh-domain-benchmark" \
          "$HOME/.claude/skills/refresh-domain-benchmark"
    run ./bin/setup.sh
    [ "$status" -ne 0 ]
    assert_contains "$output" "another config repo owns it"
}

@test "setup: refuses a foreign target dressed in an owned prefix" {
    # Regression: readlink returns the stored string, so a target written as
    # $REPO_ROOT/../elsewhere used to pass the ownership prefix check.
    mkdir -p "$HOME/.claude" "$REPO_ROOT/../setup-guard-dodge"
    echo "not ours" > "$REPO_ROOT/../setup-guard-dodge/CLAUDE.md"
    ln -s "$REPO_ROOT/../setup-guard-dodge/CLAUDE.md" "$HOME/.claude/CLAUDE.md"
    run ./bin/setup.sh
    rm -rf "$REPO_ROOT/../setup-guard-dodge"
    [ "$status" -ne 0 ]
    assert_contains "$output" "another config repo owns it"
}

@test "setup: refuses a dangling dot-dot target it cannot resolve" {
    mkdir -p "$HOME/.claude"
    ln -s "$REPO_ROOT/../no-such-dir-anywhere/CLAUDE.md" "$HOME/.claude/CLAUDE.md"
    run ./bin/setup.sh
    [ "$status" -ne 0 ]
    assert_contains "$output" "another config repo owns it"
}

@test "setup: allows a link that resolves inside this repo indirectly" {
    # The stored string looks foreign (relative, through a directory symlink)
    # but the resolved path is ours; setup must repoint it without demanding
    # AGENT_SETUP_FORCE.
    mkdir -p "$HOME/.claude"
    ln -s "$REPO_ROOT" "$HOME/repolink"
    ln -s "../repolink/user-dev/CLAUDE.md" "$HOME/.claude/CLAUDE.md"
    run ./bin/setup.sh
    [ "$status" -eq 0 ]
    [ "$(readlink "$HOME/.claude/CLAUDE.md")" = "$REPO_ROOT/user-dev/CLAUDE.md" ]
}

@test "setup: fresh install creates no backup files" {
    ./bin/setup.sh >/dev/null 2>&1
    local leftover
    leftover=$(find "$HOME/.claude" -maxdepth 1 -name '*.bak.*')
    [ -z "$leftover" ]
}

@test "setup: is idempotent (runs twice without error)" {
    ./bin/setup.sh >/dev/null
    run ./bin/setup.sh
    [ "$status" -eq 0 ]
}

@test "setup: pre-push hook blocks both protected branches" {
    # Install first — without this the test reads whatever hook a previously
    # ordered test happened to leave behind, and passes on a stale copy.
    ./bin/setup.sh >/dev/null
    local hook
    hook="$(git -C "$REPO_ROOT" rev-parse --path-format=absolute --git-path hooks)/pre-push"
    [ -x "$hook" ]
    run bash -c "echo 'refs/heads/develop a refs/heads/develop b' | '$hook'"
    [ "$status" -eq 1 ]
    run bash -c "echo 'refs/heads/main a refs/heads/main b' | '$hook'"
    [ "$status" -eq 1 ]
    run bash -c "echo 'refs/heads/x a refs/heads/feature/x b' | '$hook'"
    [ "$status" -eq 0 ]
}

@test "setup: installs the pre-push hook when run from a git worktree" {
    # In a worktree .git is a FILE and the hooks live in the common dir, so a
    # hardcoded "$REPO_ROOT/.git/hooks" matches nothing and the install is
    # skipped without a word. Everything here happens inside a throwaway clone
    # so the real repo's hook is never removed to make the assertion mean
    # something.
    # Build the fixture from the WORKING tree, not `git clone` — a clone carries
    # committed content, so it would test whatever setup.sh is at HEAD and pass
    # or fail regardless of the edit under test.
    # It carries TRACKED files only: `git add` a new bin/ script before running
    # this, or the fixture omits it and setup.sh fails inside the worktree.
    local src="$TEST_HOME/repo" wt="$TEST_HOME/wt"
    mkdir -p "$src"
    ( cd "$REPO_ROOT" && git ls-files -z | xargs -0 tar cf - ) | tar xf - -C "$src"
    git -C "$src" init -q
    git -C "$src" add -A
    git -C "$src" -c user.email=test@example.com -c user.name=test \
        commit -qm "fixture" >/dev/null
    git -C "$src" worktree add --detach --quiet "$wt" HEAD

    # Both preconditions, or the assertion below proves nothing: .git must be
    # the file form, and the clone must start with no hook to inherit.
    [ -f "$wt/.git" ]
    [ ! -e "$src/.git/hooks/pre-push" ]

    ( cd "$wt" && ./bin/setup.sh >/dev/null )

    [ -x "$src/.git/hooks/pre-push" ]
    run bash -c "echo 'refs/heads/main a refs/heads/main b' | '$src/.git/hooks/pre-push'"
    [ "$status" -eq 1 ]
}

@test "setup: completes with stdin closed and installs no external provider" {
    # setup.sh runs unattended in CI. The external-skills step must report and
    # move on, never prompt and never invoke a vendor CLI.
    . lib/common.sh
    run ./bin/setup.sh </dev/null
    [ "$status" -eq 0 ]
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        probe=$(get_external_probe "$id")
        [ ! -e "$probe" ] || { echo "setup.sh installed external provider $id"; return 1; }
    done < <(list_external_skills)
}

@test "setup: points at the just recipe for missing external skills" {
    run ./bin/setup.sh </dev/null
    [ "$status" -eq 0 ]
    assert_contains "$output" "just skills-install"
}

# ── Pruning stale skill links ─────────────────────────────

@test "setup: prunes a dangling skill link stored with a non-canonical path" {
    # Regression: the prune loop matched readlink's raw string against
    # "$REPO_ROOT/user-dev/skills"/*, so a target that resolves into the owned
    # tree without being spelled that way was never pruned. The write path
    # already resolved before judging ownership; the prune path did not.
    mkdir -p "$HOME/.claude/skills"
    ln -s "$REPO_ROOT/./user-dev/skills/gone-noncanonical" \
        "$HOME/.claude/skills/gone-noncanonical"
    [ -L "$HOME/.claude/skills/gone-noncanonical" ]
    [ ! -e "$HOME/.claude/skills/gone-noncanonical" ]   # dangling

    run ./bin/setup.sh </dev/null
    [ "$status" -eq 0 ]
    [ ! -L "$HOME/.claude/skills/gone-noncanonical" ]
}

@test "setup: prunes a dangling skill link stored as a relative path" {
    # The shape setup.bats blesses on the write path: stored relative, and
    # resolving into the owned tree only by following an intermediate link.
    mkdir -p "$HOME/.claude/skills"
    ln -s "$REPO_ROOT/user-dev/skills" "$HOME/.claude/skills-src"
    ln -s "../skills-src/gone-relative" "$HOME/.claude/skills/gone-relative"
    [ ! -e "$HOME/.claude/skills/gone-relative" ]       # dangling

    run ./bin/setup.sh </dev/null
    [ "$status" -eq 0 ]
    [ ! -L "$HOME/.claude/skills/gone-relative" ]
}

@test "setup: leaves a dangling skill link that points outside the repo" {
    # The other half of the predicate: a broken link into someone else's tree
    # is the user's own business, and pruning it would be data loss.
    mkdir -p "$HOME/.claude/skills"
    ln -s "$HOME/elsewhere/not-ours" "$HOME/.claude/skills/not-ours"
    [ ! -e "$HOME/.claude/skills/not-ours" ]            # dangling

    run ./bin/setup.sh </dev/null
    [ "$status" -eq 0 ]
    [ -L "$HOME/.claude/skills/not-ours" ]
}

@test "setup: a domain folder that links back into the repo keeps its files" {
    mkdir -p "$HOME/workspace"
    ln -s "$REPO_ROOT/workspace/mobile" "$HOME/workspace/mobile"
    run ./bin/setup.sh
    [ "$status" -eq 0 ]
    for f in CLAUDE.md .cursorrules; do
        [ -f "$REPO_ROOT/workspace/mobile/$f" ]
        [ ! -L "$REPO_ROOT/workspace/mobile/$f" ]
    done
    # `run`, not `! compgen`: bash exempts a negated command from `set -e`, so
    # anywhere but the last line it cannot fail the test.
    run compgen -G "$REPO_ROOT/workspace/mobile/*.bak.*"
    [ "$status" -ne 0 ]
    run compgen -G "$REPO_ROOT/workspace/mobile/.*.bak.*"
    [ "$status" -ne 0 ]
}

@test "setup: a registered file that is a symlink is not replaced by a link to itself" {
    # The source has to be a symlink for this to be reachable, and only a file
    # in this repo can be the source, so the test makes one and puts it back
    # immediately after the run, before it asserts anything.
    target="$REPO_ROOT/workspace/mobile/.cursorrules"
    swap_tracked "$target"
    rm -f "$target"
    ln -s CLAUDE.md "$target"
    mkdir -p "$HOME/workspace"
    ln -s "$REPO_ROOT/workspace/mobile" "$HOME/workspace/mobile"

    run ./bin/setup.sh
    seen_status=$status
    seen_target=$(readlink "$target" 2>/dev/null || echo NOT-A-LINK)

    [ "$seen_status" -eq 0 ]
    [ "$seen_target" = CLAUDE.md ]
}

@test "setup: an alias folder that links into the repo leaves a symlinked source alone" {
    # The alias folder here is a link into the repo, so setup skips it as a
    # link and the source must come out untouched. No shipped domain has both
    # an alias and a registered file that could be a symlink, so the registry
    # is part of the fixture.
    conf="$REPO_ROOT/config/domains.conf"
    swap_tracked "$conf"
    sed 's|^mobile\( *\)= workspace/mobile |mobile\1= workspace/mobile, workspace/mobile-alias |' \
        "${swapped_copies[0]}" > "$conf"
    grep -q 'workspace/mobile-alias' "$conf"

    target="$REPO_ROOT/workspace/mobile/.cursorrules"
    swap_tracked "$target"
    rm -f "$target"
    ln -s CLAUDE.md "$target"

    mkdir -p "$HOME/workspace"
    ln -s "$REPO_ROOT/workspace/mobile" "$HOME/workspace/mobile-alias"

    run ./bin/setup.sh
    seen_status=$status
    seen_target=$(readlink "$target" 2>/dev/null || echo NOT-A-LINK)

    [ "$seen_status" -eq 0 ]
    [ "$seen_target" = CLAUDE.md ]
}

@test "setup: says so when one of this repo's own files links outside it" {
    target="$REPO_ROOT/workspace/mobile/.cursorrules"
    swap_tracked "$target"
    mkdir -p "$HOME/outside"
    printf 'theirs\n' > "$HOME/outside/rules"
    rm -f "$target"
    ln -s "$HOME/outside/rules" "$target"
    mkdir -p "$HOME/workspace"
    ln -s "$REPO_ROOT/workspace/mobile" "$HOME/workspace/mobile"

    run ./bin/setup.sh
    seen_status=$status
    seen_target=$(readlink "$target" 2>/dev/null || echo NOT-A-LINK)
    seen_output=$output

    [ "$seen_status" -eq 0 ]
    [ "$seen_target" = "$HOME/outside/rules" ]
    echo "$seen_output" | grep -qF "links outside it"
}

@test "setup: repoints an owned link that points at a directory, without writing inside it" {
    mkdir -p "$HOME/workspace/mobile"
    ln -s "$REPO_ROOT/workspace/mobile" "$HOME/workspace/mobile/.cursorrules"
    run ./bin/setup.sh
    [ "$status" -eq 0 ]
    [ "$(readlink "$HOME/workspace/mobile/.cursorrules")" = "$REPO_ROOT/workspace/mobile/.cursorrules" ]
    [ -f "$REPO_ROOT/workspace/mobile/.cursorrules" ]
    [ ! -L "$REPO_ROOT/workspace/mobile/.cursorrules" ]
}

@test "setup: an alias folder that is a real file is reported, and setup finishes" {
    mkdir -p "$HOME/workspace"
    echo mine > "$HOME/workspace/web"
    run ./bin/setup.sh
    [ "$status" -eq 0 ]
    [ ! -d "$HOME/workspace/web" ]
    [ "$(cat "$HOME/workspace/web")" = mine ]
    # the steps after the domain loop still ran
    [ -L "$HOME/docs" ]
    echo "$output" | grep -qF "$HOME/workspace/web is not a directory"
}

@test "setup: an alias folder that links to a directory elsewhere is reported, and nothing is written there" {
    mkdir -p "$HOME/workspace" "$HOME/elsewhere"
    ln -s "$HOME/elsewhere" "$HOME/workspace/web"
    run ./bin/setup.sh
    [ "$status" -eq 0 ]
    [ "$(readlink "$HOME/workspace/web")" = "$HOME/elsewhere" ]
    [ -z "$(ls -A "$HOME/elsewhere")" ]
    [ -L "$HOME/docs" ]
    echo "$output" | grep -qF "$HOME/workspace/web is a link"
}

@test "setup: an alias folder that is a dangling link is reported, and setup finishes" {
    mkdir -p "$HOME/workspace"
    ln -s "$HOME/nowhere" "$HOME/workspace/web"
    run ./bin/setup.sh
    [ "$status" -eq 0 ]
    [ "$(readlink "$HOME/workspace/web")" = "$HOME/nowhere" ]
    [ -L "$HOME/docs" ]
    echo "$output" | grep -qF "$HOME/workspace/web is a link"
}
