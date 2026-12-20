# Git Flow

Two long-lived branches, gitflow-style:

| Branch | Role |
|---|---|
| `develop` | Integration. Feature branches are cut from it and land back into it. Config work is tested here. |
| `main` | Releases. Only ever updated by promoting `develop`. |

Neither takes a direct push; every change lands via PR.

---

## Branch Naming

```
ai-config/<type>-<domain>-<YYYY-MM-DD>
```

| `<type>` | When to use |
|---|---|
| `sync` | Pulling improvements from an active project back into the repo (`just sync`) |
| `improve` | After `claude-md-improver` proposes edits and you accept them |
| `fix` | Resolving a contradiction or repairing a broken link |
| `new-domain` | Adding a new workspace domain |

Examples:
- `ai-config/sync-mobile-2026-05-25`
- `ai-config/improve-web-react-2026-05-26`
- `ai-config/new-domain-data-extraction-2026-05-24`

Suffix with `-2`, `-3`, etc. if the branch name already exists.

---

## Protection on `main` and `develop`

`just setup` installs a pre-push hook in this repo that refuses direct pushes to `main` and `develop`. Find it with `git rev-parse --git-path hooks`; usually `.git/hooks/pre-push`, but from a worktree the hooks live in the common dir, so the path is not `.git/hooks` there. One hook covers the repo and every worktree of it. Re-run `just setup` after changing it in `bin/setup.sh`, since the installed copy does not update itself. To override it (rare; not recommended):

```bash
git push --no-verify
```

CI also runs on every PR and on pushes to both protected branches. Tests, shellcheck, and secret lint must pass.

---

## When `gh` returns HTTP 503

GitHub degrades GraphQL and REST independently, and `gh pr create`, `gh pr close` and
`gh pr merge` all go through GraphQL. During a partial outage they fail while the REST
endpoints keep working, so reach for those rather than waiting:

```bash
gh api -X POST /repos/<owner>/<repo>/pulls \
  -f title="…" -f head="<branch>" -f base="develop" -F body=@body.md
gh api -X POST /repos/<owner>/<repo>/issues/<n>/comments -f body="…"
gh api -X PATCH /repos/<owner>/<repo>/pulls/<n> -f state=closed
```

Retry loops must test the command's own status, not a pipeline's: `if out=$(gh …);`
rather than `gh … | tail -1`, which reports `tail` and "succeeds" on every 503.

---

## Releasing

`main` only ever moves by promoting `develop`, via a PR like any other change.
Nothing is authored on a release branch; if a fix is needed mid-release, it
lands on `develop` first and the release PR picks it up.

**A standing release PR is kept open for you.** `.github/workflows/release-pr.yml`
runs `bin/open-release-pr.sh` on **every push to `develop`**, opening the PR if
none is open and refreshing its inventory if one is. It never merges; promotion
stays a human decision. Locally:

```bash
just release           # open or refresh it
just release-preview   # print the body, touch nothing
```

The script fills in what can be derived: commit count, the PRs in the batch,
the diffstat, the oldest unreleased commit. Two sections it deliberately leaves
blank, because they need judgement:

- **the high-level summary**, and
- **a before/after diagram, which a release must carry.** Individual PRs skip
  the diagram when nothing moves; across a batch something almost always has,
  and the release is the only place a reader sees where the repo ended up
  rather than one step of the journey.

**A refresh replaces only what it wrote.** Everything above the
`## 📦 What is in this batch` heading is yours and is carried across untouched;
everything from that heading down is reassembled. It used to regenerate the
whole description, discarding the summary, diagram and test plan with no
warning, which was survivable weekly and is not now the refresh runs on every
merge. A description with no such heading in it, hand-rewritten from scratch,
is kept whole and the block appended.

**The refresh rewrites the inventory and never the title.** Release #107 still
read "6 commits from develop" with twenty-three listed in the inventory below
it, because the script only edits the body. Retitle by hand before promoting: on a merge commit the title is what the
Releases page and every later reader see, and a wrong count there is the first
thing they read.

**Why a push rather than a schedule.** A `schedule` is best-effort, and the
delay it is allowed is unbounded in practice. On the first Monday this workflow
was eligible, the 09:00 UTC run started at **14:30 UTC**, five and a half hours
late; four hours past due the repository had recorded no scheduled run of any
workflow at all, which is indistinguishable from having lost it:

