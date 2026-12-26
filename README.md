# git-fake

[![Tests](https://github.com/Djuuu/git-fake/actions/workflows/tests.yml/badge.svg)](https://github.com/Djuuu/git-fake/actions/workflows/tests.yml)
[![License](https://img.shields.io/badge/license-Beerware%20%F0%9F%8D%BA-yellow)](https://web.archive.org/web/20160322002352/http://www.cs.trincoll.edu/hfoss/wiki/Chris_Fei:_Beerware_License)

Generate a fake Git repository for demos and testing,
with humorous commit messages, realistic dates and a configurable branch/merge topology.

`git fake --seed 42 demo` gives:

```
* b24041d (origin/fix/guard-auth-errors, fix/guard-auth-errors) test: sacrifice a goat to the build system
* 628e852 fix(api): normalize the unicode, weep quietly
| * 48caf16 (origin/fix/prevent-parser-errors, fix/prevent-parser-errors) fix(ui): make the save button save
| * a9fe66e feat(notifications): add a tooltip explaining the other tooltip
| * dfcf8c4 feat(api): add metrics so we can panic accurately
|/
*   80f94ac (HEAD -> main, origin/main) Merge branch 'refactor/untangle-dashboard-cleanup'
|\
| * c3dc786 chore: bump the copyright year, already late
| * 657eb1e chore(ci): clean up after my past self
|/
*   f34d089 Merge branch 'feature/surface-export'
|\
| * 370fbc8 perf: make the defaults sane for once
| * bf692ad refactor: give the migration a fighting chance
|/
* 99a66f6 feat(billing): let users pick a theme, regret the options
* d80ba50 fix(parser): make the deadlock a livelock, progress
* 7293177 feat(search): support offline mode, blame the tunnel
* fe53f84 feat(search): add a dashboard to watch the other dashboard
* fc1718e chore: initial commit
```

Commits are empty: only the history is generated, not file content.
Authors are fake too, so your own name and email never end up in a demo repository.

## Installation

### Requirements

* bash 4.3+
* git 2.28+
* GNU `date`, and the usual `find`, `grep` and `awk`

**Note for macOS users:**
> The versions of bash and `date` that come with macOS are not suitable.
> Install more recent ones with Homebrew, and put the GNU tools first in your `PATH`:
> ```shell
> brew install bash coreutils
> PATH="$(brew --prefix)/opt/coreutils/libexec/gnubin:$PATH"
> ```

**Note for Windows users:**
> Use Git Bash, which comes with [Git for Windows](https://gitforwindows.org/) and includes everything needed.

### Command

Clone the repository, and add its directory to your `PATH` in one of your shell startup scripts:

```bash
PATH="${PATH}:/path/to/git-fake"
```

It can then be called as `git-fake` or `git fake`.

### Completion

Source `git-fake-completion.bash` in one of your shell startup scripts:

```bash
. "/path/to/git-fake/git-fake-completion.bash"
```

## Usage

```bash
git fake                                     # generate into ./git-fake-demo
git fake /tmp/demo                           # generate somewhere else
git fake --force /tmp/demo                   # overwrite a previously generated repository
git fake --rm /tmp/demo                      # show the graph, then delete the repository

git fake --trunk 8 --merged 3 --branches 4   # choose the topology
git fake --remotes origin,upstream,fork      # several remotes
git fake --diverge 2                         # branches ahead of or behind their upstream
git fake --preset minimal                    # just an initial commit
```

Remotes are local bare repositories, kept in the `.remotes` directory of the generated repository.

See `git fake -h` for all options
(`git fake --help` looks for a manual page, which does not exist).

### Reproducible repositories

`--seed` reproduces the same topology, branch names, authors and messages, but not necessarily the same commit SHAs.

This holds for a given version of git-fake.
Bash 5.1 also changed its random number generator, so older versions give a different result for the same seed.

### Adding to an existing repository

`git fake add` adds fake commits and branches on top of the current `HEAD` of any repository, **including a real one**:

```bash
git fake add                              # one commit on the current branch
git fake add --commits 3
git fake add --merged 2 --branches 1 /tmp/demo
```

Files, staged changes and existing branches are left alone, and nothing is pushed.
The commands to undo the additions are displayed at the end.

## Development

[DESIGN.md](DESIGN.md) describes the architecture and the reasons behind it.

```bash
git submodule update --init
shellcheck git-fake git-fake-completion.bash
bats test/git-fake.bats
```

## See also

* [git-context-graph](https://github.com/Djuuu/git-context-graph) - show the graph of a branch along with its context
* [git-mr](https://github.com/Djuuu/git-mr) - prepare merge request descriptions

## License

[Beerware](LICENSE)
