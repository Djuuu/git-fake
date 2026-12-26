# git-fake — design

## Purpose

`git-fake` generates a disposable Git repository with somewhat realistic commit messages and commit dates,
and a configurable branch/merge topology.

Commits are empty (`--allow-empty`) — the topology and metadata are the product, file content is irrelevant.
Bash and git, plus the usual command-line utilities (coreutils, `find`, `grep`, `awk`).
The floors are bash 4.3 (`local -n` namerefs), git 2.28 (`init -b`) and GNU `date -d`,
which rule out a stock macOS.
The bash version is checked at the very top of the script, before the first `declare -g` can fail on it;
a non-GNU `date` is only looked for once resolving a date has failed.

## Architecture at a glance

One procedural engine, one executable file.
A run is a straight pipeline:

```
reset_environment   drop inherited CDPATH, GIT_DIR…
parse_args          CLI flags set GIT_FAKE_* directly
preset_<name>       fills still-unset knobs
apply_baseline_defaults
validate_args
resolve clock       date -d "$GIT_FAKE_START" +%s
print_config        echo resolved knobs          <- last step before any filesystem work
prepare target      refuse/--force, mkdir, cd, absolutize paths
git init / seed_rng / add_remote  one bare per --remotes entry
build_repo          phase 1: trunk, phase 2: active branches, then push
report              print the graph
```

Everything downstream of `parse_args` reads `GIT_FAKE_*` globals; there is no argument threading between stages.

