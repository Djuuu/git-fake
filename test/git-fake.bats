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

# Bring in git-fake's functions, to unit-test them, and its pools: assertions
# then follow pool edits automatically, rather than freezing today's nouns and
# verbs into the test file.
# Its git() wrapper is dropped, so that tests keep calling the real git.
load_script() {
    source "${BATS_TEST_DIRNAME}"/../git-fake
    unset -f git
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

# A repository of the user's own: real identity, a file, a commit in the past.
make_repo() {
    git init -q "$1"
    echo content > "$1/file"
    git -C "$1" add file
    GIT_AUTHOR_DATE="2024-03-01T12:00:00Z" GIT_COMMITTER_DATE="2024-03-01T12:00:00Z" \
        git -C "$1" commit -q -m "real work"
}

################################################################################
# Unit
#
# Functions called directly, for what is slow or down to luck to reach through
# a whole run. bats runs tests under errexit, unlike git-fake: a function whose
# early 'return' carries a non-zero status needs a '|| true'.

@test "Unit: Numbers are whole, and never have a leading zero" {
    load_script
    local value
    for value in 0 7 10 42; do
        run is_uint "$value"
        assert_success
    done
    # Bash arithmetic reads a leading zero as octal, where '08' is invalid.
    for value in "" 08 00 -1 +1 1.5 abc "1 2" " 1"; do
        run is_uint "$value"
        assert_failure
    done
}

@test "Unit: Every numeric knob is validated" {
    load_script
    apply_baseline_defaults

    local knob option
    for knob in TRUNK MERGED BRANCHES COMMITS_PER_BRANCH DIVERGE SEED; do
        option=${knob,,}
        option=--${option//_/-}
        local -n variable="GIT_FAKE_$knob"
        local valid=$variable
        variable=08
        run validate_args
        assert_failure 9
        assert_output --partial "$option must be a non-negative integer"
        variable=$valid  # the next knob starts from valid values
    done

    GIT_FAKE_TRUNK=0 run validate_args
    assert_failure 9
    assert_output --partial "--trunk must be at least 1"

    GIT_FAKE_COMMITS_PER_BRANCH=0 run validate_args
    assert_failure 9
    assert_output --partial "--commits-per-branch must be at least 1"

    run validate_args
    assert_success
}

@test "Unit: The base branch is a valid name, clear of the generated ones" {
    load_script
    local name
    for name in main develop release/1.0 fixes; do
        GIT_FAKE_BASE_BRANCH=$name
        run validate_base_branch
        assert_success
    done

    for name in "not valid" "-x" "a..b" "a/"; do
        GIT_FAKE_BASE_BRANCH=$name
        run validate_base_branch
        assert_failure 9
        assert_output --partial "--base-branch must be a valid branch name"
    done

    # Generated branches live under '<kind>/'; the trunk cannot sit there too.
    local kind
    for kind in "${GIT_FAKE_BRANCH_KINDS[@]}"; do
        for name in "$kind" "$kind/mine"; do
            GIT_FAKE_BASE_BRANCH=$name
            run validate_base_branch
            assert_failure 9
            assert_output --partial "--base-branch cannot live under '$kind/'"
        done
    done
}

@test "Unit: Remotes are a list of distinct names, or none" {
    load_script
    GIT_FAKE_DIVERGE=0

    GIT_FAKE_REMOTES=origin,my-fork,up.stream_2
    validate_remotes
    assert_equal "${GIT_FAKE_REMOTE_LIST[*]}" "origin my-fork up.stream_2"

    GIT_FAKE_REMOTES=none
    validate_remotes
    assert_equal "${#GIT_FAKE_REMOTE_LIST[@]}" "0"

    GIT_FAKE_DIVERGE=2
    run validate_remotes
    assert_failure 9
    assert_output --partial "--diverge needs a remote"
    GIT_FAKE_DIVERGE=0

    # 'read -a' drops a single trailing empty field, so 'a,' is the one that
    # would slip through a name-by-name check.
    for GIT_FAKE_REMOTES in "a,,b" "a," ",a" "," "bad/name" ".hidden" "-x" "a b"; do
        run validate_remotes
        assert_failure 9
        assert_output --partial "--remotes must be comma-separated remote names"
    done

    GIT_FAKE_REMOTES=origin,fork,origin
    run validate_remotes
    assert_failure 9
    assert_output --partial "duplicate remote name 'origin'"

    for GIT_FAKE_REMOTES in origin,none none,origin; do
        run validate_remotes
        assert_failure 9
        assert_output --partial "'none' cannot be combined"
    done
}

@test "Unit: Explicit values win over the preset, and the preset over the defaults" {
    load_script
    GIT_FAKE_TRUNK=9
    preset_minimal
    apply_baseline_defaults
    assert_equal "$GIT_FAKE_TRUNK" "9"
    assert_equal "$GIT_FAKE_BRANCHES" "0"
    assert_equal "$GIT_FAKE_REMOTES" "origin"
}

@test "Unit: 'add' defaults to a lone commit, unless something else is asked for" {
    load_script
    apply_add_defaults
    assert_equal "$GIT_FAKE_COMMITS $GIT_FAKE_MERGED $GIT_FAKE_BRANCHES" "1 0 0"

    GIT_FAKE_COMMITS='' GIT_FAKE_MERGED=2 GIT_FAKE_BRANCHES=''
    apply_add_defaults
    assert_equal "$GIT_FAKE_COMMITS $GIT_FAKE_MERGED $GIT_FAKE_BRANCHES" "0 2 0"
}

@test "Unit: Messages are printed verbatim, backslashes included" {
    load_script
    run echolor 'a\tb' red
    assert_output 'a\tb'

    FORCE_COLOR=1 run echolor 'a\tb' red
    assert_output $'\e[31ma\\tb\e[0m'
}

@test "Unit: Every branch kind has its verbs" {
    load_script
    local kind
    for kind in "${GIT_FAKE_BRANCH_KINDS[@]}"; do
        # A kind without verbs would crash the run that draws it.
        local -n pool="GIT_FAKE_VERBS_${kind^^}"
        assert [ "${#pool[@]}" -gt 0 ]
    done
}

# Branch names only: commit messages come from other pools.
@test "Unit: A branch name cannot say the same thing twice, like 'fix/fix-login-login'" {
    load_script
    local kind word verbs=" "
    for kind in "${GIT_FAKE_BRANCH_KINDS[@]}"; do
        local -n pool="GIT_FAKE_VERBS_${kind^^}"
        for word in "${pool[@]}"; do
            assert_not_equal "$word" "$kind"
        done
        verbs+="${pool[*]} "
    done

    for word in "${GIT_FAKE_BRANCH_NOUNS[@]}"; do
        [[ $verbs != *" $word "* ]] || fail "Noun '$word' is also a verb"
    done
    for word in "${GIT_FAKE_BRANCH_TAILS[@]}"; do
        [[ "$verbs${GIT_FAKE_BRANCH_NOUNS[*]} " != *" $word "* ]] \
            || fail "Tail '$word' is also a verb or a noun"
    done
}

@test "Unit: Drawing from a missing pool is an internal error" {
    load_script
    run pick GIT_FAKE_NO_SUCH_POOL
    assert_failure 11
    assert_output --partial "pool 'GIT_FAKE_NO_SUCH_POOL' is empty or missing"
}

@test "Unit: Commit subjects suit their type" {
    load_script
    local i type pool
    for ((i = 0; i < 300; i++)); do
        random_message
        type=${REPLY%%: *}
        assert_in_pool "$type" GIT_FAKE_TYPES
        case ${type%%(*} in
            feat | fix | chore)
                pool=${type%%(*}
                pool=GIT_FAKE_SUBJECTS_${pool^^}
                ;;
            *) pool=GIT_FAKE_SUBJECTS ;;
        esac
        assert_in_pool "${REPLY#*: }" "$pool"
    done
}

@test "Unit: A commit message cannot say its type twice, like 'fix: fix the typo'" {
    load_script
    local type subject
    for type in feat fix chore; do
        local -n pool="GIT_FAKE_SUBJECTS_${type^^}"
        for subject in "${pool[@]}"; do
            [[ $subject != "$type "* ]] || fail "'$type: $subject' stutters"
        done
    done
}

@test "Unit: Branch names are built from the pools, valid and unique" {
    load_script
    local i
    local -A seen=()
    for ((i = 0; i < 25; i++)); do
        unique_branch_name
        assert_branch_name "$REPLY"
        [[ -z ${seen[$REPLY]:-} ]] || fail "'$REPLY' was drawn twice"
        seen[$REPLY]=1
    done

    # The same draw again and again: numbered, not repeated.
    local base
    GIT_FAKE_USED_NAMES=()
    RANDOM=1; unique_branch_name; base=$REPLY
    RANDOM=1; unique_branch_name; assert_equal "$REPLY" "$base-2"
    RANDOM=1; unique_branch_name; assert_equal "$REPLY" "$base-3"
}

@test "Unit: Generated names keep clear of existing branches" {
    load_script
    make_repo "${BATS_TEST_TMPDIR}/repo"
    cd "${BATS_TEST_TMPDIR}/repo"

    local -a kinds=("${GIT_FAKE_BRANCH_KINDS[@]}")
    git branch "${kinds[0]}"
    git branch "${kinds[1]}/a/b"
    # Checked out but without commits, a branch has no ref to be listed by.
    GIT_FAKE_BASE_BRANCH="${kinds[2]}"
    reserve_branch_names

    # A branch named after a kind blocks the whole '<kind>/' namespace, one
    # merely living there does not.
    assert_equal "${GIT_FAKE_BRANCH_KINDS[*]}" "${kinds[1]} ${kinds[*]:3}"

    # A nested branch blocks its parent path along with its own name.
    assert_equal "${GIT_FAKE_USED_NAMES["${kinds[1]}/a/b"]}" "1"
    assert_equal "${GIT_FAKE_USED_NAMES["${kinds[1]}/a"]}" "1"
    assert_equal "${GIT_FAKE_USED_NAMES["main"]}" "1"
}

@test "Unit: The clock only moves forward, within the requested range" {
    load_script
    local i step before
    GIT_FAKE_NOW=1000
    for step in tick jump; do
        for ((i = 0; i < 25; i++)); do
            before=$GIT_FAKE_NOW
            "$step"
            assert [ "$GIT_FAKE_NOW" -gt "$before" ]

            before=$GIT_FAKE_NOW
            "$step" 10 12
            assert [ "$((GIT_FAKE_NOW - before))" -ge 10 ]
            assert [ "$((GIT_FAKE_NOW - before))" -le 12 ]
        done
    done
}

@test "Unit: Fork points favor recent commits, and spare the first 10%" {
    load_script
    local length last i draws recent=0
    # Two commits is the shortest trunk that can express the floor: rounding
    # the scaled index down would put every non-tip fork on the initial commit.
    for length in 1 2 5 11 101; do
        last=$((length - 1))
        # Each commit stands for its own index.
        mapfile -t GIT_FAKE_MAIN_CHAIN < <(seq 0 "$last")
        # The long chain has the rarest positions, hence the most draws.
        draws=$((length == 101 ? 300 : 40))
        for ((i = 0; i < draws; i++)); do
            pick_fork_point
            if ((REPLY * 10 < last || REPLY > last)); then
                fail "Fork at $REPLY on a chain ending at $last"
            fi
            ((length == 101 && REPLY >= 75)) && recent=$((recent + 1))
        done
    done
    # 70% of the draws are meant to land there: half leaves ample margin.
    assert [ "$recent" -gt 150 ]
}

@test "Unit: --diverge never moves a branch past its own first commit" {
    load_script
    make_repo "${BATS_TEST_TMPDIR}/repo"
    cd "${BATS_TEST_TMPDIR}/repo"
    GIT_FAKE_BASE_BRANCH=main
    git commit -q --allow-empty -m "second"
    git commit -q --allow-empty -m "third"
    git switch -q -c topic
    local i
    for i in 1 2 3 4 5; do git commit -q --allow-empty -m "topic $i"; done
    capture_branch_bases

    GIT_FAKE_DIVERGE=3
    pick_span topic; assert_equal "$REPLY" "3"

    # One short of the fork point for a branch, down to the root for the trunk.
    GIT_FAKE_DIVERGE=10
    pick_span topic; assert_equal "$REPLY" "4"
    pick_span main; assert_equal "$REPLY" "2"

    # Rewinding the trunk must not widen the span of what forks from it.
    git update-ref refs/heads/main main~2
    pick_span topic; assert_equal "$REPLY" "4"
    pick_span main; assert_equal "$REPLY" "0"
}

@test "Unit: Gaps go both ways, up to the span" {
    load_script
    pick_span() { REPLY=2; }
    local i
    local -A seen=()
    GIT_FAKE_DIVERGE=2
    for ((i = 0; i < 100; i++)); do
        pick_gap topic
        seen[$REPLY]=1
    done
    assert_equal "$(printf '%s\n' "${!seen[@]}" | sort -n | xargs)" "-2 -1 0 1 2"

    GIT_FAKE_DIVERGE=0
    pick_gap topic || true
    assert_equal "$REPLY" "0"
}

@test "Unit: Commits carry on with the branch's fake author, or the maintainer after a real one" {
    load_script
    local maintainer=${GIT_FAKE_AUTHORS[0]} other=${GIT_FAKE_AUTHORS[1]}
    current_author() { printf '%s|%s' "$GIT_FAKE_AUTHOR_NAME" "$GIT_FAKE_AUTHOR_EMAIL"; }

    # No commit yet.
    resume_author || true
    assert_equal "$(current_author)" "$maintainer"

    make_repo "${BATS_TEST_TMPDIR}/repo"
    cd "${BATS_TEST_TMPDIR}/repo"
    GIT_FAKE_OLD_HEAD=$(git rev-parse HEAD)

    git switch -q -c topic
    set_author "$other"
    GIT_FAKE_NOW=1700000000
    git_dated commit -q --allow-empty -m "topic work"
    resume_author
    assert_equal "$(current_author)" "$other"

    # A real person's commit on top of a fake author's work: the maintainer takes over.
    git commit -q --allow-empty -m "real work on topic"
    resume_author
    assert_equal "$(current_author)" "$maintainer"

    # The trunk's latest commit is now a merge signed by the topic's author, who
    # must not sign what is added to the trunk next.
    git switch -q main
    set_author "$other"
    git_dated merge -q --no-ff -m "Merge branch 'topic'" topic
    resume_author
    assert_equal "$(current_author)" "$maintainer"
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

    # One case per check, to prove each is wired in: see 'Unit' for the rest.
    run git-fake --trunk 08 "$target"
    assert_failure 9
    assert_output --partial "--trunk must be a non-negative integer"

    run git-fake --base-branch "not valid" "$target"
    assert_failure 9
    assert_output --partial "--base-branch must be a valid branch name"

    run git-fake --remotes "a," "$target"
    assert_failure 9
    assert_output --partial "--remotes must be comma-separated remote names"

    run git-fake --start-date "the day before" "$target"
    assert_failure 9
    assert_output --partial "Invalid --start-date"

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
    load_script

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
    load_script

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
    load_script

    local subject name
    while IFS= read -r subject; do
        name=${subject#Merge branch \'}
        name=${name%\'}
        assert_not_equal "$name" "$subject"
        assert_branch_name "$name"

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

@test "Topology: --diverge leaves branches out of sync, on each remote separately" {
    # Several seeds, not one: whether the trunk itself lands ahead, behind or
    # level steers the rest of the run, and no single draw covers all three.
    # Nothing below asserts what any particular seed produced.
    # Branches outnumber the trunk's gap on purpose: the invariants only bite
    # when a branch forks inside the span the trunk itself was rewound over.
    local seed repo remote branch varied=0 trunk_all
    for seed in 1 2 3 4 5 6 7 8; do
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

@test "Topology: Active branches inherit their fork point's date" {
    local branch base
    while IFS= read -r branch; do
        base=$(git -C "$FIXTURE" merge-base main "$branch")

        # An old fork keeps old dates: the branch never predates what it forked from.
        assert [ "$(git -C "$FIXTURE" log --format='%at' "main..$branch" | tail -1)" \
            -ge "$(git -C "$FIXTURE" log -1 --format='%at' "$base")" ]
    done < <(active_branches "$FIXTURE")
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
        # Same directory rather than same string: on Windows, git holds 'C:/...'
        # where bash says '/tmp/...'.
        assert [ "$(git -C "$repo" remote get-url "$remote")" -ef "$repo/.remotes/$remote" ]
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

@test "Layout & safety: An exported CDPATH does not divert the target" {
    local other="${BATS_TEST_TMPDIR}/other"
    mkdir -p "$other/demo" "${BATS_TEST_TMPDIR}/work"
    touch "$other/demo/precious"
    cd "${BATS_TEST_TMPDIR}/work"

    CDPATH=$other run git-fake --preset minimal --rm demo
    assert_success
    assert [ ! -e demo ]
    assert [ -e "$other/demo/precious" ]
    assert [ ! -e "$other/demo/.git" ]
}

@test "Layout & safety: An inherited GIT_DIR does not divert the commits" {
    local victim="${BATS_TEST_TMPDIR}/victim" target="${BATS_TEST_TMPDIR}/repo" refs
    make_repo "$victim"
    refs=$(git -C "$victim" for-each-ref)

    GIT_DIR="$victim/.git" run git-fake "$target"
    assert_success
    assert [ -d "$target/.git" ]

    GIT_DIR="$victim/.git" run git-fake add --branches 1 "$target"
    assert_success

    assert_equal "$(git -C "$victim" for-each-ref)" "$refs"
    assert_equal "$(git -C "$victim" remote)" ""
}

@test "Layout & safety: The user's signing settings do not get in the way" {
    local config="${BATS_TEST_TMPDIR}/gitconfig"
    git config --file "$config" commit.gpgSign true
    git config --file "$config" gpg.program false
    git config --file "$config" merge.verifySignatures true
    git config --file "$config" push.gpgSign true

    GIT_CONFIG_GLOBAL=$config run git-fake --merged 1 "${BATS_TEST_TMPDIR}/repo"
    assert_success
}

@test "Layout & safety: The suggested command survives an awkward path" {
    local target="${BATS_TEST_TMPDIR}/it's a demo" last
    run git-fake --preset minimal "$target"
    assert_success

    last=${lines[${#lines[@]} - 1]}
    run bash -c "${last%% && *} && pwd"
    assert_success
    assert_output "$target"
}

@test "Layout & safety: A date command other than GNU's is reported as such" {
    date() { return 1; }
    export -f date  # git-fake runs in a process of its own

    run git-fake "${BATS_TEST_TMPDIR}/repo"
    assert_failure 9
    assert_output --partial "requires GNU date"
    assert [ ! -e "${BATS_TEST_TMPDIR}/repo" ]
}

################################################################################
# Add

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

    load_script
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

@test "Add: Commits carry on with the current branch's author" {
    local repo="${BATS_TEST_TMPDIR}/repo"
    make_repo "$repo"
    load_script
    local other=${GIT_FAKE_AUTHORS[1]}

    git -C "$repo" -c user.name="${other%%|*}" -c user.email="${other##*|}" \
        commit -q --allow-empty -m "topic work"
    git-fake add --commits 2 "$repo"
    assert_equal "$(git -C "$repo" log -2 --format='%an|%ae' | sort -u)" "$other"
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
    assert_output --partial "--commits must be a non-negative integer"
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
