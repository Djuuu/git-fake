#!/usr/bin/env bats

load "test_helper/bats-support/load"
load "test_helper/bats-assert/load"

################################################################################
# Setup

# Isolate the whole run from the current user's git config.
export GIT_CONFIG_GLOBAL="${BATS_TEST_DIRNAME}/.gitconfig"
export GIT_CONFIG_SYSTEM=/dev/null

git-fake() {
    "${BATS_TEST_DIRNAME}"/../git-fake "$@"
}

setup_file() {
    # has_colors() keys off these; a stray FORCE_COLOR would put escape
    # sequences in every $output.
    unset FORCE_COLOR NO_COLOR

    # One repository shared by the read-only structural tests. Generating is
    # cheap, but not free, and nothing below mutates it.
    export FIXTURE="${BATS_FILE_TMPDIR}/fixture"
    export FIXTURE_TRUNK=8 FIXTURE_MERGED=3 FIXTURE_BRANCHES=4 FIXTURE_SIZE=4

    "${BATS_TEST_DIRNAME}"/../git-fake --seed 42 \
        --trunk "$FIXTURE_TRUNK" --merged "$FIXTURE_MERGED" \
        --branches "$FIXTURE_BRANCHES" --commits-per-branch "$FIXTURE_SIZE" \
        "$FIXTURE" > /dev/null
}

################################################################################
# Wrappers & utilities

# What the same seed must reproduce: topology, names, authors, messages.
# SHAs are deliberately excluded -- they carry the commit dates' timezone and
# the parent chain, and pinning them would test git, not git-fake.
graph() {
    git -C "$1" log --graph --all --pretty='%d %an %s'
}

# Everything but the trunk.
active_branches() {
    git -C "$1" for-each-ref --format='%(refname:short)' refs/heads/ \
        | grep -vx main
}

# Branch names published on one remote, sorted. lstrip=3 drops
# 'refs/remotes/<name>/' without assuming the branch name is dash-free.
remote_branches() {
    git -C "$1" for-each-ref --format='%(refname:lstrip=3)' "refs/remotes/$2/" | sort
}

# Every invariant a --diverge run has to satisfy, whatever the draw:
# gaps stay within $2, only one side of each ever moves, tracking survives,
# and no branch is pushed or rewound off its own history.
assert_diverge_bounds() {
    local repo=$1 max=$2 branch ahead behind side trunk_all

    # Commits the trunk owns, both sides of its own gap included. An active
    # branch is unmerged by definition, so none of its commits can appear
    # here -- unless a gap moved it clean off its own history and onto one.
    trunk_all=$(git -C "$repo" rev-list main origin/main)

    while IFS= read -r branch; do
        assert_equal \
            "$(git -C "$repo" for-each-ref --format='%(upstream:short)' "refs/heads/$branch")" \
            "origin/$branch"

        # First-parent steps, the unit --diverge is expressed in: on the trunk
        # a gap spanning a merge carries the merged branch along with it, so a
        # plain commit count may legitimately read higher than $max.
        ahead=$(git -C "$repo" rev-list --count --first-parent "origin/$branch..$branch")
        behind=$(git -C "$repo" rev-list --count --first-parent "$branch..origin/$branch")

        assert [ "$ahead" -le "$max" ]
        assert [ "$behind" -le "$max" ]

        # Ahead or behind, never both: this design only ever moves one side.
        if ((ahead && behind)); then
            fail "$branch is both ahead ($ahead) and behind ($behind) of its upstream"
        fi
    done < <(printf 'main\n'; active_branches "$repo")

    while IFS= read -r branch; do
        for side in "$branch" "origin/$branch"; do
            if grep -qxF "$(git -C "$repo" rev-parse "$side")" <<< "$trunk_all"; then
                fail "$side sits on a trunk commit, off the branch's own history"
            fi
        done
    done < <(active_branches "$repo")
}

# The trunk's first-parent chain, oldest first (index 0 = initial commit).
trunk_chain() {
    git -C "$1" rev-list --first-parent --reverse main
}

# git-fake runs main() when sourced, so lift the pool declarations out of it
# instead. Assertions then follow pool edits automatically, rather than
# freezing today's nouns and verbs into the test file.
load_pools() {
    eval "$(sed -n '/^GIT_FAKE_[A-Z_]*=(/,/^)/p' "${BATS_TEST_DIRNAME}"/../git-fake)"
}

assert_in_pool() {
    local needle=$1 pool_name=$2 item
    local -n pool="$pool_name"

    for item in "${pool[@]}"; do
        [[ $item == "$needle" ]] && return 0
    done
    fail "'$needle' is not in $pool_name"
}

