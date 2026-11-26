# Bash completion for stakrr. Source this file from ~/.bashrc.

# Cut and stack names come from stakrr itself, so they follow the selected
# stack and its layer prefix.
_stakrr_complete()
{
    stakrr ${stack:+--stack "$stack"} __complete "$1" 2>/dev/null
}

_stakrr()
{
    local cur=${COMP_WORDS[COMP_CWORD]} prev=${COMP_WORDS[COMP_CWORD-1]}
    local command=${COMP_WORDS[1]} words='' flag=$prev prefix='' candidate i stack='' first=2
    COMPREPLY=()

    # A global --stack selects the stack and is skipped when finding the command:
    # `--stack name`, `--stack=name`, or Bash's default split `--stack = name`.
    local command_at=1
    case $command in
        --stack=*) stack=${command#--stack=}; command_at=2 ;;
        --stack)
            local stack_at=2
            [[ ${COMP_WORDS[2]} == = ]] && stack_at=3
            stack=${COMP_WORDS[stack_at]}
            command_at=$((stack_at + 1))
            ;;
    esac
    if (( command_at > 1 )); then
        command=${COMP_WORDS[command_at]}
        first=$((command_at + 1))
        if (( COMP_CWORD < command_at )) && [[ $COMP_CWORD -gt 1 || $cur == --stack=* ]]; then
            # completing the stack name itself, which selects nothing yet
            case $cur in
                --stack=*) prefix=--stack=; cur=${cur#--stack=} ;;
                =) cur= ;;
            esac
            stack=
            command=
            words=$(_stakrr_complete stacks)
        elif (( COMP_CWORD == command_at )); then
            command=
            words='init cut status stacks reset version fix go up down restack continue abort log quit migrate help'
        fi
    fi

    if [[ -n $words ]]; then
        :
    elif (( COMP_CWORD == 1 )); then
        words='init cut status stacks reset version fix go up down restack continue abort log quit migrate help --help -h --version --stack'
    else
        # Handle both forms of --option=value, including Bash's default '=' split.
        case $cur in
            --base=*|--at=*|--stack=*) flag=${cur%%=*}; prefix=$flag=; cur=${cur#*=} ;;
            =) cur= ;;
        esac
        if [[ $prev == = && $COMP_CWORD -ge 3 ]]; then
            flag=${COMP_WORDS[COMP_CWORD-2]}
        fi

        case $command:$flag in
            init:--base)
                words=$(git for-each-ref --format='%(refname:strip=2)' refs/heads/ 2>/dev/null)
                ;;
            *:--stack)
                words=$(_stakrr_complete stacks)
                ;;
            cut:--at)
                words="HEAD $(git for-each-ref --format='%(refname:short)' refs/heads/ refs/remotes/ refs/tags/ 2>/dev/null)"
                ;;
            *)
                case $command in
                    init)
                        words='--base --prefix'
                        ;;
                    status|stacks)
                        words=--json
                        ;;
                    cut)
                        for ((i=first; i<COMP_CWORD; i++)); do
                            case ${COMP_WORDS[i]} in --at|--at=*) return 0 ;; esac
                        done
                        words=--at
                        ;;
                    go)
                        [[ $prev == go ]] || return 0
                        words=$(_stakrr_complete cuts)
                        ;;
                    fix)
                        [[ $prev == -m ]] && return 0
                        local layer='' mode=''
                        for ((i=first; i<COMP_CWORD; i++)); do
                            case ${COMP_WORDS[i]} in
                                -m) mode=1; ((i++)) ;;
                                --amend) mode=1 ;;
                                -*) ;;
                                *) layer=1 ;;
                            esac
                        done
                        if [[ -z $mode ]]; then words='-m --amend'; fi
                        if [[ -z $layer ]]; then
                            words="$words $(_stakrr_complete cuts)"
                        fi
                        ;;
                    reset)
                        [[ $prev == reset ]] && words=--delete-layers
                        ;;
                esac
                ;;
        esac
    fi

    # Git ref names contain no whitespace; match them without expanding shell syntax.
    while IFS= read -r candidate; do
        [[ -n $candidate && $candidate == "$cur"* ]] || continue
        COMPREPLY[${#COMPREPLY[@]}]=$prefix$candidate
    done <<< "${words// /$'\n'}"
    return 0
}

complete -F _stakrr stakrr
