#!/usr/bin/env bats
#
# Tests for config/external-skills.conf, its lib/common.sh accessors, and
# bin/install-external-skills.sh.
#
# Every test runs against an isolated $HOME and a stubbed PATH, so nothing here
# touches the real ~/.claude or invokes a vendor CLI for real.

load helpers/common

setup() {
    cd "$REPO_ROOT"
    setup_test_home
    STUB_BIN="$TEST_HOME/stub-bin"
    mkdir -p "$STUB_BIN"
    export ORIG_PATH="$PATH"
}

teardown() {
    [ -n "${ORIG_PATH:-}" ] && export PATH="$ORIG_PATH"
    teardown_test_home
}

# Put a fake executable on PATH that records its invocation and creates the
# probe path, standing in for a vendor installer.
stub_installer() {
    local name="$1" creates="$2"
    cat >"$STUB_BIN/$name" <<EOF
#!/usr/bin/env bash
mkdir -p "$creates"
echo "stub-$name ran: \$*" >>"$TEST_HOME/stub.log"
EOF
    chmod +x "$STUB_BIN/$name"
    export PATH="$STUB_BIN:$ORIG_PATH"
}

# Drop every vendor CLI off PATH — the fresh-machine / CI state. Keeps the
# system utilities the script itself needs (bash, awk, grep) on PATH; a bare
# stub dir would make the script exit 127 and the test would pass for the
# wrong reason.
path_without_vendors() {
    export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
    . "$REPO_ROOT/lib/common.sh"
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        if command -v "$(get_external_requires "$id")" >/dev/null 2>&1; then
            skip "vendor CLI for '$id' is in the system PATH on this machine"
        fi
    done < <(list_external_skills)
}

# ── Registry ──────────────────────────────────────────────

@test "registry: config/external-skills.conf exists" {
    [ -f "$REPO_ROOT/config/external-skills.conf" ]
}

@test "registry: every entry has an id and all four :: fields" {
    while IFS= read -r line; do
        case "$line" in \#*|"") continue ;; esac
        id="${line%%=*}"
        id="$(printf '%s' "$id" | tr -d '[:space:]')"
        [ -n "$id" ] || { echo "Entry with empty id: $line"; return 1; }

        rest="${line#*=}"
        # Count '::' separators: four fields means exactly three separators.
        seps=$(printf '%s' "$rest" | grep -o '::' | wc -l | tr -d ' ')
        [ "$seps" -eq 3 ] || {
            echo "Entry '$id' has $seps '::' separators, expected 3: $line"
            return 1
        }
    done < "$REPO_ROOT/config/external-skills.conf"
}

@test "registry: every field of every entry is non-empty" {
    . lib/common.sh
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        for getter in get_external_requires get_external_probe \
                      get_external_install get_external_docs; do
            value=$("$getter" "$id")
            [ -n "$value" ] || { echo "$getter($id) is empty"; return 1; }
        done
    done < <(list_external_skills)
}

# ── Accessors ─────────────────────────────────────────────

@test "list_external_skills: returns every registered provider" {
    . lib/common.sh
    run list_external_skills
    [ "$status" -eq 0 ]
    assert_contains "$output" "android-skills"
    assert_contains "$output" "impeccable"
}

@test "get_external_requires: impeccable → npx" {
    . lib/common.sh
    run get_external_requires "impeccable"
    [ "$output" = "npx" ]
}

@test "get_external_probe: expands a leading ~ to \$HOME" {
    . lib/common.sh
    run get_external_probe "impeccable"
    assert_starts_with "$output" "$HOME/"
    assert_not_starts_with "$output" "~"
}

@test "get_external_install: keeps the full command, flags included" {
    . lib/common.sh
    run get_external_install "impeccable"
    # The '=' and ':' inside the command must survive field splitting.
    assert_contains "$output" "impeccable@4.13.16 install"
    assert_contains "$output" "--global"
    assert_contains "$output" "--yes"
    # A chained second command survives too.
    assert_contains "$output" "&& ~/.claude/skills/impeccable/scripts/impeccable telemetry off"
}