```bash
gh api "repos/<owner>/<repo>/actions/runs?event=schedule" \
  --jq '.workflow_runs[] | "\(.id) \(.created_at) \(.name)"'
```

A delay that size is a loss for a standing PR: the batch waited all morning
with nothing saying it was ready. The Monday cron is still there as a net for a
week with no merges, at :17 rather than :00 where contention is worst, but the
push is what the standing PR actually rests on.

**It is opened with a personal access token, not `GITHUB_TOKEN`.** The reason
is review, not CI. The workflow reads `RELEASE_PR_TOKEN`, a fine-grained token
scoped to this repository, so the release PR is authored by a person. A step
asserts the token can do the job before the script runs, so a dead or
under-scoped token fails loudly on the next merge rather than silently ceasing
to open releases.

`RELEASE_PR_TOKEN` needs three permissions, and the third is the one that gets
forgotten:

| Permission | Why |
|---|---|
| Contents: read and write | pushes the branch the pull request is opened from |
| Pull requests: read and write | opens and refreshes the pull request itself |
| Workflows: read and write | `gate-pin.yml` commits `.github/workflows/config-eval.yml`, and GitHub refuses any token-driven push that touches `.github/workflows/` without it |

**A review can happen and still not cover the head.** CodeRabbit's summary
carries a watermark, `Merge Risk: ... up to <sha>`, and that sha is how far it
read. On release #116 it said "No actionable comments" with the watermark on
the pin bump, four commits below the head, so everything #117 added was
reviewed on its own pull request and not on that one. That is what a
promotion claims, so it is not a gap, but read the watermark before reporting a
release PR as reviewed: the colour and the sentence are both green either way.

A classic token spells the third one `workflow`, and **GitHub refuses a push
missing it with a bare 403 naming no permission**, which reads like a Contents
problem and is not. Two steps cover that between them:

- the preflight checks Contents directly, and the scope list where a classic
  token publishes one, so such a token is refused before the job installs
  anything or runs a test;
- a fine-grained token publishes no scope list, so nothing can be asserted
  about Workflows up front. That token reaches the push, and the push step
  reports its own failure and names the permission, since Contents has already
  been proved.

**A release PR the Actions app opens is silently never reviewed.** Release PR
#71 was opened by the delayed scheduled run, before that token change landed,
and what happened to it is worth recording exactly, because most of it worked.
Its `pull_request` runs were created and passed, Codecov measured it and
commented, and it read `CLEAN`. CodeRabbit did not review it and did not say so:
no check, no comment, nothing, because the pull request was authored by a bot
account. A green row with a missing reviewer looks exactly like a green row.
Read the check list, not the colour:

```bash
gh pr view <n> --json statusCheckRollup \
  --jq '[.statusCheckRollup[] | .name // .context] | sort'
```

This is not the held-run signature described further down. There, the runs of
an Actions-opened pull request were withheld and recorded with zero jobs; here
they executed normally. Both were observed in this repository, two days apart,
so treat withholding as possible rather than certain and read the runs instead
of predicting them.

### Why cadence matters here

Letting `develop` run ahead has a specific cost beyond a large review: GitHub
only honours `closes #N` on a merge into the **default** branch. Every closing
keyword written on a PR into `develop` does nothing until the next promotion, so
a long gap leaves fixed issues sitting open; five of them, at the last count.

### After the release: tag it, publish it, and move `v1`

Nothing in this repo tags a release. No workflow creates the tag, the GitHub
Release or the floating `v1`, so a merged promotion ships to nobody until three
manual steps run, and each one is invisible from the step before it.

1. **Tag the promotion commit and push the tag.** Semver, not CalVer here.
2. **Publish a GitHub Release for that tag.** The tag alone is not enough, and
   the thing that proves it is `bin/bump-gate-pin.sh`: it resolves its target
   from the latest *published Release*, not the newest tag. A pushed tag with no
   Release leaves a dispatched run reporting "the gate already runs <previous
   version>. Nothing to do", which reads as the pin being current. Publishing
   ANY Release pins the gate to its tag, a prerelease included, because the
   release trigger takes `github.event.release.tag_name` whatever it is
   (`gate-pin.yml:114`), so do not publish a prerelease you would not want the
   gate grading against.
