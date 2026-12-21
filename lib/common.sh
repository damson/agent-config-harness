# shellcheck shell=bash
#
# AI Setup — Shared Library
#
# Sourced by every script in bin/ and evals/. Provides:
#   - REPO_ROOT detection (absolute, resolved once)
#   - Domain registry reader
#   - External skill registry reader
#   - Domain detection from project path
#   - Logging helpers (log_info, log_ok, log_warn, log_error)
#   - Dependency guard (require <tool>)
#
# Usage at the top of a script:
#   set -euo pipefail
#   SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   . "$SCRIPT_DIR/../lib/common.sh"

# ── Environment ───────────────────────────────────────────
_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Two roots, because the engine and the config it manages need not be the same
# checkout. HARNESS_ROOT is where these scripts, rubrics and templates live.
# REPO_ROOT is the config repo being managed — its registries, its workspace
# domains, its results. Standalone they are the same directory; a consumer repo
# vendors the harness (a submodule, say) and sets AGENT_CONFIG_ROOT to itself.
HARNESS_ROOT="$(cd "$_lib_dir/.." && pwd)"
REPO_ROOT="${AGENT_CONFIG_ROOT:-$HARNESS_ROOT}"
[ -d "$REPO_ROOT" ] || { printf 'AGENT_CONFIG_ROOT is not a directory: %s\n' "$REPO_ROOT" >&2; exit 1; }
DOMAINS_CONF="$REPO_ROOT/config/domains.conf"
EXTERNAL_SKILLS_CONF="$REPO_ROOT/config/external-skills.conf"
DOMAIN_SIGNALS_CONF="$REPO_ROOT/config/domain-signals.conf"

# ── Logging ───────────────────────────────────────────────
_use_color=1
[ -t 1 ] || _use_color=0

_color() {
    if [ "$_use_color" -eq 1 ]; then printf '\033[%sm' "$1"; fi
}
_reset() {
    if [ "$_use_color" -eq 1 ]; then printf '\033[0m'; fi
}

log_info()  { printf '%s%s%s %s\n' "$(_color '0;34')" "ℹ" "$(_reset)" "$*"; }
log_ok()    { printf '%s%s%s %s\n' "$(_color '0;32')" "✔" "$(_reset)" "$*"; }
log_warn()  { printf '%s%s%s %s\n' "$(_color '0;33')" "⚠" "$(_reset)" "$*" >&2; }
log_error() { printf '%s%s%s %s\n' "$(_color '0;31')" "✗" "$(_reset)" "$*" >&2; exit 1; }

# ── Dependency Guards ─────────────────────────────────────
# require <tool> [install hint]
require() {
    local tool="$1"
    local hint="${2:-}"
    if ! command -v "$tool" >/dev/null 2>&1; then
        if [ -n "$hint" ]; then
            log_error "Required tool '$tool' not found. Install: $hint"
        else
            log_error "Required tool '$tool' not found in PATH"
        fi
    fi
}

# ── Path Resolution ───────────────────────────────────────
# A stored symlink target is a string, not a location: it may be relative to
# the link's own directory, and it may reach a tree through a parent that is
# itself a link. Both forms defeat a prefix test, so anything deciding what a
# link is allowed to reach resolves it here first.

