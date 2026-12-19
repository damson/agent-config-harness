#!/usr/bin/env bash
#
# AI Setup — install the Claude CLI at the pinned version, for action.yml.
#
# Standalone on purpose, like the other Action entry point (bin/eval-action.sh):
# this runs first, inside somebody else's repository, where lib/common.sh would
# resolve REPO_ROOT against a tree that has no domain registry, and where
# ::error:: / ::notice:: annotations are what surfaces in the run UI rather than
# the shared library's terminal logging. Registered as such in
# docs/architecture.md; do not "fix" it by sourcing lib/common.sh.
#
# Usage:
#   CLAUDE_VERSION=2.1.259 ./bin/install-claude-cli.sh
#
# A runner that already carries a `claude` is used only when its version is the
# one requested. Anything else is installed over, because the action hands
# ANTHROPIC_API_KEY to whatever it ends up running, and SECURITY.md promises the
# CLI is pinned. The one outcome this must never produce is a different version
# than requested, silently.

set -euo pipefail

command -v jq >/dev/null || { echo "::error::jq is required"; exit 1; }

version="${CLAUDE_VERSION:-}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || { echo "::error::claude-version must be an exact x.y.z version"; exit 1; }

# The scoring call passes --safe-mode (lib/scoring.sh), a flag the CLI gained in
# the version named below. An older pin installs cleanly and then dies inside the
# first model call, where the message is a CLI usage error that says nothing
# about the pin.
# Compared field by field in bash: this script runs before anything else and on
# a PATH that holds few tools, so it calls no `sort`. Each field is forced to
# base 10, because the shape check above admits a leading zero and `(( 09 ))` is
# an invalid octal literal: the comparison then errors, evaluates false, and
# lets the version it was meant to refuse straight through.
#
# This constant owns the minimum. Everything else that mentions it points here.
MIN_VERSION=2.1.169
read -r want_major want_minor want_patch <<<"${MIN_VERSION//./ }"
read -r has_major has_minor has_patch <<<"${version//./ }"
if (( 10#$has_major < 10#$want_major \
      || (10#$has_major == 10#$want_major && 10#$has_minor < 10#$want_minor) \
      || (10#$has_major == 10#$want_major && 10#$has_minor == 10#$want_minor \
          && 10#$has_patch < 10#$want_patch) )); then
    echo "::error::claude-version must be $MIN_VERSION or newer (requested $version); the eval passes --safe-mode"
    exit 1
fi

# `claude --version` prints something like "2.1.259 (Claude Code)". Take the
# first x.y.z it holds, and treat an unreadable answer as "not the pin".
installed=""
if command -v claude >/dev/null; then
    installed=$(claude --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1) || true
fi

if [ "$installed" = "$version" ]; then
    echo "::notice::Using the pre-installed Claude CLI $installed (matches the requested pin)"
    exit 0
fi

if [ -n "$installed" ]; then
    echo "::notice::Pre-installed Claude CLI is $installed, not the requested $version; installing the pin"
elif command -v claude >/dev/null; then
    echo "::notice::Pre-installed Claude CLI reports no readable version; installing the requested $version"
fi

npm install -g "@anthropic-ai/claude-code@${version}"

# Prove the install produced what was asked for: npm can succeed while an
# earlier copy still wins on PATH, which would put us back where we started.
hash -r 2>/dev/null || true
final=$(claude --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1) || true
if [ "$final" != "$version" ]; then
    echo "::error::Claude CLI is ${final:-unreadable} after installing $version; refusing to score with an unpinned CLI"
    exit 1
fi
echo "::notice::Claude CLI $final installed"
