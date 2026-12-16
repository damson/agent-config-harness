# External skills

Some skill bundles are published by someone else and ship with their own
installer CLI. ai-setup **registers** those instead of copying them in:
`config/external-skills.conf` records how to install each one, and
`bin/install-external-skills.sh` runs it on request.

Installing is always optional. Nothing here is required for `just setup`,
`just check`, or the test suite to pass.

## What is registered

| Provider | Installs | Vendor CLI | Docs |
|---|---|---|---|
| `android-skills` | Google's Android skills (Compose, CameraX, Perfetto, Play policy, …) | `android` | [developer.android.com/studio/cli](https://developer.android.com/studio/cli) |
| `impeccable` | Design direction, critique and anti-pattern detection for frontend work | `npx` | [impeccable.style](https://impeccable.style) |

Getting the vendor CLI when a provider reports `tool-missing`: `npx` ships with
Node. The `android` CLI installs with
```bash
# Apple silicon; swap darwin_arm64 for darwin_x86_64 or linux_x86_64
curl -fsSL https://dl.google.com/android/cli/latest/darwin_arm64/install.sh | bash
```

Both install into `~/.claude/skills/` (and any other agent harness they detect:
`~/.gemini/skills/`, `~/.copilot/skills/`), so they resolve in every project on
that machine, not only in ai-setup. Plugins land elsewhere and are not
registered; see below.

## Commands

```bash
just skills-status      # what is installed, what is missing. Installs nothing
just skills-install     # prompt per provider (needs a terminal)
just skills-install --yes            # install everything missing, no prompts
just skills-install --only impeccable
```

`just setup` reports what is missing and stops there. It never prompts and never
installs; setup has to run unattended in CI.

**Running this without a terminal** (an agent, a script, CI): use `--yes` or
`--only`. The bare `just skills-install` form prompts, and with no TTY it
deliberately does nothing at all rather than guessing.

What happens when things go wrong:

| Situation | Behaviour |
|---|---|
| Vendor CLI not on `PATH` | Reported as `tool-missing`, skipped, exit 0 |
| Install command exits non-zero | Warns with the docs URL, continues to the next provider, exit 0 |
| `--only <unknown-id>` | Errors and exits non-zero, listing the registered ids |
| Probe path exists | Counted as present, and reported as `stale` once it is old enough (see [Refreshing](#refreshing)). Age is not a version check: a **partial** install reads as current, and only the vendor CLI can repair one |

The probe is why `--yes` is safe to repeat. It is also why this script cannot add
a *new* skill from a provider you already have: the probe path is already there,
so the provider is skipped. Run the vendor CLI directly for that.

## Plugins are a different mechanism, and are not registered here

`config/external-skills.conf` cannot express a Claude Code **plugin**, and the
reason is worth knowing before you try.

Installed plugins are recorded in `~/.claude/settings.json` under
`enabledPlugins`, not on disk. The registry's `<probe>` is a path-existence
check (`[ -e "$probe" ]`), so it has nothing truthful to point at:

| Path | After `marketplace add` | After `install` | After `uninstall` |
|---|---|---|---|
| `~/.claude/plugins/marketplaces/<name>` | created | | **survives** |
| `~/.claude/plugins/cache/<name>/<name>` | | created | **survives** |

Both paths outlive an uninstall (verified 2026-08-29). A registry line would
therefore report the plugin as installed forever after the first install, and
`just skills-status` would show a green that means nothing: the failure mode
this repo works hardest to avoid.

Install a plugin by hand, and record it here:

### `i-have-adhd`

Shapes output for a reader with ADHD: action first, numbered steps, no
preamble or recap. Source: [github.com/ayghri/i-have-adhd](https://github.com/ayghri/i-have-adhd).

```bash
claude plugin marketplace add ayghri/i-have-adhd
claude plugin install i-have-adhd@i-have-adhd --yes
```

Both commands are idempotent and exit `0` on a re-run. `--yes` is required
when stdout is not a TTY.

The skill sets `disable-model-invocation: true`, so it only fires on
`/i-have-adhd`. For always-on, create `~/.claude/.i-have-adhd-always`; its
`SessionStart` hook then injects the full ruleset on every
startup/resume/clear/compact. That flag file is **not** tracked here, so a
fresh machine will not have it.

Where its rules meet this repo's own output rules (the verdict budget, the
one-row-per-finding PR reply), the reconciliation is in `user-dev/CLAUDE.md`
under "With `i-have-adhd` active". It lives there rather than in the skill
because the plugin is overwritten on update, and user instructions already
outrank skills.

## Why these are not vendored into `user-dev/skills/`

- **They update themselves.** `android skills add` and `npx impeccable update`
  fetch the current version. A copy in git is a snapshot that goes stale silently.
- **They fail the authored-skill bar.** `tests/skills.bats` requires a
  `## Procedure` (or `## Step N`) and a `## When to STOP` heading in every
  `SKILL.md` under `user-dev/skills/`. None of the 22 Android skills carry both.
  Committing them means either a red CI or a weakened test.
- **They would distort the benchmark.** `just eval-skills all` scores every
  skill in that directory. Scoring someone else's writing tells us nothing about
  ours and moves the trend line for the wrong reason.
- **They are large.** The two providers together are roughly 8 MB of vendored
  reference material.

The trade is reproducibility: a clone gets the *instructions* to reach the same
state, not the state itself, and versions can differ between machines. That is
the right trade for a bundle with its own update channel.

## Refreshing

**The registry upgrades as well as installs.** It used to only install, leaving
upgrades to whoever remembered, and that did not work: one bundle in a consuming
repo ran two months behind, missing five skills the vendor had published and
still carrying two it had retired, while the status check printed a tick for it
the whole time.

```bash
./bin/install-external-skills.sh --list                        # status, with each install's age
./bin/install-external-skills.sh --yes --refresh               # re-run every installer
./bin/install-external-skills.sh --yes --refresh --only <id>   # one provider
```

`--refresh` is what makes an already-installed provider actionable. Without it
an install is left alone, which is what keeps `just setup` cheap to re-run, and
a plain `--yes` therefore never reinstalls anything behind your back.

An install older than 30 days reports as `stale` rather than `installed`, both
from `--list` and from the unattended path `just setup` takes, so the warning
arrives without anyone remembering to ask for it. `EXTERNAL_SKILLS_STALE_DAYS`
moves the interval, and a value that is not a whole number of days is refused
out loud rather than quietly disabling the check.

**Age is the newest file at or just inside the probe, not the probe itself.** A
directory's mtime changes when an entry is added, renamed or removed, and not
when a file inside it is overwritten, so an installer that rewrites `SKILL.md`
in place leaves the directory looking untouched and a bundle refreshed minutes
ago would report stale for ever.

**Age is a proxy for drift, not drift.** A bundle the vendor has not touched in
a year is old and correct. For the real answer, ask the vendor:

```bash
android skills list          # installed and available
npx impeccable check         # is a newer version published?
```

**One thing refreshing cannot fix.** A skill the vendor has RETIRED is in no
catalogue any more, so no installer will ever touch it again and no status check
can see it: it stays on disk at its last version indefinitely. Compare the
vendor's catalogue against what is installed from time to time, and delete the
leftovers by hand.

### The lock file

`--lock` records what is installed into `config/external-skills.lock` in the
consuming repo: one line per provider and one per externally-installed skill,
each with the best stamp it can offer, which is the skill's own `last-updated`
or `version` where it has one, and otherwise the date of the newest file at or
just inside the skill's directory. Not the directory's own date: that does not
move when an installer rewrites a file in place, so it would hold a stamp still
across the very refresh this file exists to show.

```bash
./bin/install-external-skills.sh --lock
```

It exists because an age and a probe can both only answer about now, while a
committed file answers about change. **A bundle that has stopped moving shows up
as lines that do not change while their neighbours do**, which is the signal
that catches a retired skill as well as a frozen one. It is machine-local state
committed deliberately, the same bargain the benchmark score snapshots make, so
it is never checked in CI: a runner has no skills directory and would only ever
report every line missing.

Symlinked entries are skipped. Those belong to the consuming repo and are
already tracked in git, so recording them would duplicate what a diff shows.

## Adding a provider

Append one line to `config/external-skills.conf`.

```
<id> = <requires> :: <probe> :: <install> :: <docs>
```

The id is split off on the first `=`; the rest splits on `::`. Whitespace around
every separator is stripped, so align the columns however you like. A field
cannot itself contain `::`; the install command is the only field likely to
want one, and there is no escape.

A filled-in line, for the shape of each field:

```
impeccable = npx :: ~/.claude/skills/impeccable :: npx --yes impeccable@4.13.16 install --global --yes && ~/.claude/skills/impeccable/scripts/impeccable telemetry off :: https://impeccable.style
```

| Field | Meaning |
|---|---|
| `<id>` | Name used by `--only` and shown in `just skills-status` |
| `<requires>` | Command that must be on `PATH`. Absent means skip and print `<docs>`, never an error |
| `<probe>` | Path that exists once installed. Drives idempotence; a leading `~` expands |
| `<install>` | Run verbatim |
| `<docs>` | Where to read about the provider and how to get `<requires>` |

Prove the line works before committing it. Closing stdin is the check: an
installer that wants input fails here instead of hanging on someone else's
machine, which is the one failure the registry hides until it reaches them.
`--help` is not a safe way to probe first, since an installer can act on it
rather than print usage. Probe in a scratch directory.

```bash
./bin/install-external-skills.sh --only <id> --yes </dev/null
just skills-status        # the new provider now reports as installed
bats tests/external-skills.bats
```

## Removing one

Dropping the registry line stops ai-setup offering the provider; it does not
uninstall anything. Remove the installed bundle with its own CLI:
`android skills remove <id>`, or delete `~/.claude/skills/impeccable`.

Delete only what the vendor installed. `~/.claude/skills/` also holds the
symlinks `just setup` creates for `user-dev/skills/`; the vendor entries are the
real directories beside them (`find ~/.claude/skills -maxdepth 1 -type d`).

## The impeccable design hook

The skill and its *design detector hook* both install once per machine. The
registry's install wires the hook into `~/.claude/settings.json`, where it runs
after every Edit and Write and at Stop in every repo, and says nothing for a
file that is not UI (`.tsx`, `.jsx`, `.html`, `.css` and the like). The install
line pins the version, so bump it deliberately (`npm view impeccable version`),
and turns telemetry off, a per-machine setting in `~/.impeccable/config.json`.
A machine that installed impeccable before this line gets both from
`just skills-refresh --only impeccable --yes`, since a plain install skips a
provider already present.

The hook runs the vendor's engine unsandboxed, with the agent's environment and
network access; its launcher checks downloaded binaries against
`scripts/engine-checksums.txt`.

Whether the hook fires in a project is that project's setting, in
`.impeccable/config.json` under `hook.enabled`. With no such file it fires: the
default is on, so `hooks off` is how a repo opts out.

```bash
~/.claude/skills/impeccable/scripts/impeccable hooks on      # in the project root
~/.claude/skills/impeccable/scripts/impeccable hooks off
~/.claude/skills/impeccable/scripts/impeccable hooks status  # "wiring .claude: wired"
```

`hooks on` also removes the per-project entries older versions wrote into
`.claude/settings.local.json`, which would otherwise run the detector twice.
`hooks on` also records the local consent in `.impeccable/config.local.json`,
which with the cache stays out of git. `.impeccable/config.json` is meant to be
shared: commit it where the team wants the switch in the repo, or exclude the
whole folder in `.git/info/exclude` to keep the choice per machine.

`just impeccable-hooks` checks the frontend projects in one pass, with the
installed skill's own CLI rather than a fresh `npx` fetch; that CLI still
downloads its engine on first use. It repairs a project whose old per-project
entry duplicates the hook, and turns an explicit `off` back on only in a
project you name:

```bash
just impeccable-hooks --list     # each project's state: on, off, duplicated
just impeccable-hooks            # prompt per project that needs a repair
just impeccable-hooks <path>     # just this one, turning an explicit off back on
```

"Frontend project" is not a hardcoded list. A domain qualifies when **its own
`CLAUDE.md` mentions impeccable**, and its projects are the git repos directly under
`~/<workspace-path>` for each path the domain registers. Adding the rule to another
domain's guide brings that domain in with no change here.

The recipe never changes anything unattended: with no TTY and no `--yes` it reports
and exits.

`/impeccable init` still has to be run once per project **inside a session**; it is a
slash command and writes the `PRODUCT.md` / `DESIGN.md` brief, so it cannot be
scripted from here. The recipe says so after turning the hook on.