# canonical_entry <path> — <path> with its parent directory canonicalized and
# its final component left alone, so a link is named rather than followed.
# A path whose parent does not exist is returned as given, dot-dots included,
# and a caller testing containment refuses those rather than trusting them.
canonical_entry() {
    local p="$1" dir base phys
    # A command substitution drops every trailing newline, and a path component
    # may end in one. `dirname`, `basename` and `pwd` each print exactly one
    # terminator of their own, so a sentinel plus one strip gives the name as
    # stored; without it, a directory called `dir<newline>` is read as `dir`,
    # which may be a different entry altogether. (`readlink` is the exception
    # that cannot be read this way on BSD, so nothing here depends on it.)
    dir=$(dirname "$p"; printf x); dir=${dir%x}; dir=${dir%$'\n'}
    base=$(basename "$p"; printf x); base=${base%x}; base=${base%$'\n'}

    # `cd -P`, not a bare cd: the shell's default is LOGICAL, so `cd alias/..`
    # normalises the dot-dot against the current path and lands in the link's
    # parent rather than in the physical parent of what it points at. `pwd -P`
    # then prints that wrong directory faithfully. Anything deciding where a
    # path really is has to traverse the way the kernel does.
    if phys=$(cd -P "$dir" 2>/dev/null && pwd -P && printf x); then
        phys=${phys%x}; phys=${phys%$'\n'}
        printf '%s/%s' "$phys" "$base"
    else
        printf '%s' "$p"
    fi
}

