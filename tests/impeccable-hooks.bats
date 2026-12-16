#!/usr/bin/env bats
#
# Tests for bin/impeccable-hooks.sh, which turns the impeccable design hook on per project.

load helpers/common

setup() {
    cd "$REPO_ROOT"
    setup_test_home
}

teardown() {
    teardown_test_home
}

# Build a git repo under the leaf of a frontend domain's workspace path.
make_frontend_project() {
    local name="$1"
    local ws
    ws=$(cd "$REPO_ROOT" && . lib/common.sh >/dev/null 2>&1; get_domain_workspace "web-react")
    mkdir -p "$HOME/$ws/$name"
    ( cd "$HOME/$ws/$name" && git init -q . )
    printf '%s' "$HOME/$ws/$name"
}

# Mark a project's hook on, the way `impeccable hooks on` leaves it.
turn_on() {
    mkdir -p "$1/.impeccable"
    printf '{"hook":{"enabled":true}}\n' > "$1/.impeccable/config.json"
}

# A stand-in for the impeccable CLI: records where it ran and with what.
make_stub() {
    local dir="$1" rc="${2:-0}"
    printf '#!/bin/sh\npwd >> "%s/calls"\necho "$@" >> "%s/calls"\nexit %s\n' "$dir" "$dir" "$rc" > "$dir/impeccable"
    chmod +x "$dir/impeccable"
}

@test "impeccable-hooks: --list finds a project under a frontend workspace" {
    make_frontend_project "demo-site" >/dev/null
    run ./bin/impeccable-hooks.sh --list
    [ "$status" -eq 0 ]
    assert_contains "$output" "demo-site: hook not on"
}

@test "impeccable-hooks: --list reports a project whose hook is on" {
    local proj
    proj=$(make_frontend_project "wired-site")
    turn_on "$proj"
    run ./bin/impeccable-hooks.sh --list
    [ "$status" -eq 0 ]
    assert_contains "$output" "wired-site: hook on"
}

@test "impeccable-hooks: a leftover per-project entry counts as not on" {
    local proj
    proj=$(make_frontend_project "legacy-site")
    turn_on "$proj"
    mkdir -p "$proj/.claude"
    printf '{"hooks":{"Stop":[{"hooks":[{"command":"impeccable hook"}]}]}}\n' \
        > "$proj/.claude/settings.local.json"
    run ./bin/impeccable-hooks.sh --list
    [ "$status" -eq 0 ]
    assert_contains "$output" "legacy-site: hook not on"
}

@test "impeccable-hooks: only hook.enabled counts, not another enabled key" {
    local proj
    proj=$(make_frontend_project "off-site")
    mkdir -p "$proj/.impeccable"
    printf '{"hook":{"enabled":false},"detector":{"designSystem":{"enabled":true}}}\n' \
        > "$proj/.impeccable/config.json"
    run ./bin/impeccable-hooks.sh --list
    [ "$status" -eq 0 ]
    assert_contains "$output" "off-site: hook not on"
}

@test "impeccable-hooks: --list changes nothing" {
    local proj
    proj=$(make_frontend_project "untouched-site")
    run ./bin/impeccable-hooks.sh --list
    [ "$status" -eq 0 ]
    [ ! -e "$proj/.impeccable" ]
}

@test "impeccable-hooks: a non-git directory is not treated as a project" {
    local ws
    ws=$(cd "$REPO_ROOT" && . lib/common.sh >/dev/null 2>&1; get_domain_workspace "web-react")
    mkdir -p "$HOME/$ws/just-a-folder"
    run ./bin/impeccable-hooks.sh --list
    [ "$status" -eq 0 ]
    assert_not_contains "$output" "just-a-folder"
}

@test "impeccable-hooks: unattended run never prompts and never changes anything" {
    local proj stub
    proj=$(make_frontend_project "ci-site")
    stub=$(mktemp -d); make_stub "$stub"
    run env IMPECCABLE_BIN="$stub/impeccable" bash -c "./bin/impeccable-hooks.sh < /dev/null"
    calls=$(cat "$stub/calls" 2>/dev/null || true)
    rm -rf "$stub"
    [ "$status" -eq 0 ]
    [ -z "$calls" ]
    assert_contains "$output" "ci-site: impeccable hook not on"
}

@test "impeccable-hooks: rejects a path that is not a directory" {
    run ./bin/impeccable-hooks.sh /nope/not/here
    [ "$status" -ne 0 ]
}

@test "impeccable-hooks: --help prints the usage block" {
    run ./bin/impeccable-hooks.sh --help
    [ "$status" -eq 0 ]
    assert_contains "$output" "Usage:"
}

@test "impeccable-hooks: an unknown flag errors instead of being swallowed" {
    run ./bin/impeccable-hooks.sh --frobnicate
    [ "$status" -ne 0 ]
    assert_contains "$output" "Unknown argument"
}

@test "impeccable-hooks: --yes runs hooks on in explicit paths that are not on" {
    local proj wired stub
    proj=$(make_frontend_project "target-site")
    wired=$(make_frontend_project "already-wired")
    turn_on "$wired"
    stub=$(mktemp -d); make_stub "$stub"
    run env IMPECCABLE_BIN="$stub/impeccable" ./bin/impeccable-hooks.sh --yes "$proj" "$wired"
    rc=$status
    calls=$(cat "$stub/calls" 2>/dev/null || true)
    rm -rf "$stub"
    [ "$rc" -eq 0 ]
    assert_contains "$output" "target-site: hook on"
    assert_contains "$output" "already-wired: hook already on"
    assert_contains "$output" "/impeccable init"
    assert_contains "$calls" "target-site"
    assert_contains "$calls" "hooks on"
    assert_not_contains "$calls" "already-wired"
}

@test "impeccable-hooks: a failing hooks on warns without aborting" {
    local proj stub
    proj=$(make_frontend_project "broken-site")
    stub=$(mktemp -d); make_stub "$stub" 1
    run env IMPECCABLE_BIN="$stub/impeccable" ./bin/impeccable-hooks.sh --yes "$proj"
    rm -rf "$stub"
    [ "$status" -eq 0 ]
    assert_contains "$output" "hooks on failed"
}

@test "impeccable-hooks: without the skill installed it says how to get it" {
    local proj
    proj=$(make_frontend_project "no-skill-site")
    run env IMPECCABLE_BIN=/nope/impeccable ./bin/impeccable-hooks.sh --yes "$proj"
    [ "$status" -eq 0 ]
    assert_contains "$output" "skills-install --only impeccable"
}