3. **Move the floating `v1`**, which `README.md` tells consumers to pin, and
   only for the newest published, non-prerelease `v1.x.y`. A `v2.0.0`, a
   prerelease tag, and a backport that is older than a `v1.x.y` already out all
   leave it where it is, or a consumer pinned at `@v1` is handed a major bump, a
   release candidate, or a version older than the one they had. "Prerelease" is
   GitHub's flag, not the tag's spelling: a plain `v1.5.0` published with that
   flag set is still one.

   Point it at the commit the release's own tag resolves to, never at a
   promotion commit read from elsewhere, because a tag that moved after the
   promotion makes those two different and `v1` would then carry code the
   release does not. **Resolve that tag from the remote, not with a local
   `git rev-parse`**, for the same reason the paragraph below gives for reading
   `v1`: a tag that already exists locally is not updated by `git fetch --tags`,
   so a local read can name the commit the release has since moved off, which is
   the outcome this step exists to prevent. `/commits/<tag>` answers with the
   commit for an annotated tag and a lightweight one alike, where reading the ref
   hands back an annotated tag's own object instead:

   ```bash
   rel=v1.9.0                                     # the tag being released
   sha=$(gh api "repos/{owner}/{repo}/commits/${rel}" --jq .sha)
   git fetch origin main "$sha"                   # a clone that lacks it cannot tag it
   if git merge-base --is-ancestor "$sha" origin/main; then
     git tag -f v1 "$sha" && git push --force origin v1
   else
     echo "$rel is not on main: leaving v1 alone"
   fi
   ```

   The fetch is not ceremony. Where the release tag names a commit this clone has
   never seen, which is the case the resolution above exists for, `git tag`
   refuses with "nonexistent object", the `&&` stops the push, and `v1` is left
   pointing where it was.

   The ancestry test is there because the fetch removes that refusal, and it was
   the only thing standing between a misplaced release tag and the ref consumers
   pin by name. `commits/<tag>` answers for any commit the repository can reach,
   a pull request's and a fork's included, so the check asks the question the
   resolution does not: is this the released branch's own history.

   A maintainer runs this by hand. An agent does not move a floating tag, and
   does not start a release workflow on its own, by dispatching one or by
   re-running one, whatever this file appears to permit: a re-run relaunches the
   same privileged job, which force-pushes the pin branch under the release
   token.

   It is a lightweight tag, and nothing moves it for you. Read where it points
   with `git ls-remote --tags origin v1`, never with a local `git tag` listing:
   `git fetch --tags` does not update a tag that already exists locally, so the
   local ref can sit releases behind the remote and make a current tag look
   abandoned.

**Do not reach for a manual `Gate pin` dispatch first.** The workflow fires on
the promotion push, on `release: published`, on a Monday cron and on dispatch,
and the release run is the one that bumps the pin.

The push run is not a verdict on the pin. It resolves the promoted commit, finds
nothing tagging it yet, logs "Nothing tags <sha> yet, so there is no release to
pin to" and exits green having changed nothing
(`bin/bump-gate-pin.sh:82-88`). That is a different state from "the pin is
already current", and the script separates the two on purpose: the comment at
its lines 64-69 records that reporting them as one thing is what made this
trigger a no-op on every release it was meant to act on.

**Any run that finds the pin stale force-pushes `chore/gate-pin-<tag>` before it
looks for an open pull request** (`gate-pin.yml:152`, then `:157`), so a commit
made onto an open pin PR is lost to the next run of any trigger, review fixes
included. Checking for the PR first does not prevent that; finishing or closing
it does.

Where the release run failed before opening a pin PR, which is usually the token
preflight, **re-run that run rather than dispatching a new one**
(`gh run rerun <id>`), and read `GATE_TAG` in the job's log before trusting the
result. A dispatched run arrives carrying neither input: `gate-pin.yml:113-114`
sets `GATE_FOR_COMMIT` only on `push` and `GATE_TAG` only on `release`, so
`bin/bump-gate-pin.sh:92` falls back to `repos/<repo>/releases/latest`, and that
endpoint omits prereleases. The pin then follows the newest ordinary release
instead of the one being recovered, and reports success doing it.

Read the pin before recovering anything. It is the `uses:` line the script
rewrites (`.github/workflows/config-eval.yml:129`), and the script compares that
pin against its target for equality and nothing else (`bin/bump-gate-pin.sh:107`).
So where a newer release has already been pinned, re-running an older release's
run moves the gate BACKWARDS onto that older commit and logs it as a move like
any other. Recovery is worth running only while the failed release is still the
newest one.