# resolve_link_target <link> — the absolute path a symlink names, one hop,
# with its parent canonicalized. One hop is what the ownership and containment
# questions need: they ask where this link points, not what the whole chain
# ends at.
resolve_link_target() {
    local dest="$1" target
    target="$(readlink "$dest")"
    case "$target" in
        /*) : ;;
        *) target="$(dirname "$dest")/$target" ;;
    esac
    canonical_entry "$target"
}

# resolve_link_chain <path> — the path a chain of symlinks ENDS at, resolved
# one hop at a time. Non-zero, printing nothing, when the chain does not settle
# within the hop limit, which is what a loop looks like from here.
#
# One hop answers "where does this link point"; a containment question needs
# this instead, because a link to a neighbour that is itself a link out of the
# tree satisfies every one-hop test, and anything that reads the file, `cp`
# included, follows the whole chain anyway.
resolve_link_chain() {
    local p="$1" hops=0 candidate
    while [ "$hops" -lt 32 ]; do
        # Canonicalize FIRST, then ask whether what came back is a link. The
        # other order returns a path nothing has checked: canonicalizing a
        # parent can name a different entry from the one the kernel walks,
        # because a command substitution cannot carry a trailing newline, and
        # that entry can be a link out of the tree. Measured: with `.claude`
        # pointing at an inside directory whose name ends in a newline, the
        # trimmed name selected a neighbouring `settings.json` that was a link
        # to an outside file, and it passed every containment test.
        candidate=$(canonical_entry "$p")
        if [ ! -L "$candidate" ]; then
            printf '%s' "$candidate"
            return 0
        fi
        p=$(resolve_link_target "$candidate")
        hops=$((hops + 1))
    done
    return 1
}

# ── Registry Reader ───────────────────────────────────────
# Each function trims whitespace; comments (#) and blank lines are ignored.

# Internal: fail unless the domain registry is readable.
#
# Every reader below is "_iter_registry | awk", and a pipeline reports awk's
# status. Guarding inside _iter_registry printed the error from the left-hand
# subshell and the reader still exited 0 with no output, so a caller looping
# over the result did nothing and said nothing about it. The guard belongs in
# the caller's own shell, before the pipe.
_require_registry() {
    [ -f "$DOMAINS_CONF" ] || log_error "Domain registry not found at $DOMAINS_CONF"
}

# Internal: emit each non-comment, non-blank line of domains.conf
_iter_registry() {
    # Strip leading/trailing whitespace; skip comments and blank lines
    awk '
        # kcov-ignore-start
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*$/  { next }
        { print }
    ' "$DOMAINS_CONF"
    # kcov-ignore-end
}

# list_domains → prints one domain name per line
list_domains() {
    _require_registry
    _iter_registry | awk -F= '{
        # kcov-ignore-start
        gsub(/[[:space:]]/, "", $1)
        print $1
    }'
    # kcov-ignore-end
}

# get_domain_workspaces <domain> → prints every path the domain answers to, one
# per line, in registry order. The FIRST is canonical: the managed files live
# there. Any others are detection aliases — folder names a project may sit under,
# holding no config and not required to exist in this repo.
get_domain_workspaces() {
    local domain="$1"
    _require_registry
    _iter_registry | awk -F'[=:]' -v d="$domain" '
        # kcov-ignore-start
        {
            gsub(/[[:space:]]/, "", $1)
            if ($1 == d) {
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2)
                n = split($2, parts, ",")
                for (i = 1; i <= n; i++) {
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", parts[i])
                    if (parts[i] != "") print parts[i]
                }
                exit
            }
        }
    '
    # kcov-ignore-end
}

# get_domain_workspace <domain> → the canonical workspace path. Callers that
# read, write or score a domain's files want this one, never an alias.
get_domain_workspace() {
    # The guard again, because this wraps a pipe of its own: the one inside
    # get_domain_workspaces fires in the left-hand subshell, and head returns 0
    # on empty input, so without this the caller is handed success and no path.
    _require_registry
    get_domain_workspaces "$1" | head -1
}

# get_domain_files <domain> → prints repo-side (dest) filenames, one per line.
# Supports optional source>dest mapping: "AGENTS.md>sub/CLAUDE.md" emits "sub/CLAUDE.md".
get_domain_files() {
    local domain="$1"
    _require_registry
    _iter_registry | awk -F'[=:]' -v d="$domain" '
        # kcov-ignore-start
        {
            gsub(/[[:space:]]/, "", $1)
            if ($1 == d) {
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", $3)
                n = split($3, parts, ",")
                for (i = 1; i <= n; i++) {
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", parts[i])
                    if (index(parts[i], ">") > 0) {
                        split(parts[i], m, ">")
                        gsub(/^[[:space:]]+|[[:space:]]+$/, "", m[2])
                        print m[2]
                    } else {
                        print parts[i]
                    }
                }
                exit
            }
        }
    '
    # kcov-ignore-end
}

# get_domain_file_src <domain> <repo_file> → prints the project-side filename.
# Returns repo_file unchanged when no mapping is defined for it.
get_domain_file_src() {
    local domain="$1" repo_file="$2"
    _require_registry
    _iter_registry | awk -F'[=:]' -v d="$domain" -v dst="$repo_file" '
        # kcov-ignore-start
        {
            gsub(/[[:space:]]/, "", $1)
            if ($1 == d) {
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", $3)
                n = split($3, parts, ",")
                for (i = 1; i <= n; i++) {
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", parts[i])
                    if (index(parts[i], ">") > 0) {
                        split(parts[i], m, ">")
                        gsub(/^[[:space:]]+|[[:space:]]+$/, "", m[1])
                        gsub(/^[[:space:]]+|[[:space:]]+$/, "", m[2])
                        if (m[2] == dst) { print m[1]; exit }
                    } else {
                        if (parts[i] == dst) { print dst; exit }
                    }
                }
                print dst
                exit
            }
        }
    '
    # kcov-ignore-end
}

# get_domain_flags <domain> → prints the domain's flags, one per line.
#
# Flags are an OPTIONAL fourth field: `name = workspace : files : flag, flag`.
# Every reader above splits on the same [=:] and looks at $1 to $3 only, so a
# line that grows a fourth field means exactly what it meant before to all of
# them. A domain with no flags prints nothing.
#
# The only flag today is `template`, which tells the eval that the domain's
# files ship to be filled in. It is registry-side on purpose: a scored file
# that declared itself a template could talk its way out of the rubric.
get_domain_flags() {
    local domain="$1"
    _require_registry
    _iter_registry | awk -F'[=:]' -v d="$domain" '
        # kcov-ignore-start
        {
            gsub(/[[:space:]]/, "", $1)
            if ($1 == d) {
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", $4)
                n = split($4, parts, ",")
                for (i = 1; i <= n; i++) {
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", parts[i])
                    if (parts[i] != "") print parts[i]
                }
                exit
            }
        }
    '
    # kcov-ignore-end
}

# domain_has_flag <domain> <flag> → 0 when the domain carries the flag.
#
# Call it in a condition (`if domain_has_flag ...`), never as a bare statement:
# a domain without the flag returns 1, which under `set -e` would end the
# caller instead of answering it.
domain_has_flag() {
    local domain="$1" flag="$2"
    _require_registry
    get_domain_flags "$domain" | grep -qx "$flag"
}

# domain_exists <domain> → 0 if found, 1 otherwise
domain_exists() {
    local domain="$1"
    # Same shape, and here the wrong answer is worse than an empty one: grep
    # finds nothing in a missing registry and the caller is told the domain
    # does not exist, which is not what was measured.
    _require_registry
    list_domains | grep -qx "$domain"
}

# ── External Skill Registry ───────────────────────────────
# Lines are "<id> = <requires> :: <probe> :: <install> :: <docs>".
# Field 3 (<install>) may itself contain '=' and ':', so the id is split off on
# the FIRST '=' only and the remainder is split on '::'.

# Internal: fail unless the external skill registry is readable — same pipeline
# reasoning as _require_registry above.
_require_external() {
    [ -f "$EXTERNAL_SKILLS_CONF" ] ||
        log_error "External skill registry not found at $EXTERNAL_SKILLS_CONF"
}

# Internal: emit each non-comment, non-blank line of external-skills.conf
_iter_external() {
    awk '
        # kcov-ignore-start
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*$/ { next }
        { print }
    ' "$EXTERNAL_SKILLS_CONF"
    # kcov-ignore-end
}

# list_external_skills → prints one provider id per line
list_external_skills() {
    _require_external
    _iter_external | awk -F= '{
        # kcov-ignore-start
        gsub(/[[:space:]]/, "", $1)
        print $1
    }'
    # kcov-ignore-end
}

# Internal: _external_field <id> <n> → prints the nth '::' field for that id
_external_field() {
    local id="$1" n="$2"
    _require_external
    _iter_external | awk -v want="$id" -v n="$n" '
        # kcov-ignore-start
        {
            eq = index($0, "=")
            if (eq == 0) next
            key = substr($0, 1, eq - 1)
            gsub(/[[:space:]]/, "", key)
            if (key != want) next
            rest = substr($0, eq + 1)
            count = split(rest, f, /[[:space:]]*::[[:space:]]*/)
            if (n > count) exit
            val = f[n]
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)
            print val
            exit
        }
    '
    # kcov-ignore-end
}

