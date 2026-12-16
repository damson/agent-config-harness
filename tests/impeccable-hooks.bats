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

# Write a project's .impeccable/config.json.
config() {
    mkdir -p "$1/.impeccable"
    printf '%s\n' "$2" > "$1/.impeccable/config.json"
}

# Leave the per-project entry an older impeccable version wrote.
legacy_entry() {
    mkdir -p "$1/.claude"
    printf '{"hooks":{"Stop":[{"hooks":[{"command":"impeccable hook"}]}]}}\n' \
        > "$1/.claude/settings.local.json"
}

# A stand-in for the impeccable CLI: records where it ran and with what.
make_stub() {
    local dir="$1" rc="${2:-0}"
    printf '#!/bin/sh\npwd >> "%s/calls"\necho "$@" >> "%s/calls"\nexit %s\n' "$dir" "$dir" "$rc" > "$dir/impeccable"
    chmod +x "$dir/impeccable"
}

@test "impeccable-hooks: a project with no config is on, since the hook fires by default" {
    make_frontend_project "demo-site" >/dev/null
    run ./bin/impeccable-hooks.sh --list
    [ "$status" -eq 0 ]
    assert_contains "$output" "demo-site: hook on"
}

@test "impeccable-hooks: only an explicit hook.enabled false is off" {
    local proj
    proj=$(make_frontend_project "off-site")
    config "$proj" '{"hook":{"enabled":false},"detector":{"designSystem":{"enabled":true}}}'
    run ./bin/impeccable-hooks.sh --list
    [ "$status" -eq 0 ]
    assert_contains "$output" "off-site: hook off"
}

@test "impeccable-hooks: another enabled key does not switch it off" {
    local proj
    proj=$(make_frontend_project "ds-site")
    config "$proj" '{"detector":{"designSystem":{"enabled":false}}}'
    run ./bin/impeccable-hooks.sh --list
    [ "$status" -eq 0 ]
    assert_contains "$output" "ds-site: hook on"
}

@test "impeccable-hooks: a leftover per-project entry is reported as duplicated" {
    local proj
    proj=$(make_frontend_project "legacy-site")
    legacy_entry "$proj"
    run ./bin/impeccable-hooks.sh --list
    [ "$status" -eq 0 ]
    assert_contains "$output" "legacy-site: hook duplicated"
}

@test "impeccable-hooks: a committed settings entry is warned about" {
    local proj
    proj=$(make_frontend_project "shared-site")
    mkdir -p "$proj/.claude"
    printf '{"hooks":{"Stop":[{"hooks":[{"command":"impeccable hook"}]}]}}\n' > "$proj/.claude/settings.json"
    run ./bin/impeccable-hooks.sh --list
    [ "$status" -eq 0 ]
    assert_contains "$output" "shared-site: .claude/settings.json (committed) also runs"
}

@test "impeccable-hooks: an unreadable config is named, not guessed" {
    local proj
    proj=$(make_frontend_project "broken-json")
    config "$proj" '{not json'
    run ./bin/impeccable-hooks.sh --list
    [ "$status" -eq 0 ]
    assert_contains "$output" "broken-json: unreadable"
}

@test "impeccable-hooks: --list changes nothing" {
    local proj
    proj=$(make_frontend_project "untouched-site")
    legacy_entry "$proj"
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
    legacy_entry "$proj"
    stub=$(mktemp -d); make_stub "$stub"
    run env IMPECCABLE_CLI="$stub/impeccable" bash -c "./bin/impeccable-hooks.sh < /dev/null"
    calls=$(cat "$stub/calls" 2>/dev/null || true)
    rm -rf "$stub"
    [ "$status" -eq 0 ]
    [ -z "$calls" ]
    assert_contains "$output" "ci-site: hook duplicated"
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

@test "impeccable-hooks: --yes repairs a duplicated hook and leaves an on one alone" {
    local dup fine stub
    dup=$(make_frontend_project "dup-site")
    fine=$(make_frontend_project "fine-site")
    legacy_entry "$dup"
    stub=$(mktemp -d); make_stub "$stub"
    run env IMPECCABLE_CLI="$stub/impeccable" ./bin/impeccable-hooks.sh --yes
    rc=$status
    calls=$(cat "$stub/calls" 2>/dev/null || true)
    rm -rf "$stub"
    [ "$rc" -eq 0 ]
    assert_contains "$output" "dup-site: hook on"
    assert_contains "$output" "fine-site: hook on"
    assert_contains "$output" "/impeccable init"
    assert_contains "$calls" "dup-site"
    assert_contains "$calls" "hooks on"
    assert_not_contains "$calls" "fine-site"
}

@test "impeccable-hooks: --yes leaves an explicit off alone unless the path is named" {
    local proj stub
    proj=$(make_frontend_project "opted-out")
    config "$proj" '{"hook":{"enabled":false}}'
    stub=$(mktemp -d); make_stub "$stub"
    run env IMPECCABLE_CLI="$stub/impeccable" ./bin/impeccable-hooks.sh --yes
    first=$(cat "$stub/calls" 2>/dev/null || true)
    run env IMPECCABLE_CLI="$stub/impeccable" ./bin/impeccable-hooks.sh --yes "$proj"
    second=$(cat "$stub/calls" 2>/dev/null || true)
    rm -rf "$stub"
    [ -z "$first" ]
    assert_contains "$second" "opted-out"
}

@test "impeccable-hooks: a failing hooks on warns without aborting" {
    local proj stub
    proj=$(make_frontend_project "broken-site")
    legacy_entry "$proj"
    stub=$(mktemp -d); make_stub "$stub" 1
    run env IMPECCABLE_CLI="$stub/impeccable" ./bin/impeccable-hooks.sh --yes "$proj"
    rm -rf "$stub"
    [ "$status" -eq 0 ]
    assert_contains "$output" "hooks on failed"
}

@test "impeccable-hooks: without the skill installed it says how to get it" {
    local proj
    proj=$(make_frontend_project "no-skill-site")
    legacy_entry "$proj"
    run env IMPECCABLE_CLI=/nope/impeccable ./bin/impeccable-hooks.sh --yes "$proj"
    [ "$status" -eq 0 ]
    assert_contains "$output" "skills-install --only impeccable"
}
