# Shell gotchas

Shell behaviour that produces a **wrong result rather than an error**. Anything
that fails loudly does not belong here; a stack trace teaches itself.

The login shell on these machines is `zsh`, and every numbered entry below is a
zsh behaviour that `bash` does not share. A command copied from a
bash-flavoured README can therefore work everywhere it was written and fail
here. The appendices are the exception: they hold behaviour that is not about
zsh at all, and the last two are the same in `zsh`, `bash` and `/bin/sh`.

## `.` searches `$PATH`, so `. .env` does not read `./.env`

```bash
set -a && . .env && set +a       # ✗ zsh: no such file or directory: .env
set -a && . ./.env && set +a     # ✓
```

zsh's `source`/`.` builtin looks a bare filename up in `$PATH`, not in the
current directory. The file is right there, `ls` shows it, and the error still
says it does not exist, which reads as a missing file rather than a lookup
rule, so the usual reaction is to go hunting for the file.

Give it a path with a slash in it. `. ./.env`, or an absolute path.

## A `:` after a variable is a history modifier

```bash
git cat-file -p "$branch:path/to/file" > out.txt     # ✗ writes an empty file
git cat-file -p "${branch}:path/to/file" > out.txt   # ✓
```

zsh applies history-expansion modifiers to `$var:x`: `:r` strips the
extension, `:h` the last path component, `:t` the directory. So
`"$b:reports/x.md"` parses as "`$b` with `:r` applied" followed by the literal
`eports/x.md`, and the command receives a mangled argument.

**This one is dangerous because the failure is empty output.** A loop that
backs up files this way reports the right number of files created, each of them
zero bytes. Verified against real damage: eleven source-health reports were
"preserved" as empty files immediately before their branches were deleted; only
checking the byte counts caught it.

Brace the variable whenever a `:` follows it. If a loop writes files, check
sizes rather than counts: `wc -c` over the output, not `ls | wc -l`.

## An unquoted variable is one word, so a list in a string never splits

```bash
files="a.md b.md"
for f in $files;    do …; done   # ✗ zsh: one iteration, f="a.md b.md"
for f in ${=files}; do …; done   # ✓ three words
files=(a.md b.md);  for f in $files; do …; done   # ✓ better: an array
```

`bash` word-splits an unquoted expansion; zsh does not. Code copied from a
bash-flavoured script therefore runs, exits 0, and silently does a fraction of
the work: the loop body executes once with the whole string as its argument.

**The damage is a false negative from a checking command.** `git diff --quiet
"$a" "$b" -- $files` passes the list as a *single* pathspec, which matches no
file, so the diff is empty and the check reports "no difference" for files it
never compared. Verified against real damage: this reported two branches as
fully merged, on the strength of comparisons that never ran, moments before
those branches were to be deleted. Both were in fact identical to develop,
established afterwards by a check that actually looked.

Use an array when you build a list. Reach for `${=var}` only when the string
arrives already-joined from elsewhere. The tell in the output is a loop that
prints one line where it should print several, or several names on a line that
should hold one.

## A failing `[[ ]]` mid-test does not fail a bats test

```bash
@test "example" {
  [[ "$output" == *"expected"* ]]   # ✗ inert unless it is the LAST command
  assert_contains "$output" "expected"   # ✓ a real command; errexit catches it
}
```

Proved side by side, bats 1.14:

| Test body | Result |
|---|---|
| `[[ "hello" == "goodbye" ]]` then `echo done` | **passes** |
| `false` then `echo done` | fails |
| `[[ "hello" == "goodbye" ]]` as the last line | fails |

So the same assertion is live or inert depending on what follows it. `[ ... ]`
and any ordinary command behave correctly; only the `[[ ]]` compound is skipped
by errexit in that position.

This is why `tests/helpers/common.bash` provides `assert_contains`,
`assert_not_contains`, `assert_starts_with` and `assert_not_starts_with`: they
end in a `grep` or a `return 1`, which bats does catch wherever they appear.

**28 of the 58 assertions in this suite were inert** when this was found. All 28
turned out to be true once made live, but the suite could not have told anyone
otherwise. Found by deleting a section the test claimed to require and watching
the test pass.
---

## Appendix: `status` is read-only

This one fails loudly, so by the rule at the top it does not belong above. It is
kept because it is the same zsh-versus-bash portability trap as the rest: the
snippet runs everywhere it was written and dies here.

```bash
out=$(some-command); status=$?      # ✗ zsh: read-only variable: status
out=$(some-command); rc=$?          # ✓
```