# get_external_requires <id> → command that must be on PATH
get_external_requires() { _external_field "$1" 1; }

# get_external_probe <id> → path that exists once installed ('~' expanded)
get_external_probe() {
    local probe
    probe=$(_external_field "$1" 2)
    printf '%s\n' "${probe/#\~/$HOME}"
}

# get_external_install <id> → install command, run verbatim
get_external_install() { _external_field "$1" 3; }

# get_external_docs <id> → documentation URL
get_external_docs() { _external_field "$1" 4; }

# external_skill_exists <id> → 0 if registered, 1 otherwise
external_skill_exists() {
    _require_external
    list_external_skills | grep -qx "$1"
}

# ── Domain Detection ──────────────────────────────────────
# detect_domain <project_path>
#
# Splits the path into components and checks each against every name a domain
# answers to: its own name, plus the leaf of each workspace path it registers.
# A component matches if the name appears as a substring of it (so "acme-mobile"
# matches "mobile", and a project under "web/" matches a domain that registers
# "workspace/web"). Two aliases of the SAME domain are not a conflict. Ambiguity
# — components matching two different domains — returns non-zero with an error.
detect_domain() {
    local path="$1"
    [ -n "$path" ] || { log_warn "detect_domain: empty path"; return 1; }

    # "<alias> <domain>" pairs: the domain name, plus the leaf of each EXTRA
    # workspace path. The canonical path's leaf is deliberately not an alias —
    # the domain name already covers it, and a canonical leaf that is a common
    # word (a domain rooted at "docs", say) would otherwise match every project
    # with a directory by that name and make real paths ambiguous.
    local aliases=""
    local d ws first
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        aliases="${aliases}${d} ${d}"$'\n'
        first=1
        while IFS= read -r ws; do
            [ -n "$ws" ] || continue
            if [ "$first" -eq 1 ]; then first=0; continue; fi
            aliases="${aliases}${ws##*/} ${d}"$'\n'
        done < <(get_domain_workspaces "$d")
    done < <(list_domains)

    # Split the path into components on '/'
    local components=()
    local IFS='/'
    read -r -a components <<<"$path"
    unset IFS

    # Longest alias first, so a specific one wins over a shorter one it contains
    # ("backend-node" before "node"). Matches collapse to their domain, so two
    # aliases of one domain record it once.
    local sorted_aliases
    sorted_aliases=$(printf '%s' "$aliases" | grep -v '^$' \
        | awk '{ print length($1), $0 }' | sort -rn | cut -d' ' -f2-)

    local matched=""
    local component alias_line alias owner
    for component in "${components[@]}"; do
        [ -n "$component" ] || continue
        while IFS= read -r alias_line; do
            [ -n "$alias_line" ] || continue
            alias="${alias_line%% *}"
            owner="${alias_line##* }"
            case "$component" in
                *"$alias"*)
                    case " $matched " in
                        *" $owner "*) ;;  # domain already recorded
                        *) matched="${matched}${matched:+ }$owner" ;;
                    esac
                    ;;
            esac
        done <<<"$sorted_aliases"
    done

    # Count tokens in matched
    local count=0
    [ -n "$matched" ] && count=$(printf '%s\n' "$matched" | wc -w | tr -d ' ')

    case "$count" in
        0) log_warn "detect_domain: no registered domain matched '$path'"; return 1 ;;
        1) printf '%s\n' "$matched"; return 0 ;;
        *) log_warn "detect_domain: ambiguous path '$path' matched: $matched"; return 1 ;;
    esac
}