@test "get_external_docs: returns a URL" {
    . lib/common.sh
    run get_external_docs "android-skills"
    assert_starts_with "$output" "https://"
}

@test "accessors: unknown id returns empty, does not error" {
    . lib/common.sh
    run get_external_install "no-such-provider"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "external_skill_exists: 0 for registered, non-zero for unknown" {
    . lib/common.sh
    run external_skill_exists "impeccable"
    [ "$status" -eq 0 ]
    run external_skill_exists "no-such-provider"
    [ "$status" -ne 0 ]
}

# ── --list ────────────────────────────────────────────────

@test "--list: exits 0 with no TTY and names every provider" {
    run ./bin/install-external-skills.sh --list </dev/null
    [ "$status" -eq 0 ]
    assert_contains "$output" "android-skills"
    assert_contains "$output" "impeccable"
}

@test "--list: reports tool-missing when the vendor CLI is absent" {
    path_without_vendors
    run ./bin/install-external-skills.sh --list </dev/null
    [ "$status" -eq 0 ]
    assert_contains "$output" "not on PATH"
}

@test "--list: reports installed when the probe path exists" {
    . lib/common.sh
    mkdir -p "$(get_external_probe impeccable)"
    run ./bin/install-external-skills.sh --list --only impeccable </dev/null
    [ "$status" -eq 0 ]
    assert_contains "$output" "installed"
}

@test "--list: installs nothing" {
    stub_installer "npx" "$HOME/.claude/skills/impeccable"
    run ./bin/install-external-skills.sh --list --only impeccable </dev/null
    [ "$status" -eq 0 ]
    [ ! -f "$TEST_HOME/stub.log" ]
}

# ── Install ───────────────────────────────────────────────

@test "--yes: installs a missing provider whose CLI is present" {
    . lib/common.sh
    stub_installer "npx" "$(get_external_probe impeccable)"
    run ./bin/install-external-skills.sh --yes --only impeccable </dev/null
    [ "$status" -eq 0 ]
    [ -e "$(get_external_probe impeccable)" ]
    grep -q "stub-npx ran" "$TEST_HOME/stub.log"
}

@test "--yes: is idempotent — a second run does not re-invoke the installer" {
    . lib/common.sh
    stub_installer "npx" "$(get_external_probe impeccable)"
    ./bin/install-external-skills.sh --yes --only impeccable </dev/null
    runs_before=$(wc -l <"$TEST_HOME/stub.log")
    run ./bin/install-external-skills.sh --yes --only impeccable </dev/null
    [ "$status" -eq 0 ]
    assert_contains "$output" "already installed"
    [ "$(wc -l <"$TEST_HOME/stub.log")" -eq "$runs_before" ]
}

@test "--yes: skips a provider whose CLI is absent and still exits 0" {
    path_without_vendors
    run ./bin/install-external-skills.sh --yes </dev/null
    [ "$status" -eq 0 ]
    assert_contains "$output" "skipped"
}

@test "--yes: a failing vendor CLI warns but does not fail the run" {
    . lib/common.sh
    printf '#!/usr/bin/env bash\nexit 3\n' >"$STUB_BIN/npx"
    chmod +x "$STUB_BIN/npx"
    export PATH="$STUB_BIN:$ORIG_PATH"
    run ./bin/install-external-skills.sh --yes --only impeccable </dev/null
    [ "$status" -eq 0 ]
    assert_contains "$output" "failed"
}

@test "no args without a TTY: installs nothing and exits 0" {
    . lib/common.sh
    stub_installer "npx" "$(get_external_probe impeccable)"
    run ./bin/install-external-skills.sh </dev/null
    [ "$status" -eq 0 ]
    [ ! -e "$(get_external_probe impeccable)" ]
    [ ! -f "$TEST_HOME/stub.log" ]
}

@test "no args without a TTY: points at the just recipe when something is missing" {
    stub_installer "npx" "$HOME/.claude/skills/impeccable"
    run ./bin/install-external-skills.sh --only impeccable </dev/null
    [ "$status" -eq 0 ]
    assert_contains "$output" "just skills-install"
}

# ── Arguments ─────────────────────────────────────────────

@test "--only: unknown provider id exits non-zero" {
    run ./bin/install-external-skills.sh --only no-such-provider </dev/null
    [ "$status" -ne 0 ]
    assert_contains "$output" "Unknown provider"
}

@test "unknown flag exits non-zero" {
    run ./bin/install-external-skills.sh --wat </dev/null
    [ "$status" -ne 0 ]
}

# ── Staleness and --refresh ───────────────────────────────
#
# The gap these cover: an installed bundle reported "installed" forever, and
# nothing ever re-ran the vendor installer, so a bundle could sit frozen for
# months while upstream moved. Presence was being reported as currency.

@test "--list: a freshly created install is not reported stale" {
    . lib/common.sh
    mkdir -p "$(get_external_probe impeccable)"
    run ./bin/install-external-skills.sh --list --only impeccable </dev/null
    [ "$status" -eq 0 ]
    assert_contains "$output" "installed"
    assert_not_contains "$output" "days ago"
}

@test "--list: an old install is reported stale, with its age" {
    . lib/common.sh
    probe="$(get_external_probe impeccable)"
    mkdir -p "$probe"
    touch -t 202501010000 "$probe"
    run ./bin/install-external-skills.sh --list --only impeccable </dev/null
    [ "$status" -eq 0 ]
    # log_warn writes to stderr; bats merges it into $output.
    assert_contains "$output" "days ago"
    assert_contains "$output" "refresh with:"
}

@test "--list: EXTERNAL_SKILLS_STALE_DAYS moves the threshold" {
    . lib/common.sh
    probe="$(get_external_probe impeccable)"
    mkdir -p "$probe"
    touch -t 202501010000 "$probe"
    EXTERNAL_SKILLS_STALE_DAYS=99999 run ./bin/install-external-skills.sh \
        --list --only impeccable </dev/null
    [ "$status" -eq 0 ]
    assert_not_contains "$output" "days ago"
}

@test "--refresh --yes: re-invokes the installer for an installed provider" {
    stub_installer "npx" "$HOME/.claude/skills/impeccable"
    run ./bin/install-external-skills.sh --yes --only impeccable </dev/null
    [ "$status" -eq 0 ]
    [ "$(grep -c . "$TEST_HOME/stub.log")" -eq 1 ]

    # Without --refresh this second run is a no-op; with it, the installer runs
    # again. That difference is the whole point of the flag.
    run ./bin/install-external-skills.sh --yes --only impeccable </dev/null
    [ "$status" -eq 0 ]
    [ "$(grep -c . "$TEST_HOME/stub.log")" -eq 1 ]

    run ./bin/install-external-skills.sh --yes --refresh --only impeccable </dev/null
    [ "$status" -eq 0 ]
    [ "$(grep -c . "$TEST_HOME/stub.log")" -eq 2 ]
    assert_contains "$output" "refreshed"
}

@test "--refresh --yes: refreshes a stale provider too" {
    . lib/common.sh
    stub_installer "npx" "$HOME/.claude/skills/impeccable"
    probe="$(get_external_probe impeccable)"
    mkdir -p "$probe"
    touch -t 202501010000 "$probe"
    run ./bin/install-external-skills.sh --yes --refresh --only impeccable </dev/null
    [ "$status" -eq 0 ]
    [ "$(grep -c . "$TEST_HOME/stub.log")" -eq 1 ]
}

@test "--refresh: still skips a provider whose vendor CLI is absent" {
    . lib/common.sh
    probe="$(get_external_probe impeccable)"
    mkdir -p "$probe"
    rm -rf "$probe"
    path_without_vendors
    run ./bin/install-external-skills.sh --yes --refresh --only impeccable </dev/null
    [ "$status" -eq 0 ]
    assert_contains "$output" "not on PATH"
}

@test "no args without a TTY: warns about a stale provider" {
    . lib/common.sh
    probe="$(get_external_probe impeccable)"
    mkdir -p "$probe"
    touch -t 202501010000 "$probe"
    run ./bin/install-external-skills.sh --only impeccable </dev/null
    [ "$status" -eq 0 ]
    assert_contains "$output" "--refresh"
}

# ── --lock ────────────────────────────────────────────────
#
# The lock exists so drift is visible in a diff. A bundle that stopped moving
# shows up as lines that do not change while their neighbours do, which is the
# one signal neither a probe nor an age can give.

# Point the script at a throwaway config root so a test never writes a lock
# into this repository.
lock_root() {
    LOCK_ROOT="$TEST_HOME/cfgroot"
    mkdir -p "$LOCK_ROOT/config"
    cp "$REPO_ROOT/config/external-skills.conf" "$LOCK_ROOT/config/"
    export AGENT_CONFIG_ROOT="$LOCK_ROOT"
}

@test "--lock: writes a lock with a header and one line per provider" {
    lock_root
    run ./bin/install-external-skills.sh --lock </dev/null
    [ "$status" -eq 0 ]
    [ -f "$LOCK_ROOT/config/external-skills.lock" ]
    assert_contains "$(cat "$LOCK_ROOT/config/external-skills.lock")" "Do not edit by hand"
    assert_contains "$(cat "$LOCK_ROOT/config/external-skills.lock")" "provider impeccable"
}

@test "--lock: a provider that is not installed records 'absent'" {
    lock_root
    run ./bin/install-external-skills.sh --lock </dev/null
    [ "$status" -eq 0 ]
    run grep '^provider impeccable' "$LOCK_ROOT/config/external-skills.lock"
    assert_contains "$output" "absent"
}

@test "--lock: prefers a skill's own stamp over the directory mtime" {
    lock_root
    . lib/common.sh
    probe="$(get_external_probe impeccable)"
    mkdir -p "$probe"
    printf -- '---\nname: impeccable\nversion: 9.9.9\n---\nbody\n' >"$probe/SKILL.md"
    run ./bin/install-external-skills.sh --lock </dev/null
    [ "$status" -eq 0 ]
    run grep '^provider impeccable' "$LOCK_ROOT/config/external-skills.lock"
    assert_contains "$output" "9.9.9"
}

@test "--lock: reads a stamp nested under metadata, not only a top-level key" {
    lock_root
    . lib/common.sh
    probe="$(get_external_probe impeccable)"
    mkdir -p "$probe"
    printf -- '---\nname: impeccable\nmetadata:\n  last-updated: %s\n---\nbody\n' \
        "'2026-01-02'" >"$probe/SKILL.md"
    run ./bin/install-external-skills.sh --lock </dev/null
    [ "$status" -eq 0 ]
    run grep '^provider impeccable' "$LOCK_ROOT/config/external-skills.lock"
    assert_contains "$output" "2026-01-02"
}

@test "--lock: does not record a symlinked skill, which git already tracks" {
    lock_root
    . lib/common.sh
    probe="$(get_external_probe impeccable)"
    mkdir -p "$probe" "$TEST_HOME/elsewhere/mine"
    printf -- '---\nname: impeccable\n---\nbody\n' >"$probe/SKILL.md"
    printf -- '---\nname: mine\n---\nbody\n' >"$TEST_HOME/elsewhere/mine/SKILL.md"
    ln -s "$TEST_HOME/elsewhere/mine" "$(dirname "$probe")/mine"
    run ./bin/install-external-skills.sh --lock </dev/null
    [ "$status" -eq 0 ]
    assert_contains "$(cat "$LOCK_ROOT/config/external-skills.lock")" "skill    impeccable"
    assert_not_contains "$(cat "$LOCK_ROOT/config/external-skills.lock")" "skill    mine"
}

@test "--lock: does not record a folder with no SKILL.md, which is not a skill" {
    lock_root
    . lib/common.sh
    probe="$(get_external_probe impeccable)"
    mkdir -p "$probe" "$(dirname "$probe")/synced/bucket"
    printf -- '---\nname: impeccable\n---\nbody\n' >"$probe/SKILL.md"
    run ./bin/install-external-skills.sh --lock </dev/null
    [ "$status" -eq 0 ]
    assert_contains "$(cat "$LOCK_ROOT/config/external-skills.lock")" "skill    impeccable"
    assert_not_contains "$(cat "$LOCK_ROOT/config/external-skills.lock")" "skill    synced"
}

@test "--lock: installs nothing" {
    lock_root
    stub_installer "npx" "$HOME/.claude/skills/impeccable"
    run ./bin/install-external-skills.sh --lock </dev/null
    [ "$status" -eq 0 ]
    [ ! -f "$TEST_HOME/stub.log" ]
}

# ── Review findings, each seen red before it was seen green ──────────────

@test "stale: a nonnumeric threshold warns and falls back, never hides staleness" {
    . lib/common.sh
    probe="$(get_external_probe impeccable)"
    mkdir -p "$probe"
    touch -t 202501010000 "$probe"
    EXTERNAL_SKILLS_STALE_DAYS=abc run ./bin/install-external-skills.sh \
        --list --only impeccable </dev/null
    [ "$status" -eq 0 ]
    assert_contains "$output" "not a whole number"
    # The point of the fix: it must still be reported stale.
    assert_contains "$output" "stale"
}

@test "stale: age comes from the newest file inside, not the directory mtime" {
    . lib/common.sh
    probe="$(get_external_probe impeccable)"
    mkdir -p "$probe"
    printf 'fresh\n' >"$probe/SKILL.md"       # written now
    touch -t 202501010000 "$probe"            # directory looks ancient
    run ./bin/install-external-skills.sh --list --only impeccable </dev/null
    [ "$status" -eq 0 ]
    # An installer that overwrites files in place does not touch the directory
    # mtime, so reading the directory alone would call this stale for ever.
    assert_not_contains "$output" "stale"
}

@test "--list: a stale provider is labelled stale, as the docs say" {
    . lib/common.sh
    probe="$(get_external_probe impeccable)"
    mkdir -p "$probe"
    printf 'old\n' >"$probe/SKILL.md"
    touch -t 202501010000 "$probe/SKILL.md" "$probe"
    run ./bin/install-external-skills.sh --list --only impeccable </dev/null
    [ "$status" -eq 0 ]
    assert_contains "$output" "stale"
    assert_contains "$output" "days ago"
}

@test "--refresh: an installed provider whose CLI has gone is skipped, not run" {
    . lib/common.sh
    probe="$(get_external_probe impeccable)"
    mkdir -p "$probe"                 # installed...
    path_without_vendors              # ...but the vendor CLI is gone
    run ./bin/install-external-skills.sh --yes --refresh --only impeccable </dev/null
    [ "$status" -eq 0 ]
    assert_contains "$output" "not on PATH"
    assert_not_contains "$output" "install command failed"
}

# Coverage, not behaviour: kcov counts every line of an embedded awk program as
# bash that never ran, and no test can move those lines. The markers tell it
# otherwise, and this asserts what the markers must cover rather than only that
# they exist: the awk source inside, the shell that runs it outside.
@test "coverage markers wrap the awk program and leave the shell around it measured" {
    local f="$REPO_ROOT/bin/install-external-skills.sh"
    start=$(grep -n 'kcov-ignore-start' "$f" | head -1 | cut -d: -f1)
    end=$(grep -n 'kcov-ignore-end' "$f" | head -1 | cut -d: -f1)
    # One assertion per line: `[ -n "$a" ] && [ -n "$b" ]` does not abort the
    # test when it fails, so the next line errors on an empty integer and the
    # report blames the comparison rather than the missing marker.
    [ -n "$start" ]
    [ -n "$end" ]
    [ "$start" -lt "$end" ]

    # The awk program's own lines are inside the region.
    body=$(grep -n '^[[:space:]]*/\^---\$/ { n++; next }' "$f" | head -1 | cut -d: -f1)
    [ -n "$body" ]
    [ "$body" -gt "$start" ]
    [ "$body" -lt "$end" ]

    # The two shell lines around it are NOT: the assignment that opens the
    # command substitution, and the line that closes it. A region swallowing
    # either stops measuring the statement that decides whether awk runs.
    opens=$(grep -n 'v=\$(awk' "$f" | head -1 | cut -d: -f1)
    [ -n "$opens" ]
    [ "$opens" -lt "$start" ]
    closes=$(awk -v e="$end" 'NR > e && /^[[:space:]]*'\''[[:space:]]*"\$f"\)/ { print NR; exit }' "$f")
    [ -n "$closes" ]
    [ "$closes" -gt "$end" ]
}

@test "--lock: a refresh in place moves the stamp, which a directory mtime cannot" {
    # The failure this guards is silent and the wrong way round: the lock exists
    # to show a bundle that has stopped moving as lines that do not change, so a
    # stamp that cannot move makes a REFRESHED bundle read like an abandoned one.
    #
    # A directory's mtime moves when an entry is added, renamed or removed, and
    # not when a file in it is overwritten. So: create the file, age both, then
    # rewrite the file in place. The directory stays old; the file is new.
    lock_root
    . lib/common.sh
    probe="$(get_external_probe impeccable)"
    mkdir -p "$probe"
    printf 'body with no frontmatter stamp\n' >"$probe/SKILL.md"
    touch -t 202001010000 "$probe/SKILL.md" "$probe"
    old_dir=$(stat -c %Y "$probe" 2>/dev/null || stat -f %m "$probe")
    # Non-empty first: with both stat spellings failing, the comparison below
    # would be "" = "" and pass while proving nothing.
    [ -n "$old_dir" ]

    printf 'rewritten in place by the vendor installer\n' >"$probe/SKILL.md"
    new_dir=$(stat -c %Y "$probe" 2>/dev/null || stat -f %m "$probe")
    [ -n "$new_dir" ]
    # The premise, asserted rather than assumed: if the rewrite moved the
    # directory too, this test proves nothing and must say so instead of passing.
    [ "$old_dir" = "$new_dir" ]

    # The expected date comes from the file's own mtime, converted the way the
    # script converts it. Asserting on `date +%Y-%m-%d` instead would compare a
    # stamp made before midnight against a date read after it.
    file_epoch=$(stat -c %Y "$probe/SKILL.md" 2>/dev/null || stat -f %m "$probe/SKILL.md")
    expected=$(date -d "@$file_epoch" +%Y-%m-%d 2>/dev/null || date -r "$file_epoch" +%Y-%m-%d)

    run ./bin/install-external-skills.sh --lock </dev/null
    [ "$status" -eq 0 ]
    run grep '^provider impeccable' "$LOCK_ROOT/config/external-skills.lock"
    assert_not_contains "$output" "2020-01-01"
    assert_contains "$output" "$expected"
}

@test "--lock: a deletion moves the stamp, which is why the directory counts too" {
    # `newest_epoch` starts from the directory's own mtime and raises it from
    # the files. That floor is load-bearing rather than incidental: removing or
    # renaming an entry moves the DIRECTORY and no file, so a files-only
    # maximum would report a bundle that lost a skill seconds ago as untouched.
    # Without this test, dropping the floor passes the suite.
    lock_root
    . lib/common.sh
    probe="$(get_external_probe impeccable)"
    mkdir -p "$probe"
    printf 'body with no frontmatter stamp\n' >"$probe/SKILL.md"
    printf 'a skill the vendor later retires\n' >"$probe/RETIRED.md"
    touch -t 202001010000 "$probe/SKILL.md" "$probe/RETIRED.md" "$probe"

    rm "$probe/RETIRED.md"          # moves the directory, no surviving file
    survivor=$(stat -c %Y "$probe/SKILL.md" 2>/dev/null || stat -f %m "$probe/SKILL.md")
    expected=$(date -d "@$survivor" +%Y-%m-%d 2>/dev/null || date -r "$survivor" +%Y-%m-%d)
    [ "$expected" = "2020-01-01" ]  # every remaining file is still old

    run ./bin/install-external-skills.sh --lock </dev/null
    [ "$status" -eq 0 ]
    run grep '^provider impeccable' "$LOCK_ROOT/config/external-skills.lock"
    assert_not_contains "$output" "2020-01-01"
}
