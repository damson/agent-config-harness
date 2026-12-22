# Git Flow

One long-lived branch:

| Branch | Role |
|---|---|
| `main` | Everything. Feature branches are cut from it and land back into it, and a release is a tag on a commit already on it. |

It takes no direct push; every change lands via PR.

Why one branch, where a product or service repo would run gitflow: consumers
install this action by tag, so the released artifact is already frozen and a
second long-lived branch guards nothing a tag does not. Across eighteen
promotions the second branch never carried a hotfix, never held a stabilisation
window and never supported a second version line, while every release cost a
promotion PR, a back-merge, and a gate pin whose own merge opened the next
promotion. The gate between merged and released is the tag, which is cut by
hand, not a branch.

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

## Protection on `main`

`just setup` installs a pre-push hook in this repo that refuses direct pushes to `main`, and to `develop` too, because the same hook is installed into whichever config repo the harness manages and that one may run gitflow. Find it with `git rev-parse --git-path hooks`; usually `.git/hooks/pre-push`, but from a worktree the hooks live in the common dir, so the path is not `.git/hooks` there. One hook covers the repo and every worktree of it. Re-run `just setup` after changing it in `bin/setup.sh`, since the installed copy does not update itself. To override it (rare; not recommended):

```bash
git push --no-verify
```

CI also runs on every PR and on every push to `main`. Tests, shellcheck, and secret lint must pass.

---

## When `gh` returns HTTP 503

GitHub degrades GraphQL and REST independently, and `gh pr create`, `gh pr close` and
`gh pr merge` all go through GraphQL. During a partial outage they fail while the REST
endpoints keep working, so reach for those rather than waiting:

```bash
gh api -X POST /repos/<owner>/<repo>/pulls \
  -f title="…" -f head="<branch>" -f base="main" -F body=@body.md
gh api -X POST /repos/<owner>/<repo>/issues/<n>/comments -f body="…"
gh api -X PATCH /repos/<owner>/<repo>/pulls/<n> -f state=closed
```

Retry loops must test the command's own status, not a pipeline's: `if out=$(gh …);`
rather than `gh … | tail -1`, which reports `tail` and "succeeds" on every 503.

---

## Releasing

A release is a tag on a commit that is already on `main`, a GitHub Release
published for it, and the floating `v1` moved. There is no promotion PR and no
back-merge: what a consumer installs is the tag, and the tag names a commit the
branch already carries.

**A closing keyword fires at the merge.** GitHub only honours `closes #N` on a
merge into the default branch, so with one branch an issue closes when its fix
lands. Under two branches every closing keyword waited for the next promotion,
which left five fixed issues sitting open at the last count.

### Tag it, publish it, and move `v1`

Nothing in this repo tags a release. No workflow creates the tag, the GitHub
Release or the floating `v1`, so a merged change ships to nobody until three
manual steps run, and each one is invisible from the step before it.

1. **Tag the commit being released and push the tag.** Semver, not CalVer
   here. Read what ran on that commit first, because three states look like a
   pass and are not: the merged-tree job (`Score with the merged tree`, in
   Config Eval) is path-filtered, so a commit touching none of the listed
   paths never starts it; `cancel-in-progress` on `config-eval-<ref>` means a
   later push to `main` cancels a run still going; and a run with no API key
   available to it concludes **success** carrying `Config eval: NOT RUN` in
   its summary. The pull request check graded the *released* action, not this
   tree, so it does not answer for the candidate either.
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

   Point it at the commit the release's own tag resolves to, never at a commit
   read from elsewhere, because a tag that moved after the merge makes those
   two different and `v1` would then carry code the release does not. **Resolve that tag from the remote, not with a local
   `git rev-parse`**, for the same reason the paragraph below gives for reading
   `v1`: a tag that already exists locally is not updated by `git fetch --tags`,
   so a local read can name the commit the release has since moved off, which is
   the outcome this step exists to prevent. `/commits/<tag>` answers with the
   commit for an annotated tag and a lightweight one alike, where reading the ref
   hands back an annotated tag's own object instead:

   ```bash
   rel=                                           # the tag being released
   sha=$(gh api "repos/{owner}/{repo}/commits/${rel}" --jq .sha)
   git fetch origin main "$sha"                   # a clone that lacks it cannot tag it
   if [ -n "$sha" ] && git merge-base --is-ancestor "$sha" origin/main; then
     git tag -f v1 "$sha" && git push --force origin "refs/tags/v1"
   else
     echo "$rel is not on main: leaving v1 alone"
   fi
   ```

   The fetch is not ceremony. Where the release tag names a commit this clone has
   never seen, which is the case the resolution above exists for, `git tag`
   refuses with "nonexistent object", the `&&` stops the push, and `v1` is left
   pointing where it was.

   The ancestry test is there because the fetch removes that refusal, and it is
   the only MECHANICAL check standing between a misplaced release tag and the
   ref consumers pin by name. The version rules above it are judgement, which
   nothing in the recipe enforces. `commits/<tag>` answers for any commit the repository can reach,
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
the push to `main`, on `release: published`, on a Monday cron and on dispatch,
and the release run is the one that bumps the pin.