# ── Domain signals ────────────────────────────────────────
# config/domain-signals.conf says what a project of each domain CONTAINS, so a
# project is recognised wherever it sits rather than only under its domain's
# folder. Optional: without the file nothing is detected and nothing fails.
#
#   <domain> = <signal> ; <signal> ; ...
#   <signal> = <file name glob>                     the file exists
#            | <file name glob> ~ <ERE>             ...and a line of it matches
#            | <file name glob> ~ <ERE> !~ <ERE>    ...and no line matches the second
#
# A domain matches when any signal holds in any one file. The exclusion is per
# file, so a monorepo whose web app and mobile app each have a package.json
# matches both domains. `;` separates signals because a regular expression may
# contain a comma.

# list_matching_domains <dir> → each domain with a signal that holds in <dir>,
# in the order the signals file lists them. A glob is looked for at the
# project's root and up to two folders below, which covers a module
# (app/build.gradle.kts) and a monorepo's packages (apps/web/package.json)
# without walking the whole tree; dependency, build and VCS folders are pruned,
# and a file of a megabyte or more is never read: no manifest is that large.
# That size cap only holds while every record awk reads is a path the walk
# emitted, which is what the `root` test below enforces: `find -print` ends
# each path with a newline, so a newline INSIDE a name arrives as two records,
# and the second is a bare name awk would open relative to the process's own
# directory rather than this one.
# One walk and one awk pass serve every signal: a hook runs this at every
# session start, so it must not fork per signal.
list_matching_domains() {
    local dir="$1" nl
    [ -f "$DOMAIN_SIGNALS_CONF" ] || return 0
    # Absolute and physical, because the test in the awk body is a path prefix:
    # a relative root is a prefix of its own siblings' paths, and a name can
    # hold no "/", so only an absolute root makes a fragment unable to satisfy
    # it. Resolving also walks a project reached through a symlink, which find
    # does not descend when it is the operand.
    dir=$(cd "$dir" 2>/dev/null && pwd -P) || return 0
    # A name holding the separator `-print` writes is dropped at the walk, not
    # argued about afterwards. The test in the awk body already rejects every
    # fragment a newline leaves behind, for every root a caller passes today,
    # but only through arithmetic between `-maxdepth` and how many components
    # the root has, and a guarantee resting on that is one nobody can read.
    # `-prune` on a file is simply true, which keeps it out of `-print`.
    nl=$(printf '\nx'); nl=${nl%x}
    find "$dir" -maxdepth 3 \( -name node_modules -o -name .git -o -name build \
        -o -name dist -o -name .gradle -o -name "*${nl}*" \) -prune \
        -o -type f -size -1024k -print 2>/dev/null |
    AGENT_SIGNALS_ROOT="$dir" awk -v conf="$DOMAIN_SIGNALS_CONF" '
        # kcov-ignore-start
        function trim(t) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", t); return t }
        function glob2re(g,   i, c, r) {
            r = "^"
            for (i = 1; i <= length(g); i++) {
                c = substr(g, i, 1)
                if (c == "*") r = r "[^/]*"
                else if (c == "?") r = r "[^/]"
                else if (index(".[]^$+(){}|\\", c)) r = r "\\" c
                else r = r c
            }
            return r "$"
        }
        # true when some line of file matches re
        function has(file, re,   line, found) {
            found = 0
            while ((getline line < file) > 0) if (line ~ re) { found = 1; break }
            close(file)
            return found
        }
        BEGIN {
            # Through the environment, not -v, which would expand a backslash
            # in the path and leave every record failing the test below.
            root = ENVIRON["AGENT_SIGNALS_ROOT"]
            # With the separator, so a root of /p cannot accept /package.json,
            # which is what a name ending in a newline leaves behind.
            prefix = (root == "/") ? "/" : root "/"
            n = 0; nd = 0
            while ((getline row < conf) > 0) {
                if (row ~ /^[[:space:]]*#/ || row ~ /^[[:space:]]*$/) continue
                eq = index(row, "="); if (eq == 0) continue
                d = trim(substr(row, 1, eq - 1)); if (d == "") continue
                if (!(d in seen)) { seen[d] = 1; order[++nd] = d }
                k = split(substr(row, eq + 1), parts, ";")
                for (m = 1; m <= k; m++) {
                    sig = trim(parts[m]); if (sig == "") continue
                    ex = ""; x = index(sig, " !~ ")
                    if (x) { ex = trim(substr(sig, x + 4)); sig = trim(substr(sig, 1, x - 1)) }
                    pat = ""; y = index(sig, " ~ ")
                    if (y) { pat = trim(substr(sig, y + 3)); sig = trim(substr(sig, 1, y - 1)) }
                    n++; sd[n] = d; sg[n] = glob2re(sig); sp[n] = pat; sx[n] = ex
                }
            }
            close(conf)
        }
        {
            # Only a path under the directory being walked. A newline inside
            # a name splits one path into two records, and the second is a
            # fragment that would otherwise be opened relative to this
            # process: a bare name, or, where the name ends in the newline, an
            # absolute path of its own. Neither can begin with "<root>/" while
            # the root is absolute, since a name holds no "/".
            if ($0 != root && index($0, prefix) != 1) next
            base = $0; sub(/.*\//, "", base)
            for (m = 1; m <= n; m++) {
                if (sd[m] in hit) continue
                if (base !~ sg[m]) continue
                if (sp[m] != "" && !has($0, sp[m])) continue
                if (sx[m] != "" && has($0, sx[m])) continue
                hit[sd[m]] = 1
            }
        }
        END { for (m = 1; m <= nd; m++) if (order[m] in hit) print order[m] }
    '
    # kcov-ignore-end
}

# ── Skills ────────────────────────────────────────────────
# Emit the absolute path of every skill directory, one per line.
#
# A skill is any directory holding a SKILL.md. They sit either at the top level
# (user-dev/skills/<name>/) or grouped one level down in a container
# (user-dev/skills/<group>/<name>/) so a project-specific set stays together.
# A directory without a SKILL.md is a container to descend into, not a skill.
#
# Only these two depths are searched: the installed layout is FLAT
# (~/.claude/skills/<name>), so grouping is a source-tree convenience and the
# leaf name stays the skill's identity. That makes leaf names globally unique —
# tests/skills.bats enforces it, because a collision would silently overwrite
# one skill's symlink with another's.
list_skill_dirs() {
    # SKILLS_DIR points discovery at a tree this repo does not own — the skills a
    # marketplace installed, say. Unset, it is this repo's own skills.
    local root="${SKILLS_DIR:-$REPO_ROOT/user-dev/skills}"
    [ -d "$root" ] || return 0

    local dir nested
    for dir in "$root"/*/; do
        [ -d "$dir" ] || continue
        if [ -f "$dir/SKILL.md" ]; then
            printf '%s\n' "${dir%/}"
            continue
        fi
        # $dir already ends in "/", so "$dir"/*/ would emit group//first —
        # a path that resolves but never string-matches the same walk done with find.
        for nested in "$dir"*/; do
            [ -f "$nested/SKILL.md" ] || continue
            printf '%s\n' "${nested%/}"
        done
    done
}

# Pull the JSON object out of a model's reply, read from stdin.
#
# The reply is prose-shaped: the object may be wrapped in a ```json fence, or
# preceded by a sentence, or followed by one. Taking "first { to end of input"
# keeps the closing fence and every trailing word, and `jq` then rejects a
# response that was perfectly well formed — silently discarding the score.
#
# So: drop fence markers, then keep the span from the first line holding `{` to
# the last line holding `}`. Handles a single-line object, a pretty-printed one,
# and prose on either side.
extract_json_object() {
    sed '/^[[:space:]]*```/d' | awk '
        # kcov-ignore-start
        { line[NR] = $0
          if (!first && index($0, "{")) first = NR
          if (index($0, "}")) last = NR }
        END { if (!first || !last) exit 1
              for (i = first; i <= last; i++) print line[i] }
    '
    # kcov-ignore-end
}

# ── Marketplace registry (config/marketplaces.conf) ───────

MARKETPLACES_CONF="${MARKETPLACES_CONF:-$REPO_ROOT/config/marketplaces.conf}"

_marketplace_line() {
    [ -f "$MARKETPLACES_CONF" ] || return 1
    grep -E "^[[:space:]]*$1[[:space:]]*=" "$MARKETPLACES_CONF" 2>/dev/null | head -1
}

# Every registered marketplace id, in file order.
list_marketplaces() {
    [ -f "$MARKETPLACES_CONF" ] || return 0
    grep -vE '^[[:space:]]*(#|$)' "$MARKETPLACES_CONF" \
        | sed -E 's/^[[:space:]]*([^=[:space:]]+).*/\1/'
}

# Field 1: the source `claude plugin marketplace add` is given.
get_marketplace_source() {
    _marketplace_line "$1" | awk -F'::' '{print $1}' \
        | sed -E 's/^[^=]*=[[:space:]]*//; s/[[:space:]]*$//'
}

# Field 2: the plugins to install — `*` means every plugin declared.
get_marketplace_plugins() {
    _marketplace_line "$1" | awk -F'::' '{print $2}' | sed -E 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

# Field 3: documentation URL.
get_marketplace_docs() {
    _marketplace_line "$1" | awk -F'::' '{print $3}' | sed -E 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

marketplace_exists() {
    [ -n "$(_marketplace_line "$1")" ]
}
