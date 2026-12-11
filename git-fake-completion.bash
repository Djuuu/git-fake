#!/usr/bin/env bash
#
# Bash completion for git-fake.
#
# Install by sourcing it from ~/.bashrc:
#     source /path/to/git-fake-completion.bash
# or system-wide:
#     cp git-fake-completion.bash /etc/bash_completion.d/git-fake
#
# No dependency on the bash-completion package. Bash 4+.

##  Option table  #############################################################

# Aliases of the same knob share a line, so a spent option retires its aliases
# with it -- offering '--branches' after '-b' would be a lie.
_GIT_FAKE_OPTION_GROUPS=(
    "-p --preset"
    "--base-branch"
    "--trunk"
    "--merged"
    "-b --branches"
    "-c --commits-per-branch"
    "-r --remotes"
    "--diverge"
    "-s --seed"
    "--start-date"
    "-f --force"
    "--rm"
    "--list-presets"
    "-h --help --usage"
)

# Options that consume the next word. Everything else is a boolean.
_git_fake_takes_value() {
    case $1 in
        -p | --preset | --base-branch | --trunk | --merged | \
            -b | --branches | -c | --commits-per-branch | \
            -r | --remotes | --diverge | -s | --seed | --start-date)
            return 0
            ;;
        *) return 1 ;;
    esac
}

##  Completion  ###############################################################

# Reads 'used' from the caller's scope: bash scoping is dynamic, and threading
# an associative array through arguments costs more than it explains.
_git_fake_group_spent() {
    local opt
    for opt in $1; do
        [[ -n ${used[$opt]-} ]] && return 0
    done
    return 1
}

_git_fake() {
    local cur prev i word group opts presets
    cur=${COMP_WORDS[COMP_CWORD]}
    prev=${COMP_WORDS[COMP_CWORD - 1]}

    # Walk what is already on the line: which options are spent, and has the
    # positional target been given? A second positional is an error in git-fake,
    # so directories stop being a useful answer once one is present.
    local target_seen=0
    local -A used=()
    for ((i = 1; i < COMP_CWORD; i++)); do
        word=${COMP_WORDS[i]}
        # ':' is in COMP_WORDBREAKS, so an unquoted '09:00' arrives as
        # '09' ':' '00': a lone ':' and the word after it belong to the value.
        if [[ $word == : ]]; then
            ((i + 1 < COMP_CWORD)) && ((i++))
            continue
        fi
        if [[ $word == -* ]]; then
            used[$word]=1
            _git_fake_takes_value "$word" && ((i++))
        else
            target_seen=1
        fi
    done

    # Mid-value, right after a split ':' -- nothing sensible to offer.
    [[ $prev == : ]] && return

    # Value position. Only --preset has a real answer; suggesting numbers or a
    # date would insert a wrong value on any unique prefix match.
    if _git_fake_takes_value "$prev"; then
        if [[ $prev == -p || $prev == --preset ]]; then
            # Ask the very binary being completed, not whatever is on PATH.
            presets=$("${COMP_WORDS[0]}" --list-presets 2> /dev/null)
            mapfile -t COMPREPLY < <(compgen -W "$presets" -- "$cur")
        else
            COMPREPLY=()
        fi
        return
    fi

    if [[ $cur == -* ]]; then
        opts=""
        for group in "${_GIT_FAKE_OPTION_GROUPS[@]}"; do
            _git_fake_group_spent "$group" && continue
            opts+=" $group"
        done
        mapfile -t COMPREPLY < <(compgen -W "$opts" -- "$cur")
        return
    fi

    ((target_seen)) && return

    # Hand the positional to readline's own directory completion: it quotes
    # spaces, appends the trailing slash, and honours match-hidden-files, none
    # of which a hand-rolled 'compgen -d' gets right. It only fires because
    # COMPREPLY is left empty here.
    compopt -o dirnames
}

# A compspec registered on the bare name also serves './git-fake' and any other
# path: bash retries on the portion after the final slash.
complete -F _git_fake git-fake