The push run is not a verdict on the pin. It resolves the merged commit, finds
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

### The token these workflows publish with, and two ways a review is not one

**Two workflows publish on this repo's behalf, and they use a personal access
token rather than `GITHUB_TOKEN`.** The reason is review, not CI: a pull request
GitHub attributes to Actions never gets the checks this repository requires. So
`benchmark.yml` and `gate-pin.yml` read `RELEASE_PR_TOKEN`, a fine-grained token
scoped to this repository, and the pull requests they open are authored by a
person. A step asserts the token can do the job before the work runs, so a dead
or under-scoped token fails loudly rather than quietly ceasing to publish.

`RELEASE_PR_TOKEN` needs three permissions, and the third is the one that gets
forgotten:

| Permission | Why |
|---|---|
| Contents: read and write | pushes the branch the pull request is opened from |
| Pull requests: read and write | opens and refreshes the pull request itself |
| Workflows: read and write | `gate-pin.yml` commits `.github/workflows/config-eval.yml`, and GitHub refuses any token-driven push that touches `.github/workflows/` without it |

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

**A review can happen and still not cover the head.** CodeRabbit's summary
carries a watermark, `Merge Risk: ... up to <sha>`, and that sha is how far it
read. On release PR #116 it said "No actionable comments" with the watermark on
the pin bump, four commits below the head, so everything #117 added was reviewed
on its own pull request and not on that one. Read the watermark before reporting
any pull request as reviewed: the colour and the sentence are both green either
way.

**A pull request the Actions app opens is silently never reviewed.** The
release PR #71 was opened by a delayed scheduled run, before that token change
landed, and what happened to it is worth recording exactly, because most of it
worked. Its
`pull_request` runs were created and passed, Codecov measured it and commented,
and it read `CLEAN`. CodeRabbit did not review it and did not say so: no check,
no comment, nothing, because the pull request was authored by a bot account. A
green row with a missing reviewer looks exactly like a green row. Read the check
list, not the colour:

```bash
gh pr view <n> --json statusCheckRollup \
  --jq '[.statusCheckRollup[] | .name // .context] | sort'
```

This is not the held-run signature described further down. There, the runs of
an Actions-opened pull request were withheld and recorded with zero jobs; here
they executed normally. Both were observed in this repository, two days apart,
so treat withholding as possible rather than certain and read the runs instead
of predicting them.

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
benchmark and gate-pin workflows both run on `push` to `main`, so neither is
exercised by the pull request that changes it: one that moves or renames a
script they call goes green and fails on the next merge instead.
When relocating a script, grep **every** workflow, not just the one CI runs:

```bash
grep -rn 'run: \./' .github/workflows/
```

**A PR the workflow opens leaves runs that look like failures, and they are not
runs GitHub withheld.** All seventeen release and back-merge pull requests this
repository opened from a workflow, while it still had two branches, received
their `pull_request` runs within seconds of opening. The recursion rule that is supposed to stop `GITHUB_TOKEN` triggering a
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
same empty run. A run that cannot be made to succeed is worse than no run,
because it is indistinguishable from a real failure in the checks list.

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
7. Opens a PR against `main` (`SYNC_BASE` overrides it, for a managed config repo that runs gitflow):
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