# Every component of a branch name must come from its own pool: the kind names
# the verb pool, and the noun may itself contain a dash ('retry-logic'), so the
# remainder is matched against the noun pool rather than split on the next dash.
assert_branch_name() {
    local name=$1 kind verb rest noun tail

    run git check-ref-format "refs/heads/$name"
    assert_success

    # A collision suffix ('-2') is appended after the pools have had their say.
    rest=$name
    [[ $name =~ ^(.*)-[0-9]+$ ]] && rest=${BASH_REMATCH[1]}

    kind=${rest%%/*}
    rest=${rest#*/}
    assert_in_pool "$kind" GIT_FAKE_BRANCH_KINDS

    verb=${rest%%-*}
    rest=${rest#*-}
    assert_in_pool "$verb" "GIT_FAKE_VERBS_${kind^^}"

    for noun in "${GIT_FAKE_BRANCH_NOUNS[@]}"; do
        [[ $rest == "$noun" ]] && return 0
        if [[ $rest == "$noun-"* ]]; then
            tail=${rest#"$noun-"}
            assert_in_pool "$tail" GIT_FAKE_BRANCH_TAILS
            return 0
        fi
    done
    fail "No pool noun begins '$rest' (branch '$name')"
}

################################################################################
# Arguments

@test "Arguments: Presets are listed" {
    run git-fake --list-presets
    assert_success
    assert_line "simple"
    assert_line "minimal"
    assert_line "multi-remote"
}

@test "Arguments: Usage is shown on request" {
    run git-fake -h
    assert_success
    assert_output --partial "git-fake - generate a fake Git repository"

    run git-fake --usage
    assert_success
    assert_output --partial "SYNOPSIS"
}

@test "Arguments: An unknown preset is refused, and names the ones that exist" {
    local target="${BATS_TEST_TMPDIR}/never"

    run git-fake --preset nope "$target"
    assert_failure 9
    assert_output --partial "Unknown preset: nope"
    assert_output --partial "simple"
    assert [ ! -e "$target" ]
}

@test "Arguments: Bad arguments are refused before anything is created" {
    local target="${BATS_TEST_TMPDIR}/never"

    run git-fake --bogus "$target"
    assert_failure 9
    assert_output --partial "Unknown option: --bogus"

    run git-fake "$target" extra
    assert_failure 9
    assert_output --partial "Unexpected argument: extra"

    run git-fake "$target" --seed
    assert_failure 9
    assert_output --partial "Option --seed requires a value"

    run git-fake --trunk abc "$target"
    assert_failure 9
    assert_output --partial "--trunk must be a non-negative integer"

    run git-fake --trunk 0 "$target"
    assert_failure 9
    assert_output --partial "--trunk must be at least 1"

    run git-fake --commits-per-branch 0 "$target"
    assert_failure 9
    assert_output --partial "--commits-per-branch must be at least 1"

    run git-fake --diverge two "$target"
    assert_failure 9
    assert_output --partial "--diverge must be a non-negative integer"

    # Bash arithmetic reads a leading zero as octal, where '08' is invalid.
    run git-fake --trunk 08 "$target"
    assert_failure 9
    assert_output --partial "--trunk must be a non-negative integer"

    run git-fake --diverge 09 "$target"
    assert_failure 9
    assert_output --partial "--diverge must be a non-negative integer"

    run git-fake --seed 08 "$target"
    assert_failure 9
    assert_output --partial "--seed must be a non-negative integer"

    run git-fake --base-branch "not valid" "$target"
    assert_failure 9
    assert_output --partial "--base-branch must be a valid branch name"

    # Generated branches live under '<kind>/'; the trunk cannot sit there too.
    load_pools
    run git-fake --base-branch "${GIT_FAKE_BRANCH_KINDS[0]}" "$target"
    assert_failure 9
    assert_output --partial "--base-branch cannot live under"

    run git-fake --seed later "$target"
    assert_failure 9
    assert_output --partial "--seed must be a non-negative integer"

    run git-fake --start-date "the day before" "$target"
    assert_failure 9
    assert_output --partial "Invalid --start-date"

    # 'read -a' drops a single trailing empty field, so 'a,' is the one that
    # would slip through a name-by-name check.
    local bad
    for bad in "a,,b" "a," ",a" "bad/name" ".hidden"; do
        run git-fake --remotes "$bad" "$target"
        assert_failure 9
        assert_output --partial "--remotes must be comma-separated remote names"
    done

    run git-fake --remotes origin,origin "$target"
    assert_failure 9
    assert_output --partial "duplicate remote name 'origin'"

    # The point of all of the above: none of it reached the filesystem.
    assert [ ! -e "$target" ]
}

@test "Arguments: The config summary reports the resolved knobs" {
    local target="${BATS_TEST_TMPDIR}/cfg"

    run git-fake --seed 5 --trunk 1 --merged 0 --branches 0 "$target"
    assert_success
    assert_line --regexp '^  trunk commits +1 '
    assert_line --regexp '^  seed +5 '

    run git-fake --force --trunk 1 --merged 0 --branches 0 "$target"
    assert_success
    assert_line --regexp '^  seed +random'
}

@test "Arguments: --remotes none stands alone" {
    local target="${BATS_TEST_TMPDIR}/never"

    run git-fake --remotes origin,none "$target"
    assert_failure 9
    assert_output --partial "'none' cannot be combined"

    run git-fake --remotes none --diverge 2 "$target"
    assert_failure 9
    assert_output --partial "--diverge needs a remote"
    assert [ ! -e "$target" ]
}

################################################################################
# Determinism

@test "Determinism: The same seed reproduces the same repository" {
    # graph() decorates with every remote ref, so --diverge gaps and the
    # secondary remotes' contents are compared along with the topology.
    local repo
    for repo in a b; do
        git-fake --seed 7 --trunk 6 --merged 2 --branches 3 --diverge 2 \
            --remotes origin,upstream,fork "${BATS_TEST_TMPDIR}/$repo" > /dev/null
    done

    assert_equal "$(graph "${BATS_TEST_TMPDIR}/a")" "$(graph "${BATS_TEST_TMPDIR}/b")"
}

@test "Determinism: A different seed produces a different repository" {
    git-fake --seed 7 --trunk 6 --merged 2 --branches 3 "${BATS_TEST_TMPDIR}/a" > /dev/null
    git-fake --seed 8 --trunk 6 --merged 2 --branches 3 "${BATS_TEST_TMPDIR}/c" > /dev/null

    assert_not_equal "$(graph "${BATS_TEST_TMPDIR}/a")" "$(graph "${BATS_TEST_TMPDIR}/c")"
}

################################################################################
# Identity and dates

@test "Identity: Only pool identities ever reach a commit" {
    load_pools

    local expected author
    for author in "${GIT_FAKE_AUTHORS[@]}"; do
        expected+="${author%%|*} <${author##*|}>"$'\n'
    done

    run git -C "$FIXTURE" log --all --format='%an <%ae>%n%cn <%ce>'
    assert_success

    local identity
    while IFS= read -r identity; do
        grep -Fxq -- "$identity" <<< "$expected" \
            || fail "'$identity' authored a commit but is not in GIT_FAKE_AUTHORS"
    done < <(sort -u <<< "$output")

    # The identity configured for this test run is the one that must never leak.
    refute_line "Real User <real.user@invalid.test>"
}

@test "Identity: Commit dates come from the virtual clock" {
    run git -C "$FIXTURE" log --all --format='%ad' --date=short
    assert_success
    refute_line "$(date +%F)"

    # The oldest commit sits at the documented default start date.
    assert_equal "$(git -C "$FIXTURE" log --reverse --format='%ad' --date=short main | head -1)" \
        "2025-01-06"

    # ...and follows --start-date when given.
    git-fake --seed 1 --trunk 2 --merged 0 --branches 0 \
        --start-date "2019-03-04 08:00:00" "${BATS_TEST_TMPDIR}/dated" > /dev/null
    assert_equal "$(git -C "${BATS_TEST_TMPDIR}/dated" log --reverse --format='%ad' --date=short | head -1)" \
        "2019-03-04"
}

@test "Identity: The trunk is the maintainer's work, and every branch has a single author" {
    load_pools

    local trunk_authors
    trunk_authors=$(git -C "$FIXTURE" log --first-parent --no-merges main --format='%an' | sort -u)
    assert_equal "$trunk_authors" "${GIT_FAKE_AUTHORS[0]%%|*}"

    # A merge is authored by whoever wrote the branch it brings in.
    local merge parents authors
    while read -r merge parents; do
        authors=$(git -C "$FIXTURE" log --format='%an' "${parents% *}..${parents#* }" | sort -u)
        assert_equal "$(wc -l <<< "$authors")" "1"
        assert_equal "$(git -C "$FIXTURE" log -1 --format='%an' "$merge")" "$authors"
    done < <(git -C "$FIXTURE" log --merges --format='%H %P' main)

    local branch
    while IFS= read -r branch; do
        authors=$(git -C "$FIXTURE" log --format='%an' "main..$branch" | sort -u)
        assert_equal "$(wc -l <<< "$authors")" "1"
    done < <(active_branches "$FIXTURE")
}

################################################################################
# Topology

@test "Topology: Knobs are honored exactly" {
    assert_equal "$(git -C "$FIXTURE" log --first-parent --no-merges main --oneline | wc -l)" \
        "$FIXTURE_TRUNK"
    assert_equal "$(git -C "$FIXTURE" log --merges --first-parent main --oneline | wc -l)" \
        "$FIXTURE_MERGED"
    assert_equal "$(active_branches "$FIXTURE" | wc -l)" "$FIXTURE_BRANCHES"

    # Each active branch carries 1..--commits-per-branch commits.
    local branch size
    while IFS= read -r branch; do
        size=$(git -C "$FIXTURE" rev-list --count "main..$branch")
        assert [ "$size" -ge 1 ]
        assert [ "$size" -le "$FIXTURE_SIZE" ]
    done < <(active_branches "$FIXTURE")

    # A range only binds at its edge: with a maximum of 1, every branch --
    # active or merged -- must be exactly one commit.
    local repo="${BATS_TEST_TMPDIR}/single"
    git-fake --seed 5 --trunk 3 --merged 2 --branches 3 \
        --commits-per-branch 1 "$repo" > /dev/null

    while IFS= read -r branch; do
        assert_equal "$(git -C "$repo" rev-list --count "main..$branch")" "1"
    done < <(active_branches "$repo")

    local parents
    while read -r parents; do
        assert_equal "$(git -C "$repo" rev-list --count "${parents% *}..${parents#* }")" "1"
    done < <(git -C "$repo" log --merges --first-parent main --format='%P')
}

@test "Topology: Merged branches are deleted, but their merge bubbles keep the name" {
    local subject name
    while IFS= read -r subject; do
        name=${subject#Merge branch \'}
        name=${name%\'}
        assert_not_equal "$name" "$subject"

        refute [ -n "$(git -C "$FIXTURE" for-each-ref "refs/heads/$name")" ]
        refute [ -n "$(git -C "$FIXTURE" for-each-ref "refs/remotes/origin/$name")" ]
    done < <(git -C "$FIXTURE" log --merges --first-parent main --format='%s')
}

@test "Topology: Every surviving branch is pushed to origin and tracks it" {
    local branch
    while IFS= read -r branch; do
        assert_equal \
            "$(git -C "$FIXTURE" rev-parse "$branch")" \
            "$(git -C "$FIXTURE" rev-parse "origin/$branch")"
        assert_equal \
            "$(git -C "$FIXTURE" for-each-ref --format='%(upstream:short)' "refs/heads/$branch")" \
            "origin/$branch"
    done < <(printf 'main\n'; active_branches "$FIXTURE")
}

@test "Topology: --diverge leaves branches ahead of or behind their upstream" {
    # Several seeds, not one: whether the trunk itself lands ahead, behind or
    # level steers the rest of the run, and no single draw covers all three.
    # Nothing below asserts what any particular seed produced.
    # Branches outnumber the trunk's gap on purpose: the invariants only bite
    # when a branch forks inside the span the trunk itself was rewound over.
    local seed repo
    for seed in 1 2 3 4 5 6 7 8; do
        repo="${BATS_TEST_TMPDIR}/diverge-$seed"
        git-fake --seed "$seed" --trunk 6 --merged 2 --branches 6 --diverge 3 \
            "$repo" > /dev/null
        assert_diverge_bounds "$repo" 3
    done
}

@test "Topology: --diverge lets every remote trail on its own" {
    local seed repo remote branch varied=0 trunk_all
    for seed in 1 2 3 4 5 6; do
        repo="${BATS_TEST_TMPDIR}/lag-$seed"
        git-fake --seed "$seed" --trunk 6 --merged 2 --branches 6 --diverge 3 \
            --remotes origin,upstream,fork "$repo" > /dev/null

        assert_diverge_bounds "$repo" 3
        trunk_all=$(git -C "$repo" rev-list main origin/main upstream/main fork/main)

        for remote in upstream fork; do
            while IFS= read -r branch; do
                # A secondary only ever trails: it is handed an ancestor of the
                # local ref, never a commit reaching beyond it. Anything else
                # would be true divergence, which nothing here creates.
                run git -C "$repo" merge-base --is-ancestor "$remote/$branch" "$branch"
                assert_success

                assert [ "$(git -C "$repo" rev-list --count --first-parent \
                    "$remote/$branch..$branch")" -le 3 ]

                # And it lands on the branch's own work, like every other ref.
                if [[ $branch != main ]] \
                    && grep -qxF "$(git -C "$repo" rev-parse "$remote/$branch")" <<< "$trunk_all"
                then
                    fail "$remote/$branch sits on a trunk commit"
                fi
            done < <(remote_branches "$repo" "$remote")
        done

        # Do the secondaries ever land apart on a branch they both carry?
        # Counted across every seed, so no single draw has to produce it.
        while IFS= read -r branch; do
            git -C "$repo" rev-parse -q --verify "fork/$branch" > /dev/null || continue
            [[ $(git -C "$repo" rev-parse "upstream/$branch") \
                != $(git -C "$repo" rev-parse "fork/$branch") ]] && varied=1
        done < <(remote_branches "$repo" upstream)
    done

    assert [ "$varied" -eq 1 ]
}

@test "Topology: --diverge 0 leaves every branch level with its upstream" {
    local repo="${BATS_TEST_TMPDIR}/level"
    git-fake --seed 13 --trunk 6 --merged 2 --branches 5 --diverge 0 "$repo" > /dev/null

    local branch
    while IFS= read -r branch; do
        assert_equal \
            "$(git -C "$repo" rev-parse "$branch")" \
            "$(git -C "$repo" rev-parse "origin/$branch")"
    done < <(printf 'main\n'; active_branches "$repo")
}

@test "Topology: The first remote is complete, the others hold a subset of it" {
    local repo="${BATS_TEST_TMPDIR}/multi"
    git-fake --seed 21 --trunk 6 --merged 2 --branches 6 \
        --remotes origin,upstream,fork "$repo" > /dev/null

    local surviving
    surviving=$( { printf 'main\n'; active_branches "$repo"; } | sort)

    assert_equal "$(remote_branches "$repo" origin)" "$surviving"

    # Tracking stays on the first remote whatever the others received.
    local branch
    while IFS= read -r branch; do
        assert_equal \
            "$(git -C "$repo" for-each-ref --format='%(upstream:short)' "refs/heads/$branch")" \
            "origin/$branch"
    done <<< "$surviving"

    # Whatever a remote published -- the first one included -- must be a branch
    # the working copy really has, at the very same commit, and must include the
    # trunk: a remote without it is not a fork of anything.
    local remote published
    for remote in origin upstream fork; do
        published=$(remote_branches "$repo" "$remote")

        run grep -Fxq main <<< "$published"
        assert_success

        while IFS= read -r branch; do
            run grep -Fxq "$branch" <<< "$surviving"
            assert_success

            assert_equal \
                "$(git -C "$repo" rev-parse "$branch")" \
                "$(git -C "$repo" rev-parse "$remote/$branch")"
        done <<< "$published"
    done
}

@test "Topology: The same seed reproduces the same split" {
    local remote
    for remote in f g; do
        git-fake --seed 21 --trunk 6 --merged 2 --branches 6 \
            --remotes origin,upstream,fork "${BATS_TEST_TMPDIR}/$remote" > /dev/null
    done

    for remote in origin upstream fork; do
        assert_equal "$(remote_branches "${BATS_TEST_TMPDIR}/f" "$remote")" \
            "$(remote_branches "${BATS_TEST_TMPDIR}/g" "$remote")"
    done
}

@test "Topology: Active branches fork above the floor and inherit their fork point's date" {
    local branch base
    while IFS= read -r branch; do
        base=$(git -C "$FIXTURE" merge-base main "$branch")

        # An old fork keeps old dates: the branch never predates what it forked from.
        assert [ "$(git -C "$FIXTURE" log --format='%at' "main..$branch" | tail -1)" \
            -ge "$(git -C "$FIXTURE" log -1 --format='%at' "$base")" ]
    done < <(active_branches "$FIXTURE")

    # The floor, pinned at the shortest trunk that can express it: with two
    # commits every weighted draw scales to the same index, so rounding down
    # would put every non-tip fork on the initial commit and rounding up puts
    # none there. A longer trunk hides the difference behind the arithmetic.
    local repo="${BATS_TEST_TMPDIR}/shallow"
    git-fake --seed 3 --trunk 2 --merged 0 --branches 8 "$repo" > /dev/null

    local root
    root=$(git -C "$repo" rev-list --max-parents=0 main)
    while IFS= read -r branch; do
        assert_not_equal "$(git -C "$repo" merge-base main "$branch")" "$root"
    done < <(active_branches "$repo")
}

@test "Topology: Branch names are built from the pools and are valid refs" {
    load_pools

    local repo="${BATS_TEST_TMPDIR}/names"
    git-fake --seed 11 --trunk 4 --merged 6 --branches 12 "$repo" > /dev/null

    # Merged branches are gone by now, so take their names off the bubbles.
    local -a names
    mapfile -t names < <(
        active_branches "$repo"
        git -C "$repo" log --merges --first-parent main --format='%s' \
            | sed "s/^Merge branch '//; s/'$//"
    )
    assert_equal "${#names[@]}" 18

    local name
    for name in "${names[@]}"; do
        assert_branch_name "$name"
    done

    assert_equal "$(printf '%s\n' "${names[@]}" | sort | uniq -d)" ""
}

@test "Topology: A repository with no branches at all is linear" {
    local repo="${BATS_TEST_TMPDIR}/linear"

    run git-fake --merged 0 --branches 0 --trunk 3 "$repo"
    assert_success

    assert_equal "$(git -C "$repo" rev-list --count main)" "3"
    assert_equal "$(git -C "$repo" log --merges --oneline | wc -l)" "0"
    assert_equal "$(git -C "$repo" for-each-ref --format='%(refname:short)' refs/heads/)" "main"
}

@test "Topology: The minimal preset holds just the initial commit" {
    local repo="${BATS_TEST_TMPDIR}/minimal"

    git-fake --preset minimal "$repo"
    assert_equal "$(git -C "$repo" rev-list --all --count)" "1"
    assert_equal "$(git -C "$repo" for-each-ref --format='%(refname:short)' refs/heads/)" "main"
    assert_equal "$(remote_branches "$repo" origin)" "main"

    # A preset only fills in what the command line left unset.
    git-fake --preset minimal --trunk 3 --force "$repo"
    assert_equal "$(git -C "$repo" rev-list --all --count)" "3"
}

@test "Topology: --remotes none leaves the repository without any remote" {
  local repo="${BATS_TEST_TMPDIR}/lonely"

  git-fake --remotes none --merged 1 --branches 2 "$repo"
  assert_equal "$(git -C "$repo" remote)" ""
  assert_equal "$(git -C "$repo" for-each-ref refs/remotes/)" ""
  assert_equal "$(git -C "$repo" for-each-ref --format='%(upstream)' refs/heads/ | sort -u)" ""
  assert_equal "$(active_branches "$repo" | wc -l)" "2"
  assert_equal "$(git -C "$repo" status --porcelain)" ""

  # Still recognized as generated.
  run git-fake --remotes none --force "$repo"
  assert_success
}

################################################################################
# Layout and safety

@test "Layout & safety: The target holds only the working copy and its hidden remotes" {
    # One repo with several remotes: every layout fact below is independent of
    # the remote count, and a single remote is just its degenerate case.
    local repo="${BATS_TEST_TMPDIR}/layout"
    git-fake --seed 4 --trunk 4 --merged 1 --branches 3 \
        --remotes origin,upstream,fork "$repo" > /dev/null

    run ls -A "$repo"
    assert_success
    assert_output "$(cat <<- EOF
		.git
		.remotes
		EOF
    )"

    # Each --remotes entry is its own bare, reachable by absolute path.
    run ls -A "$repo/.remotes"
    assert_success
    assert_output "$(cat <<- EOF
		.gitignore
		fork
		origin
		upstream
		EOF
    )"

    local remote
    for remote in origin upstream fork; do
        assert_regex "$(git -C "$repo" remote get-url "$remote")" "^${repo}/\.remotes/$remote$"
        run git -C "$repo" fetch "$remote"
        assert_success
    done

    # The bares sit inside the working copy without dirtying it, and one
    # .gitignore covers them all -- the count does not leak into the status.
    run git -C "$repo" status --porcelain
    assert_output ""

    run git -C "$repo" status --porcelain --ignored
    assert_output "!! .remotes/"
}

@test "Layout & safety: A non-empty target is refused without --force, and overwritten with it" {
    local target="${BATS_TEST_TMPDIR}/occupied"
    git-fake --trunk 3 --merged 0 --branches 0 "$target" > /dev/null
    touch "$target/leftover"

    run git-fake --trunk 2 --merged 0 --branches 0 "$target"
    assert_failure 9
    assert_output --partial "exists and is not empty"
    assert [ -e "$target/leftover" ]

    # The summary is printed before the filesystem is even inspected.
    assert_line --regexp '^  trunk commits +2 '

    run git-fake --trunk 2 --merged 0 --branches 0 --force "$target"
    assert_success
    assert [ ! -e "$target/leftover" ]
    assert_equal "$(git -C "$target" rev-list --count main)" "2"
}

@test "Layout & safety: --force never wipes a directory git-fake did not generate" {
    local target="${BATS_TEST_TMPDIR}/foreign"
    mkdir -p "$target"
    touch "$target/precious"

    run git-fake --trunk 2 --merged 0 --branches 0 --force "$target"
    assert_failure 9
    assert_output --partial "is not a git-fake repository"
    assert [ -e "$target/precious" ]

    # Nor a repository of someone else's, however git-like it looks.
    git init -q "$target"
    run git-fake --trunk 2 --merged 0 --branches 0 --force "$target"
    assert_failure 9
    assert [ -e "$target/precious" ]
}

@test "Layout & safety: --rm prints the graph, then leaves nothing behind" {
    local target="${BATS_TEST_TMPDIR}/throwaway"

    run git-fake --seed 1 --trunk 3 --merged 0 --branches 0 --rm "$target"
    assert_success
    assert_output --partial "initial commit"
    assert_output --partial "Deleted"
    assert [ ! -e "$target" ]
}

################################################################################
# Add

# A repository of the user's own: real identity, a file, a commit in the past.
make_repo() {
    git init -q "$1"
    echo content > "$1/file"
    git -C "$1" add file
    GIT_AUTHOR_DATE="2024-03-01T12:00:00Z" GIT_COMMITTER_DATE="2024-03-01T12:00:00Z" \
        git -C "$1" commit -q -m "real work"
}

@test "Add: Without options, one commit lands on the current branch" {
    local repo="${BATS_TEST_TMPDIR}/repo" old
    make_repo "$repo"
    git -C "$repo" switch -q -c feature/mine
    old=$(git -C "$repo" rev-parse HEAD)

    cd "$repo"
    run git-fake add
    assert_success
    assert_output --partial "reset --soft $old"

    assert_equal "$(git symbolic-ref --short HEAD)" "feature/mine"
    assert_equal "$(git rev-parse HEAD~1)" "$old"
    assert_equal "$(git rev-parse main)" "$old"
    assert_equal "$(git diff --name-only "$old" HEAD)" ""
    refute [ "$(git log -1 --format=%ae)" = "real.user@invalid.test" ]
    # The clock picks up from HEAD.
    assert [ "$(git log -1 --format=%ct)" -gt "$(git log -1 --format=%ct "$old")" ]
}

@test "Add: Commits, merges and branches come in the requested numbers" {
    local repo="${BATS_TEST_TMPDIR}/repo" old branch
    make_repo "$repo"
    old=$(git -C "$repo" rev-parse HEAD)

    run git-fake add --seed 7 --commits 3 --merged 2 --branches 2 -c 4 "$repo"
    assert_success

    assert_equal "$(git -C "$repo" symbolic-ref --short HEAD)" "main"
    assert_equal "$(git -C "$repo" rev-list --count --first-parent --no-merges "$old..main")" "3"
    assert_equal "$(git -C "$repo" rev-list --count --merges "$old..main")" "2"
    assert_equal "$(active_branches "$repo" | wc -l)" "2"

    load_pools
    while IFS= read -r branch; do
        assert_branch_name "$branch"
        assert_equal "$(git -C "$repo" merge-base main "$branch")" "$(git -C "$repo" rev-parse main)"
        assert [ "$(git -C "$repo" rev-list --count "main..$branch")" -ge 1 ]
        assert [ "$(git -C "$repo" rev-list --count "main..$branch")" -le 4 ]
    done < <(active_branches "$repo")

    # No commit is older than its parent.
    local time parents parent
    while read -r time parents; do
        for parent in $parents; do
            assert [ "$time" -gt "$(git -C "$repo" log -1 --format=%ct "$parent")" ]
        done
    done < <(git -C "$repo" log --all --format='%ct %P' "^$old")
}

@test "Add: The same seed adds the same thing to the same repository" {
    local repo="${BATS_TEST_TMPDIR}/repo"
    make_repo "$repo"
    cp -r "$repo" "$repo-2"

    git-fake add --seed 5 --commits 2 --merged 2 --branches 2 "$repo"
    git-fake add --seed 5 --commits 2 --merged 2 --branches 2 "$repo-2"
    assert_equal "$(graph "$repo")" "$(graph "$repo-2")"
}

@test "Add: A generated repository can be extended, and is not pushed" {
    local repo="${BATS_TEST_TMPDIR}/demo" before
    git-fake --seed 3 "$repo"
    before=$(git -C "$repo" for-each-ref refs/remotes/)

    # Same seed again: names drawn a second time must not collide.
    git-fake add --seed 3 --branches 3 "$repo"
    git-fake add --seed 3 --branches 3 "$repo"
    git-fake add --commits 2 "$repo"

    assert_equal "$(git -C "$repo" for-each-ref refs/remotes/)" "$before"
    assert_equal "$(git -C "$repo" rev-list --count origin/main..main)" "2"
    assert_equal "$(git -C "$repo" status --porcelain)" ""
}

@test "Add: Uncommitted work is left exactly as it was" {
    local repo="${BATS_TEST_TMPDIR}/repo" old changes
    make_repo "$repo"
    echo staged > "$repo/staged"
    git -C "$repo" add staged
    echo changed > "$repo/file"
    touch "$repo/untracked"
    old=$(git -C "$repo" rev-parse HEAD)
    changes=$(git -C "$repo" status --porcelain)

    run git-fake add --commits 2 --branches 2 "$repo"
    assert_success
    assert_equal "$(git -C "$repo" status --porcelain)" "$changes"
    assert_equal "$(git -C "$repo" log --all --name-only --format= "^$old")" ""

    # A merge cannot run over a dirty index: refused before anything is added.
    old=$(git -C "$repo" for-each-ref)
    run git-fake add --commits 1 --merged 1 "$repo"
    assert_failure 9
    assert_output --partial "clean index"
    assert_equal "$(git -C "$repo" for-each-ref)" "$old"
}

@test "Add: Neither hooks nor commit signing get in the way" {
    local repo="${BATS_TEST_TMPDIR}/repo" hook
    make_repo "$repo"
    for hook in pre-commit commit-msg post-commit post-checkout pre-merge-commit post-merge; do
        printf '#!/bin/sh\ntouch "%s"\nexit 1\n' "$repo/hook-ran" > "$repo/.git/hooks/$hook"
        chmod +x "$repo/.git/hooks/$hook"
    done
    git -C "$repo" config commit.gpgSign true
    git -C "$repo" config gpg.program false

    run git-fake add --commits 1 --merged 1 --branches 1 "$repo"
    assert_success
    assert [ ! -e "$repo/hook-ran" ]
}

@test "Add: A detached HEAD is extended in place" {
    local repo="${BATS_TEST_TMPDIR}/repo" old
    make_repo "$repo"
    old=$(git -C "$repo" rev-parse HEAD)
    git -C "$repo" switch -q --detach

    # Only branches: HEAD does not move, and there is nothing to warn about.
    run git-fake add --branches 2 "$repo"
    assert_success
    refute_output --partial "HEAD is detached:"
    assert_equal "$(git -C "$repo" rev-parse HEAD)" "$old"

    run git-fake add --commits 1 --merged 1 --branches 1 "$repo"
    assert_success
    assert_output --partial "HEAD is detached:"
    run git -C "$repo" symbolic-ref -q HEAD
    assert_failure
    assert_equal "$(git -C "$repo" rev-parse HEAD~2)" "$old"
    assert_equal "$(git -C "$repo" rev-parse main)" "$old"
}

@test "Add: A repository without commits gets its initial commit" {
    local repo="${BATS_TEST_TMPDIR}/empty"
    git init -q "$repo"
    run git-fake add --commits 2 "$repo"
    assert_success
    assert_equal "$(git -C "$repo" rev-list --count main)" "2"
    assert_equal "$(git -C "$repo" log --format=%s --max-parents=0)" "chore: initial commit"

    git init -q "$repo-2"
    run git-fake add --branches 1 "$repo-2"
    assert_success
    assert_equal "$(git -C "$repo-2" rev-list --count main)" "1"
    assert_equal "$(active_branches "$repo-2" | wc -l)" "1"
}

@test "Add: Generated names keep clear of existing branches" {
    local repo="${BATS_TEST_TMPDIR}/repo" kind count=6
    make_repo "$repo"
    load_pools
    # A branch named after a kind blocks the whole '<kind>/' namespace. Leave
    # a single kind usable, so any draw of another one would fail.
    for kind in "${GIT_FAKE_BRANCH_KINDS[@]:1}"; do
        git -C "$repo" branch "$kind"
    done

    run git-fake add --branches "$count" "$repo"
    assert_success
    assert_equal \
        "$(git -C "$repo" for-each-ref --format='x' "refs/heads/${GIT_FAKE_BRANCH_KINDS[0]}/" | wc -l)" "$count"
}

@test "Add: Commits carry on with the current branch's author" {
    local repo="${BATS_TEST_TMPDIR}/repo"
    make_repo "$repo"
    load_pools
    local maintainer=${GIT_FAKE_AUTHORS[0]} other=${GIT_FAKE_AUTHORS[1]}

    # After a real person's commit: the maintainer, never that person.
    git-fake add --commits 2 "$repo"
    assert_equal "$(git -C "$repo" log -2 --format='%an|%ae' | sort -u)" "$maintainer"

    # On a branch of another fake author: that author.
    git -C "$repo" switch -q -c topic
    git -C "$repo" -c user.name="${other%%|*}" -c user.email="${other##*|}" \
        commit -q --allow-empty -m "topic work"
    git-fake add --commits 2 "$repo"
    assert_equal "$(git -C "$repo" log -2 --format='%an|%ae' | sort -u)" "$other"

    # Merging that branch does not hand the trunk over to its author.
    git -C "$repo" switch -q main
    git -C "$repo" -c user.name="${other%%|*}" -c user.email="${other##*|}" \
        merge -q --no-ff -m "Merge branch 'topic'" topic
    git-fake add --commits 1 "$repo"
    assert_equal "$(git -C "$repo" log -1 --format='%an|%ae')" "$maintainer"
}

@test "Add: --start-date dates the first addition" {
    local repo="${BATS_TEST_TMPDIR}/repo"
    make_repo "$repo"
    git-fake add --commits 2 --start-date "2030-05-01 10:00:00 UTC" "$repo"
    assert_equal "$(git -C "$repo" log -1 --format=%ct HEAD~1)" "$(date -d '2030-05-01 10:00:00 UTC' +%s)"
}

@test "Add: What cannot be extended is refused, untouched" {
    local repo="${BATS_TEST_TMPDIR}/repo" refs
    make_repo "$repo"
    refs=$(git -C "$repo" for-each-ref)

    mkdir "${BATS_TEST_TMPDIR}/plain"
    git init -q --bare "${BATS_TEST_TMPDIR}/bare"
    local target
    for target in plain bare missing; do
        run git-fake add "${BATS_TEST_TMPDIR}/$target"
        assert_failure 9
        assert_output --partial "is not a git working copy"
    done

    run git-fake add --commits 0 "$repo"
    assert_failure 9
    assert_output --partial "Nothing to add"

    run git-fake add --commits 08 "$repo"
    assert_failure 9
    run git-fake add --start-date garbage "$repo"
    assert_failure 9
    run git-fake add "$repo" --commits
    assert_failure 9

    # Options that only make sense when generating, --force above all.
    run git-fake add --force "$repo"
    assert_failure 9
    assert_output --partial "Unknown option for 'add': --force"

    cd "${BATS_TEST_TMPDIR}"
    run git-fake --seed 1 add
    assert_failure 9
    assert_output --partial "must be the first argument"
    assert [ ! -e add ]

    assert_equal "$(git -C "$repo" for-each-ref)" "$refs"
}

@test "Add: An operation in progress is refused" {
    local repo="${BATS_TEST_TMPDIR}/repo" head
    make_repo "$repo"
    git -C "$repo" switch -q -c other
    echo other > "$repo/file"
    git -C "$repo" commit -q -am other
    git -C "$repo" switch -q main
    echo main > "$repo/file"
    git -C "$repo" commit -q -am main
    head=$(git -C "$repo" rev-parse HEAD)

    local operation
    for operation in merge rebase cherry-pick; do
        run git -C "$repo" "$operation" other
        assert_failure
        run git-fake add "$repo"
        assert_failure 9
        assert_output --partial "in progress"
        git -C "$repo" "$operation" --abort
        assert_equal "$(git -C "$repo" rev-parse HEAD)" "$head"
    done
}

################################################################################
# Completion

# Drive the completion the way readline would: the words already on the line,
# with the word being completed last (pass '' for an empty one).
complete_line() {
    source "${BATS_TEST_DIRNAME}"/../git-fake-completion.bash

    # compopt is only valid inside a real completion; echoing it keeps the
    # 'delegate to readline' branch observable.
    compopt() { printf 'compopt %s\n' "$*"; }

    COMP_WORDS=("${BATS_TEST_DIRNAME}/../git-fake" "$@")
    COMP_CWORD=$#
    COMPREPLY=()

    _git_fake
    if ((${#COMPREPLY[@]})); then
        printf '%s\n' "${COMPREPLY[@]}"
    fi
}

@test "Completion: Every option is offered on a bare dash" {
    run complete_line --
    assert_success
    assert_line "--preset"
    assert_line "--base-branch"
    assert_line "--trunk"
    assert_line "--merged"
    assert_line "--branches"
    assert_line "--commits-per-branch"
    assert_line "--remotes"
    assert_line "--diverge"
    assert_line "--seed"
    assert_line "--start-date"
    assert_line "--force"
    assert_line "--rm"
    assert_line "--list-presets"
    assert_line "--usage"

    run complete_line --tr
    assert_output "--trunk"
}

@test "Completion: A spent option retires along with its aliases" {
    run complete_line --trunk 8 --
    refute_line "--trunk"
    assert_line "--merged"

    run complete_line -b 3 -
    refute_line "-b"
    refute_line "--branches"
    assert_line "-c"

    run complete_line --branches 3 -
    refute_line "-b"
    refute_line "--branches"

    run complete_line -r origin,upstream -
    refute_line "-r"
    refute_line "--remotes"
}

@test "Completion: Presets are completed from the script itself" {
    run complete_line --preset ''
    assert_output "$(git-fake --list-presets)"

    run complete_line -p si
    assert_output "simple"

    run complete_line -p mu
    assert_output "multi-remote"
}

@test "Completion: Options taking a value offer nothing" {
    local opt
    for opt in --trunk --merged --branches --commits-per-branch --seed \
        --start-date --base-branch --remotes --diverge; do
        run complete_line "$opt" ''
        assert_output ""
    done
}

@test "Completion: Directories are offered for the target, but only until one is given" {
    run complete_line ./
    assert_output "compopt -o dirnames"

    run complete_line --seed 42 ''
    assert_output "compopt -o dirnames"

    run complete_line /tmp/demo ''
    assert_output ""

    # Options stay available after the target.
    run complete_line /tmp/demo -
    assert_line "--trunk"
}

@test "Completion: 'add' is offered first, along with directories" {
    run complete_line ''
    assert_line "add"
    assert_line "compopt -o plusdirs -o filenames"

    run complete_line --seed 42 a
    refute_line "add"
}

@test "Completion: 'add' has its own options, and still takes a directory" {
    run complete_line add -
    assert_line "--commits"
    assert_line "--branches"
    refute_line "--trunk"
    refute_line "--force"

    run complete_line add --commits ''
    assert_output ""

    run complete_line add ''
    assert_output "compopt -o dirnames"

    run complete_line add /tmp/demo ''
    assert_output ""
}

# git's completion calls _git_fake itself, with its own words on the line.
@test "Completion: 'git fake' completes like git-fake" {
    source "${BATS_TEST_DIRNAME}"/../git-fake-completion.bash
    compopt() { :; }

    COMP_WORDS=(git -C /tmp fake add --com) COMP_CWORD=5 COMPREPLY=()
    _git_fake
    assert_equal "${COMPREPLY[*]}" "--commits --commits-per-branch"

    COMP_WORDS=(git fake --tr) COMP_CWORD=2 COMPREPLY=()
    _git_fake
    assert_equal "${COMPREPLY[*]}" "--trunk"
}

@test "Completion: A value split on ':' still counts as one word" {
    # Readline breaks an unquoted '09:00' into '09' ':' '00'.
    run complete_line --start-date 09 : 00 ''
    assert_output "compopt -o dirnames"

    # Typing right after the colon: still inside the value.
    run complete_line --start-date 09 : ''
    assert_output ""
}