zsh reserves `status` as an alias for `$?`, so assigning to it is an error rather
than a shadowing. `bash` has no such reservation, which is why a captured
`status=` reads as perfectly ordinary until it runs here.

## Appendix: the `find` in an agent session is not the system `find`

Also loud rather than silent, but it makes a *verification* silently wrong,
which is worse than either.

Claude Code's shell snapshot defines `find` as a **function** that runs `bfs`
(GNU-flavoured) instead of `/usr/bin/find` (BSD). So a predicate checked inside a
session can behave differently from the same predicate in the user's terminal:

```bash
$ type find
find is a shell function from ~/.claude/shell-snapshots/snapshot-zsh-*.sh

$ find "$dir" -newermt @1000000000       # the function → bfs
…two results, exit 0

$ /usr/bin/find "$dir" -newermt @1000000000
find: Can't parse date/time: @1000000000
```

This produced a wrong conclusion for real. A skill was corrected to say BSD
`find` rejects `-newermt @<epoch>`; checking that claim in-session appeared to
*disprove* it, because the check ran under `bfs`. The correction was right and
the verification was wrong.

**When a skill or doc makes a claim about a system tool, verify with the absolute
path** (`/usr/bin/find`, `/bin/sh`), not the bare name. `type <cmd>` says which
you are about to get. The same applies to any command the harness wraps.

For the record, on macOS 26.5 BSD `find`: `-newermt '-5 minutes'` **works**,
`-newermt @<epoch>` is **rejected**, and `-mmin -5` works on both. An earlier
note in this repo claimed the relative form was the GNU-only one, the opposite
of what running it shows.

## Appendix: `cd` is logical, so a dot-dot after a symlink lands elsewhere

`cd` normalises `..` against the path you are standing on rather than walking
the filesystem, and `pwd -P` afterwards prints that already-wrong directory
faithfully. The two look like one physical resolution and are not.

```bash
mkdir -p t/nested/deep && printf 'neighbour\n' > t/rules.md
printf 'real\n' > t/nested/rules.md && ln -s "$PWD/t/nested/deep" t/alias

cat t/alias/../rules.md                      # real       (the kernel walks the link)
(cd "$(dirname t/alias/../rules.md)" && pwd -P)    # .../t   (the link's own parent)
(cd -P "$(dirname t/alias/../rules.md)" && pwd -P) # .../t/nested
```

`cd -P` is the fix for the DIRECTORY, and only for the directory. The last
component is still a name in it, so a leaf that is itself a symlink out of the
tree passes a check built this way:

```bash
p=$root/sub/leaf.txt                       # leaf.txt -> /elsewhere/secret
d=$(cd -P "$(dirname "$p")" && pwd -P)     # inside $root, correctly
case "$d/" in "$root"/*) echo inside ;; esac   # prints inside
cat "$d/$(basename "$p")"                  # prints the file OUTSIDE $root
```

So resolve the leaf too, and keep resolving until what comes back is not a
link: a check that stops at the directory is weaker than it looks, which is how
a containment test approves one file and reads another.

## Appendix: a path read through a command substitution is not the path on disk

`$(...)` strips every trailing newline, and a path component may end in one. The
name on disk and the string in the variable then differ, which turns any
later test into a test of a **different entry**.

`dirname`, `basename` and `pwd` each print exactly one terminator of their own,
so a sentinel plus one strip returns the name as stored:

```bash
dir=$(dirname "$p"; printf x); dir=${dir%x}; dir=${dir%$'\n'}
```

**`readlink` is the exception, and ONE trailing newline cannot be read from it
on BSD.** Measured on macOS 27.2.1: targets `inner` and `inner<newline>` both
make `/usr/bin/readlink` print six bytes, while `inner<newline><newline>` prints
seven. So the ambiguity is exactly the single terminator, the one case the
sentinel above exists to recover, and a guard that refuses a newline in a link
target cannot tell that case from an ordinary link. The kernel still has it:
`python3 -c "import os; print(repr(os.readlink('p')))"` returns `'inner\n'`,
so a decision that genuinely needs a link's own target reads it there. Build
the decision on `dirname`, `basename` and `pwd`, and where a link target has to
be trusted, compare what you checked with what you read.

The general shape: **read with the path you checked, not the one you were
handed.** A check resolves strings; an open, a `cp` or a `cat` walks the
filesystem, and they agree only as far as the resolution was faithful.