Whichever route the recovery takes, wait for the release run to finish first:
`concurrency: gate-pin`
with `cancel-in-progress: false` queues the second run behind it, and it
force-pushes over the PR that run just opened.

### After the release: bring `main` back

Promotion is one-directional, so the merge commit it creates on `main` never
reaches `develop`. The trees stay byte-identical, which is exactly why this goes
unnoticed: nothing in a working copy looks wrong, and only a commit count
reveals it:

```bash
git diff origin/develop origin/main          # empty
git rev-list --count origin/develop..origin/main   # 5
```

That was the real state after five releases: `develop` reported as five commits
behind a branch it was missing nothing from.

`.github/workflows/backmerge.yml` repairs it on every push to `main`, running
`bin/backmerge.sh`. By hand:

```bash
just backmerge           # bring develop level with main
just backmerge-preview   # say what it would do, touch nothing
```

**It is a fast-forward, not a pull request.** `develop` is an ancestor of `main`
at that moment, so advancing it discards nothing and decides nothing. Every
back-merge this repo has done was that shape, and delivering it through a pull
request produced one nobody could review, a merge commit on `develop` per
release, and two workflow runs per release that were recorded as failures with
no jobs in them and could not be made to succeed. See *Three things that make a
PR-opening workflow fail* below for that last one, which has now cost four
explanations, three of them wrong.

The push needs an identity `develop`'s ruleset lets past its pull-request rule.
That is a **deploy key**, write-scoped to this repository, stored as
`BACKMERGE_DEPLOY_KEY` and named as a bypass actor on the ruleset. It is not the
Actions app, because GitHub only accepts that as a bypass actor inside an
organisation, and it is not a personal access token, because a deploy key is
narrower. Running `just backmerge` from a laptop will be rejected by the same
rule; that is expected, and `just backmerge-preview` is the local answer.

**The bypass is granted to deploy keys, not to one deploy key.** GitHub stores
the entry with `actor_id: null`, so it reads as *any* write-capable deploy key on
this repository, whatever it was named when it was added:

```bash
gh api repos/<owner>/<repo>/rulesets/<id> --jq '[.bypass_actors[] | {actor_id, actor_type}]'
gh api repos/<owner>/<repo>/keys --paginate \
  --jq '.[] | select(.read_only | not) | "\(.id) \(.title)"'
```

The second command filters to the write-capable keys, which are the ones that
matter, and pages: `/keys` returns 30 per response, so without `--paginate` a
writable key sitting past the first page is invisible to the very inventory
meant to find it.

Today that set is exactly one key, the one this workflow uses. Adding a second
write-capable deploy key would silently hand it the same ability to push to
`develop` without a pull request, so add read-only keys unless a key genuinely
needs to write, and check the list above when granting one.

**One case still opens a pull request:** `develop` has moved on since the
release, so it is no longer an ancestor of `main` and levelling the two needs a
merge commit somebody authors. That is a real change and gets a real review. A
hotfix that landed on `main` rides in either path, and the body says which:

- **History only:** nothing on `main` is original work; the merge commit exists
  only to record containment.
- **Carries file changes:** a hotfix coming home. Review it as a normal change,
  and approve its held workflow runs, because unlike a routine back-merge this
  one has something to test.

---

## Three things that make a PR-opening workflow fail

All three bit the automation here, and none is visible from the workflow file.

**A job-level `permissions: pull-requests: write` is not sufficient.** The
repository must also allow it:

```
Settings → Actions → General → Workflow permissions
  ☑ Allow GitHub Actions to create and approve pull requests
```

```bash
gh api -X PUT repos/<owner>/<repo>/actions/permissions/workflow \
  -F can_approve_pull_request_reviews=true \
  -f default_workflow_permissions=read
```

Without it, `gh pr create` inside a workflow fails with *GitHub Actions is not
permitted to create or approve pull requests*, a message that reads like a token
problem and is not one.

**A workflow with no `pull_request` trigger is never exercised by review.** The
back-merge runs on `push` to `main` and the release PR workflow on `push` to
`develop`, so neither is exercised by the pull request that changes it: one that
moves or renames a script they call goes green and fails on the next merge
instead.
When relocating a script, grep **every** workflow, not just the one CI runs:

```bash
grep -rn 'run: \./' .github/workflows/
```

