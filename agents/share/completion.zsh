# zsh completion for the agents' operator command (docs/agents.md). Root's copy, sourced from the
# operator's zshrc after compinit:
#   source /usr/local/share/airlock-agents/completion.zsh
# The command's name is the site's (agents.env). Names are offered only for the bare command
# name as typed, from the installed operator script (`operator _complete`, which checks and cleans
# them), never from the word typed: `./<command> <Tab>` in a directory an agent can write must not
# run that file. Both paths are fixed here; the script runs in a fresh environment (a short
# allowlist, nothing inherited that could steer bash or it) and through absolute paths, and only
# while it and every directory above it are root's, no links, and writable by no one else (a
# sticky directory above its own excepted). Each name is checked
# again here, descriptions cut to printable ASCII.
typeset -g _airlock_agents_env=/etc/claude-airlock/agents/agents.env
typeset -g _airlock_agents_bin=/usr/local/lib/airlock-agents/operator
typeset -g _airlock_agents_owners=0
() {
    emulate -L zsh
    setopt no_bash_rematch    # (emulate leaves it as the user set it; $match needs it off)
    local env=$_airlock_agents_env line cmd=
    local -a match mbegin mend
    [[ -f $env && -r $env ]] || return 0
    for line in "${(@f)$(<$env)}"; do
        [[ $line =~ '^AGENTS_COMMAND=([a-z_][a-z0-9_-]{0,31})$' ]] && cmd=${match[1]}
    done
    [[ -n $cmd ]] || return 0
    typeset -g _airlock_agents_cmd=$cmd
    (( ${+functions[compdef]} )) && compdef _airlock_agents "$cmd"
}

# _airlock_agents_items <what> [verb]: the installed command's names as name:description
_airlock_agents_items() {
    # (no emulate here: compsys has set its own options, and _describe needs them)
    local bin=$_airlock_agents_bin line n d f owner mode
    local -a items
    # only the bare name, and only a plain file that it and every directory above it pass
    [[ $words[1] == $_airlock_agents_cmd && $bin == /* && -f $bin && ! -L $bin && -x $bin ]] || return 1
    f=$bin
    while :; do
        [[ ! -L $f ]] || return 1
        owner=$(/usr/bin/stat -c %u -- $f 2>/dev/null) mode=$(/usr/bin/stat -c %a -- $f 2>/dev/null)
        [[ " $_airlock_agents_owners " == *" $owner "* && $mode == <-> ]] || return 1
        (( (8#$mode & 8#022) == 0 )) || { [[ $f != $bin && $f != ${bin:h} ]] && (( 8#$mode & 8#1000 )); } || return 1
        [[ $f == / ]] && break
        f=${f:h}
    done
    # Bounded in time even if the script ignores TERM or leaves a child holding the pipe (the
    # reader is timed too), and in size (64 KiB, 200 lines) before zsh holds any of it.
    for line in "${(@f)$(/usr/bin/env -i PATH=/usr/bin:/bin HOME=${HOME-} USER=${USER-} LOGNAME=${LOGNAME-} LANG=C.UTF-8 \
                         /usr/bin/timeout -k 1 3 $bin _complete "$@" </dev/null 2>/dev/null \
                         | /usr/bin/timeout -k 1 4 /usr/bin/head -c 65536 | /usr/bin/head -n 200)}"; do
        n=${line%%$'\t'*} d=${line#*$'\t'}
        # (a NUL would end the string the regex sees, not the name)
        [[ $line == *$'\t'* && $line != *$'\0'* && $n =~ '^[A-Za-z0-9][A-Za-z0-9._-]{0,128}$' ]] || continue
        items+=("$n:${${d//[^ -~]/}[1,60]}")
    done
    _describe -t names "${1//-/ }" items
}

_airlock_agents() {
    local -a cmds webcmds
    cmds=(
        'ls:sessions and their state' 'list:sessions and their state' 'new:start a session' 'attach:join a session'
        'stop:stop a session' 'restart:restart a session' 'paste:the clipboard image into the inbox'
        'update:give the agent users your claude-airlock' 'shell:a shell as the agent'
        'reload:reload the agents'"'"' user units' 'web:web research' 'audit:the audit store' 'help:usage'
        'halt:emergency stop of every agent user (and Envoy)' 'resume:undo halt'
    )
    webcmds=(
        'new:start another interactive session' 'stop:end an interactive session'
        'restart:a fresh interactive session' 'ask:queue a question' 'ls:recent questions and what waits on you'
        'show:an answer, quarantine findings or a held question' 'approve:a held question'
        'reject:a held question' 'release:a quarantined answer' 'retry:an id a worker gave up on'
        'purge:delete old or waiting entries' 'login:/login in the web boxes'
    )
    if (( CURRENT == 2 )); then _describe -t commands command cmds; return; fi
    case ${words[2]} in
        attach|stop|restart) (( CURRENT == 3 )) && _airlock_agents_items sessions ;;
        new) (( CURRENT == 3 )) && _message 'project (a folder in the agent'"'"'s ~/development)' ;;
        web)
            if (( CURRENT == 3 )); then
                _describe -t commands 'web command' webcmds
                _airlock_agents_items web-sessions
            elif (( CURRENT == 4 )); then
                case ${words[3]} in
                    show|approve|reject|release|retry) _airlock_agents_items ids "${words[3]}" ;;
                    stop|restart) _airlock_agents_items web-sessions ;;
                    login) _values 'workspace' research gate chat ;;
                    ask) _message 'question (quoted)' ;;
                    new) _message 'session name' ;;
                esac
            fi ;;
        audit)
            if (( CURRENT == 3 )); then _values 'audit command' 'denies[Envoy'"'"'s refusals]' 'events[what the store rated, by severity]' 'ui[the store'"'"'s web UI, until Ctrl-C]' 'login[/login in the auditor'"'"'s box]' '--days[the auditor'"'"'s review: days back, 1 to 90]'
            elif [[ ${words[3]} == denies ]]; then _values 'option' '--since[<n>d, <n>h or YYYY-MM-DD]' '--limit[1 to 1000]'
            elif [[ ${words[3]} == ui ]]; then _values 'option' '--port[1024 to 65535]'
            elif [[ ${words[3]} == events ]]; then
                case ${words[CURRENT-1]} in
                    --severity) _values 'severity' high medium low info ;;
                    --kind) _values 'kind' envoy-refused envoy-web-refused privilege login session nft-drop box-drop journald-suppressed envoy-unreadable line-too-long envoy-service store agent-process envoy-allowed envoy-web-allowed ;;
                    --agent|--since|--limit) _message 'value' ;;
                    *) _values 'option' '--severity[high, medium, low or info: that and above]' '--kind[one audit.kind]' '--agent[an agent user]' '--since[<n>d, <n>h or YYYY-MM-DD]' '--limit[1 to 1000]' '--full[each event'"'"'s whole text under its row]' ;;
                esac
            fi ;;
    esac
}