`git-fake add` is the one other mode, with its own pipeline — see [Extending a repository](#extending-a-repository).

## Configuration model

Precedence is **CLI flag > preset > baseline default**,
implemented entirely with `:=` (assign-if-unset) so overrides need no merge logic:

```bash
parse_args "$@"                    # highest priority: sets GIT_FAKE_* directly
"preset_${GIT_FAKE_PRESET//-/_}"   # fills still-unset knobs (hyphen -> underscore)
apply_baseline_defaults            # last-resort ':=' for anything left
```

A preset is nothing but a named bundle of default knob values,
so `--preset foo --branches 5` runs `preset_foo` yet keeps `--branches 5`.

Knobs: `--base-branch`,
`--trunk` (plain trunk commits, initial included),
`--merged` (branches merged back with `--no-ff`, then deleted),
`--branches` (active/unmerged),
`--commits-per-branch` (max K; each branch draws `1..K`),
`--remotes`, `--diverge`,
`--seed`, `--start-date`.
Behavioral flags: `--force`, `--rm`.

Numeric knobs reject leading zeros: bash arithmetic would read `08` as invalid octal,
which crashes some paths and silently zeroes others.
`--base-branch` is checked with `git check-ref-format --branch` up front,
and refused under a branch kind (`fix`, `fix/…`), whose ref directory generated names would collide with.

> [!WARNING]  
> Every 2-argument option must call `require_value "$@"` before `shift 2`.
> `shift 2` with only one argument left returns non-zero **without shifting**,
> which spins the parse loop forever.

`print_config()` echoes the resolved knobs before any filesystem work,
so a run is self-documenting and a wrong value is visible before it clobbers anything.
Each row carries the option that sets it, doubling as a reminder of which flag to tweak.
`seed` reads `random` when unseeded, since it is only drawn later in `seed_rng`.

## Repository layout

**`target-dir` IS the working copy.**
Bare remotes live inside it:

```
<target-dir>                  the working repository
<target-dir>/.remotes         bare remotes; contains a `*` .gitignore
<target-dir>/.remotes/<name>  one bare per --remotes entry
```

`--remotes` takes a comma-separated list and defaults to a lone `origin`.
The **first** remote is complete: `push_all_to` sends every surviving branch
and points each local branch at its counterpart the way a clone's would.
Each **subsequent** remote gets the trunk plus a coin-flipped subset of the active branches
(`push_subset_to`), and sets no tracking — a fork's shape, with tracking still pointing at the first remote.

`--remotes none` creates no remote and pushes nothing; `none` is therefore reserved, and refused inside a list.
`--diverge` is refused along with it, having no upstream to measure against.
`.remotes/` is still created, holding only its `.gitignore`: that is the mark `--force` recognizes a generated repository by.

Tracking is set with an explicit `git branch --set-upstream-to` rather than `push -u`,
because `-u` keys off the *source* ref, and that is not a branch when `--diverge` publishes `$ref~N`.

`push_subset_to` reads `GIT_FAKE_ACTIVE_BRANCHES`, appended to by `do_active_branch`,
rather than re-deriving the set from the refs.
Merged branches are deleted during phase 1, so they never enter the list and cannot be published —
the same invariant the push-last ordering already guaranteed.

> [!NOTE]  
> Remote names are validated against a charset narrower than git's own (`[A-Za-z0-9][A-Za-z0-9._-]*`):
> each one is also a directory under `.remotes/`.
> The list is matched as a whole rather than name by name, because `read -a` silently drops a single trailing empty field — `origin,` would otherwise pass as `origin`.

### `--diverge` — gaps against the upstream

Without it every branch is published at its tip and `git status` is always clean, which no real repository is.
`--diverge N` moves one side of each branch by up to N commits: **ahead** publishes `$ref~N` and keeps the tip local
(committed, not pushed), **behind** publishes the tip and rewinds the local ref (pushed by someone else, not pulled).
`pick_gap` draws a signed gap uniformly over `-N..+N`, so one branch in `2N+1` stays level.

Secondary remotes drift too, but only ever **backwards**: `lagging_refspec` publishes `$ref~k` for a per-remote `k`,
so `upstream` and `fork` trail the working copy — and each other — by different amounts.
Only the first remote gets a *signed* gap, since only it carries tracking and only tracking gives "ahead"/"behind" a meaning.

Neither side is ever ahead *and* behind at once.
True divergence would mean creating commits after the generation phase,
dragging the clock and the author pool into the push path for one extra word from `git status`.

N counts **first-parent steps of the branch's own history**, which has two consequences worth knowing:

- `~N` walks first parents, so the ceiling is the first-parent depth, *not* `rev-list --count` —
  on a trunk carrying merge bubbles the latter is far larger and would overshoot into an invalid rev.
- A gap that spans a merge takes the merged branch along with it,
  so `git status` legitimately reports a larger total than N on the trunk.

The clamp is `depth - 1`, keeping both ends of the gap on commits the branch owns.
Landing exactly on the fork point is what that last `- 1` excludes: it would draw the branch's label onto the trunk.

> [!WARNING]  
> **Measure spans from a captured SHA, never from the branch `main`.**
> `capture_branch_bases` records where each branch's own history starts — its fork point, or the root commit for the trunk —
> once, before any ref moves.
> Sizing a branch as `$GIT_FAKE_BASE_BRANCH..$ref` instead re-measures it against a *different* commit
> the moment the trunk is rewound, inflating every span taken afterwards by exactly the commits the trunk just dropped.
> That is enough to push a branch clean off its own history and onto a trunk commit.
> The base is a fixed SHA, so the span stays correct however the refs move around it —
> which is also what lets `lagging_refspec` measure again, later, and get the *remaining* span after a rewind.

`rewind_branch` uses `git update-ref`, not `reset --hard` or `branch -f`, so it need not care which branch is checked out.
That is safe only because every commit here is empty:
every tree in the repository is *the* empty tree, so moving even the current branch cannot leave the index or worktree behind.

`exclude_remotes_dir()` writes a `.gitignore` containing `*` **inside** `.remotes/`.
It ignores every entry there, itself included.
(A `.gitignore` at the repo root would sit there untracked and dirty the status;
a `.git/info/exclude` line works but puts the rule far from its subject.)

`main()` `cd`s into the working copy to initialize the repository, beware of relative paths handling.

## Virtual clock and identity

Dates come from a virtual clock, `GIT_FAKE_NOW` (epoch seconds), advanced by two helpers:
`tick()` between commits (5 min – 2 h) and `jump()` at branch seams (4 h – 2 days).
The clock only ever moves forward within a branch, so dates are monotonic and `git log --graph` orders correctly;
committer-date always equals author-date.

Identity comes from a pool of fake authors.
All plain trunk commits (initial commit included) belong to a fixed **maintainer** — the first pool entry.
Each branch draws **one random pool author** covering its commits *and* its merge commit.

Identity changes per branch, so like dates it has no useful `.git/config` equivalent.
Both ride the per-call environment through `git_dated()`,
the single funnel every commit-creating git command already passes through:

```bash
git_dated() {
    local d="@$GIT_FAKE_NOW +0000"
    GIT_AUTHOR_NAME="$GIT_FAKE_AUTHOR_NAME" GIT_AUTHOR_EMAIL="$GIT_FAKE_AUTHOR_EMAIL" \
    GIT_COMMITTER_NAME="$GIT_FAKE_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_FAKE_AUTHOR_EMAIL" \
    GIT_AUTHOR_DATE="$d" GIT_COMMITTER_DATE="$d" git "$@"
}
```

This keeps the user's real name and email out of demo repos and works even where no global `user.name` is configured.
Merges go through `git_dated` too — otherwise the merge commit would take today's date and break the clock.

`tick`/`jump` ranges are internal defaults, not CLI knobs.
Their `min`/`max` parameters exist because the names document the intervals,
though every caller uses the defaults.

An unparseable `--start-date` fails with `ERR_USER` rather than silently falling back to "now":
a typo'd date should not quietly produce a repo dated today.

## Seeded RNG and pools

Determinism is opt-in.
`--seed` guarantees the same **topology, branch names, authors and messages** — *not* byte-identical SHAs.
Strict SHA reproducibility would constrain the design for little gain, so it is neither promised nor tested;
that leaves relative forms like `--start-date "3 weeks ago"` usable.
(With a fixed seed and the fixed default start date, identical SHAs do fall out as a side effect.)

> [!IMPORTANT]  
> The guarantee holds **across runs of the same version, not across versions.**
> Every draw shares one `$RANDOM` stream, so anything that adds, removes or reorders a draw —
> a new knob, a reweighted pick, an extra pool entry — shifts everything downstream of it,
> and the same seed then yields a different repository.
> That is expected and needs no migration note: seeds identify a repository within a version, nothing more.
> The bash version matters too: 5.1 changed the generator behind `$RANDOM`.
> The practical consequence is a rule for tests, below — no assertion may encode what a seed produced *before* a change.

```bash
pick() {
    local -n _pool=$1
    ((${#_pool[@]})) || { error "internal: pool '$1' is empty or missing"; exit "$ERR_INTERNAL"; }
    REPLY=${_pool[$((RANDOM % ${#_pool[@]}))]}
}
```

> [!WARNING]  
> **Never read `$RANDOM` inside a subshell.**
> Bash deliberately reseeds `$RANDOM` in subshells (mixing in the PID) so two forks don't return identical values.
> A draw inside `$(...)` or `<(...)` is therefore PID-dependent *and* does not advance the parent's stream —
> which breaks `--seed` outright (same seed ⇒ different messages and topology), not merely SHAs.
> Every RANDOM-consuming helper therefore returns through the `REPLY` global instead of command substitution.
> (`mapfile < <(git rev-list …)` is fine — that subshell contains no `$RANDOM`.)

### Pools

- `GIT_FAKE_TYPES` × a subject pool → commit messages,
  conventional-commit style with the scope embedded in the type token (`fix(parser)`).
  The draw is uniform over tokens, so the more scopes a type has, the more often it comes up:
  `feat`, `fix` and `chore` dominate, as they do in real histories.
- **Subjects suit the type** for those three, in `GIT_FAKE_SUBJECTS_FEAT`, `_FIX` and `_CHORE`,
  whatever the scope — no `feat(ui): bump the dependency`.
  The rarer types share `GIT_FAKE_SUBJECTS`, rather than each needing a pool large enough not to repeat itself.
- `GIT_FAKE_AUTHORS` — `"Name|email"` entries.
  The first is the maintainer.
- Branch names are `{kind}/{verb}-{noun}[-{tail}]`,
  e.g. `feature/add-dark-mode-toggle`, `fix/handle-parser`, `hotfix/patch-login-redirect`.
  `unique_branch_name()` draws a kind, a verb, a noun,
  and — on a coin flip, so lengths vary the way real names do — a tail.
  It keeps a used-names set and appends a numeric suffix on collision.
- **Verbs are per kind**, in `GIT_FAKE_VERBS_<KIND>` pools,
  so the verb always suits the kind — no `hotfix/rename-avatars`.
  The drawn kind *names its own pool* (`pick "GIT_FAKE_VERBS_${kind^^}"`),
  needing no lookup table because `pick()` takes a pool name and `local -n` resolves a computed one.

  Every entry in `GIT_FAKE_BRANCH_KINDS` therefore needs a matching `GIT_FAKE_VERBS_<KIND>` pool.
  `pick()`'s guard catches a missing one with `ERR_INTERNAL`.

Pool content is de-conflicted: no verb repeats its own kind (`fix/fix-parser` stutters),
no subject starts with its own type (`fix: fix the typo`),
and no tail repeats a verb or a noun.

## Topology generation

The shape aims at how a maturing project looks: plain trunk commits bunched near the root,
branch and merge activity dominating the top, and most active branches being recent work.

### Phase 1 — build the trunk completely

The bulk of plain trunk commits lands up front, before any branch.
A small number (~1 per 5 merge seams, at most 1 per seam) is held back and scattered between merges:

```
seams   = $MERGED
scatter = min(seams / 5, $TRUNK - 1)

repeat ($TRUNK - 1) - scatter: commit

repeat $MERGED:
    if scatter > 0 and RANDOM % seams < scatter:   # uniform draw without replacement:
        commit ; scatter -= 1                      # fires exactly `scatter` times overall,
    seams -= 1                                     # at most once per seam
    jump
    do_merged_branch(1 + RANDOM % $COMMITS_PER_BRANCH)
```

The exact-count draw means `--trunk` is always honored precisely, with nothing left to flush after the last merge.
Merged branches fork from the trunk tip at that moment, merge back with `--no-ff`
(guaranteeing a visible bubble even when the trunk hasn't advanced),
and are then deleted with `git branch -d` as a real workflow would —
`-d` rather than `-D`, so it doubles as an assertion that the branch really was merged.
The bubble's message preserves the name.
Nothing needs deleting on the remote: the push happens later, so the ref is never published.

### Phase 2 — active branches fork from the finished trunk

Only once the trunk is complete are active branches attached,
at **recent-weighted** points of its first-parent chain (0 = initial commit, 100 = tip).
Targets above the floor are loose, steeper than linear toward the top;
the bottom 10% is a hard exclusion:

| Fork position | Share |
|:--------------|------:|
| at the tip    |   35% |
| 75–100%       |   35% |
| 50–75%        |   20% |
| 10–50%        |   10% |
| below 10%     |    0% |

Nothing forks below 10%: the earliest commits are the project's prehistory,
and a branch hanging off them reads as noise rather than as abandoned work.

The percentage-to-index scaling rounds **up** — `(pct * last + 99) / 100` — so the floor
clears the initial commit at every trunk length; rounding down would honor it only past ~10 commits.
Rounding up is also the right direction to err in: it nudges a fork toward the tip,
the way the weights already lean.
A one-commit trunk still degenerates safely to the initial commit, `99` being below `100`.

For each branch the clock is **rewound to its fork commit's date** before committing.
Most active branches therefore look like fresh work,
while the few that fork low look genuinely abandoned, old dates included —
a branch forked at the tip simply runs past the trunk's tip instead.

Splitting generation into two phases is what makes this possible:
the whole first-parent chain must exist before a fork point can be weighted against it.

## Extending a repository

`git-fake add [repo-dir]` puts commits, merged branches and active branches on top of the current HEAD:

```
parse_add_args / apply_add_defaults / validate_add_args
check_repo_state       refuse what cannot be extended   <- nothing is written before this passes
print_add_config
reserve_branch_names
add_to_repo            commits, then merges, then active branches
report_additions       graph of the additions only, and how to undo them
```

It is a **subcommand** rather than an option because the shared options would change meaning
(`--trunk` counts the initial commit, `--force` wipes),
and rather than detection of a surrounding repository because the same command line
would then create or modify depending on the cwd.
The verb being explicit, any repository is accepted, not only a generated one.
`add` is recognized as the first word only; anywhere else it is an error, not a target named `add`.

There are no presets, and the defaults add nothing that was not asked for — save one commit when nothing was.

**The repository may be a real one**, which generation never has to consider:

- `commit()` passes `--only`, which without a path ignores the index.
  A plain `--allow-empty` would sweep the user's staged files into the fake commit.
  `git merge` has no equivalent, so `--merged` is refused over a dirty index.
- The `git()` wrapper disables hooks, signing and signature checks on every call, in both modes.
- Trees are *not* empty here, so nothing that relies on that (`rewind_branch`) may be used.
- Nothing is pushed: the remotes may be real too.
- `validate_base_branch` does not apply, as sitting on `feature/foo` is perfectly normal.
  `reserve_branch_names` registers the existing branches and their parent paths as used,
  and drops a kind altogether when a branch bears exactly its name.

`GIT_FAKE_BASE_BRANCH` holds the current branch, and is **empty on a detached HEAD**,
where `branch_off` returns to the commit instead.
Forking from an older commit is thus a matter of `git switch --detach <commit>` first, and needs no option.
A repository without commits gets its initial commit even under `--commits 0`, since branches need something to fork from.

The clock resumes one `tick` after HEAD's commit date, or starts at `--start-date` when given.
Active branches all fork from the same HEAD, so each starts over from the same moment.

Commits on the current branch carry on with the author of its last non-merge first-parent commit (`resume_author`):
the maintainer on a generated trunk, the branch's own author on a generated branch —
without having to guess which branch is the default one.
Only pool authors are carried on; after anyone else's commit the maintainer takes over,
so that a real person never signs a fake commit.

## Safety

Destructive operations are scoped to the target directory and nothing else:

- `--force` — `rm -rf` the target before generating.
  Without it, a non-empty target is refused with `ERR_USER`.
  With it, the target must still look like an earlier run's output
  (a `.git` plus the `*` in `.remotes/.gitignore`), or it is refused too:
  a typo'd `git-fake ~ --force` must not cost a home directory.
- `--rm` — after printing the graph,
  `cd` back to the starting directory (so we are not deleting our own cwd),
  then `rm -rf --preserve-root` the target.
  No confirmation prompt:
  the script created the directory moments earlier and the user asked for this on the command line.

`reset_environment()` runs first, because inherited variables can move the target itself:

- With `CDPATH` exported, `cd demo` may enter another `demo` than the one `mkdir` just created,
  which `--rm` would then delete.
- `GIT_DIR` and the like, which git exports to hooks and to aliases run from a linked worktree,
  would send every commit to the repository they name.
  The list comes from `git rev-parse --local-env-vars`.
  `git-fake add` therefore only ever finds its repository from its `repo-dir` argument or the current directory.

The clock is resolved before any filesystem side effect,
so a typo'd `--start-date` cannot cost the user a `--force`'d directory.

`dir_not_empty()` uses `find -mindepth 1 -maxdepth 1 -print -quit`, not `ls -A`.
There is deliberately no "target exists but is a file" check — `mkdir`'s own error is already clear.

## Shell completion

`git-fake-completion.bash` is a separate sourceable file,
with no dependency on the `bash-completion` package (bash 4+, like `git-fake` itself).

The option list is static, but **presets are read live** — from the binary being completed
rather than a bare `git-fake`, so `./git-fake -p <Tab>` offers the local script's presets:

```bash
presets=$("${COMP_WORDS[0]}" --list-presets 2> /dev/null)
```

`_git_fake` is also what git's own completion looks up for `git fake <Tab>`,
so it locates the `fake` word first; presets then come from the `git-fake` on the `PATH`.
`add` is offered as the first word only, alongside directories (`plusdirs`), and has its own option table.

Adding a `preset_*` function therefore changes the offer with no edit here.

Options are declared in groups so that aliases retire as a unit —
offering `--branches` after `-b` would be a lie.
The positional is dropped once given, a second one being `Unexpected argument`, not a completion.

> [!WARNING]  
> **Never offer a value list for a free-form option.**
> Readline *inserts* a unique prefix match instead of listing it,
> so a `--seed` hint of `42` would silently turn a typed `--seed 4` into a different repository.
> Only `--preset` completes a value.

The positional target is handed to readline itself with `compopt -o dirnames`
(which fires only because `COMPREPLY` is left empty):
`compgen -d` gets quoting, the trailing slash and `match-hidden-files` wrong.
Registering the compspec on the bare name covers `./git-fake` too —
bash retries it on the portion after the final slash.

## Testing

`test/git-fake.bats` asserts **structural invariants, never literal generated output.**
Pools are read by sourcing the script and compared against,
so adding a noun or a verb never touches the tests:

```bash
source "${BATS_TEST_DIRNAME}"/../git-fake
unset -f git    # the script's wrapper, which would shadow the real one
```

A guard above the final `main "$@"` returns when the script is sourced.
It compares `BASH_SOURCE` with `$0` rather than checking the file name, which a symlink would defeat.

Top-level arrays are declared with `declare -g`, so that a helper such as `load_script` can do the sourcing:
a plain `declare` would make them local to it, and gone when it returns.

The **`Unit`** section comes first and calls functions directly, sourced by `load_script`.
It is where edge cases belong: every bad `--remotes` list, or a property of a random draw,
checked over hundreds of draws without generating a repository.
The other sections run the script for real, and need only one case per check to prove it is wired in.

Determinism is checked by diffing two same-seed runs of the current script against each other,
never against a stored expectation and never against what a seed used to produce —
consistent with `--seed` promising topology, names, authors and messages, within one version, and not SHAs.
A change that shifts the RNG stream is a normal change, so no test may be written in a way that such a shift breaks.

`test/.gitconfig` is installed as `GIT_CONFIG_GLOBAL` for the whole run,
with `GIT_CONFIG_SYSTEM=/dev/null` alongside it, so no developer's real configuration can reach a fixture.
Its identity is deliberately distinctive (`Real User <real.user@invalid.test>`),
and a test asserts it never reaches a commit — the pool-identity guarantee is worth an explicit tripwire,
since a regression there would leak the user's real name into every generated repo.

The read-only structural tests share one fixture repository built in `setup_file()`;
`setup_file()` also unsets `FORCE_COLOR`/`NO_COLOR`, which `has_colors()` keys off —
a stray one would put escape sequences in every `$output`.

## Conventions

House style, shared with [git-context-graph](https://github.com/Djuuu/git-context-graph)
and [git-mr](https://github.com/Djuuu/git-mr):
`#!/usr/bin/env bash`;
**no** `set -eu` — load-bearing calls are guarded individually with `|| exit "$ERR_*"`;
4-space indent;
`snake_case` functions;
ALL-CAPS `GIT_FAKE_*` globals;
manual `while [[ $# -gt 0 ]]; do case $1 in … esac` argument parsing;
a `usage()` man-page heredoc built with `cat << EOF` and real escape characters
(not `printf`, avoiding `%`-in-format hazards);
named exit codes at the bottom of the file.

`echolor "msg" style...` takes the message first and styles after;
`error()` is `echolor "$1" red >&2`.
Color follows the usual conventions — enabled only when stdout is a terminal,
with `NO_COLOR` and `FORCE_COLOR` honored.

```bash
ERR_USER=9      # bad args / refusing to clobber a non-empty target
ERR_GIT=10      # a git command failed
ERR_INTERNAL=11 # a bug in this script, not something the user did
```