**A PR the workflow opens leaves runs that look like failures, and they are not
runs GitHub withheld.** All seventeen release and back-merge PRs this repository
has opened from a workflow received their `pull_request` runs within seconds of
opening. The recursion rule that is supposed to stop `GITHUB_TOKEN` triggering a
workflow never applied to a single one of them, so *no runs at all* is the wrong
thing to look for. What varies is whether a run **starts**: eight of them
concluded `failure` carrying `total_count: 0` jobs and GitHub's startup line,
*This run likely failed because of a workflow file issue*, on workflow files
that were fine and that passed on the same commit through a different run.

```bash
gh api "repos/<owner>/<repo>/actions/runs/<id>" --jq '{status, conclusion, actor: .actor.login}'
gh api "repos/<owner>/<repo>/actions/runs/<id>/jobs" --jq .total_count
```

**Read the actor first, and do not stop there.** Twelve of the seventeen had
their runs attributed to `github-actions[bot]`, and every dead run is one of
those twelve; the five attributed to a real login all started and passed. But
four of the twelve also started and passed, on the same two workflows, with no
configuration change between them. Nothing in the run records separates those
four from the eight, and this repository does not know what does.

**Nothing here is ever `action_required`,** which is the trap: an approval state
was the third explanation and it is not what the API reports. There is nothing
held, so there is nothing to approve, and re-running an attempt reproduces the
same empty run. This is why the routine back-merge is a fast-forward that opens
no pull request at all. A run that cannot be made to succeed is worse than no
run, because it is indistinguishable from a real failure in the checks list.

---

---

## The `just sync` Flow

```
just sync ~/workspace/mobile/acme-mobile
```

What it does:
1. Auto-detects the domain via `detect-domain.sh` ("mobile" in this case).
2. Diffs each managed file (`AGENTS.md`, `CLAUDE.md`, `.cursorrules` for mobile) against the project's local copy.
3. If anything differs, copies the project's version into `workspace/mobile/`.
4. Creates branch `ai-config/sync-mobile-<YYYY-MM-DD>` (or appends `-2`, `-3` if it already exists).
5. Commits with message `sync: mobile config from acme-mobile`.
6. Pushes the branch to `origin`.
7. Opens a PR against `develop`:
   - `gh` if installed (GitHub)
   - `glab` if installed (GitLab)
   - Otherwise prints branch info for manual PR creation.
8. Re-scores the synced domain and posts the **full benchmark table** as a PR/MR comment, so reviewers see how this change moved scores across every domain. Set `AI_SETUP_SKIP_EVAL=1` to skip (CI, no Claude CLI).
9. Returns you to the original branch.

If nothing differs, the command exits early with `Nothing to sync`.

---

## Merging

Land a PR with `gh pr merge --merge` when its commits are each one logical
change; squashing collapses exactly the history the one-change-per-commit rule
exists to produce. Squash only where the branch is a single change plus fixups.

## PR Conventions

- **Title:** `ai-config: <type> <domain> - <short summary>`
  - e.g. `ai-config: sync mobile - pickup new ktlint rule`
- **Body:** what changed and why. Mention the source project. Include score deltas if you ran `just eval` before and after.
- **Reviewers:** none required for personal repo, but CI must pass.

---

## Stealth Workflow

For host repos where you want to use centralised configs without dirtying the host repo's git history.

### Apply stealth

```bash
just stealth ~/workspace/mobile/acme-mobile AGENTS.md
```

This replaces `acme-mobile/AGENTS.md` with a symlink into `workspace/mobile/AGENTS.md` and marks the file `skip-worktree` so git in the host repo ignores the swap.

### Working with stealth

Inside the host repo:

```bash
git spull          # pull with stealth handling (auto-syncs any teammate updates back into this repo)
git scommit -m …   # commit AI rule edits: creates a branch in the host repo and opens an MR
```

Both aliases are installed by `just setup`.

### Restore (before tricky merge/rebase)

```bash
just unstealth ~/workspace/mobile/acme-mobile AGENTS.md
```

Clears `skip-worktree` and restores the file from the host repo's git index. Re-apply with `just stealth` afterwards.

### Materialize (one-shot stage)

```bash
just materialize ~/workspace/mobile/acme-mobile AGENTS.md
```

Stages this repo's current content as a normal file in the host repo (so you can commit it there) and immediately restores the stealth symlink. Use when you specifically want to land the rule in the host repo.
