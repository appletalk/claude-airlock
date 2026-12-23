#!/usr/bin/env bats
# The agents toolkit (agents/): airlock-agents-apply (render + provision) and the operator command,
# against a fake root with every system command stubbed (useradd, getent, passwd, systemctl,
# loginctl, mkfs.xfs, machinectl, nft...). Nothing here touches the real system. The site: an
# operator alice and agents agent, agent-web, agent-guard (uids 1100-1102).

load agents-helper

@test "provision dry run: lists every step and changes nothing" {
    run "$P"
    [ "$status" -eq 0 ]
    [[ "$output" == *"would: chmod 0700 /home/alice (was 755)"* ]]
    [[ "$output" == *"would: create /var/lib/agent/home.img: sparse 1G, XFS"* ]]
    [[ "$output" == *"would: enable and start home-agent.mount"* ]]
    [[ "$output" == *"would: groupadd -g 1100 agent"* ]]
    [[ "$output" == *"would: useradd agent"* ]]
    [[ "$output" == *"would: /etc/subuid: agent:1100000:65536"* ]]
    [[ "$output" == *"would: loginctl enable-linger agent"* ]]
    [[ "$output" == *"would: /srv/agent-inbox root 0755, pastes/ and airlock/ alice:agent 2750"* ]]
    [[ "$output" == *"run with --confirm to apply"* ]]
    [ ! -s "$LOG" ]
    [ "$(stat -c %a "$R/home/alice")" = 755 ]
    [ ! -e "$R/var/lib/agent/home.img" ]
}

@test "an existing user config missing a setting the current default has: named, never changed" {
    sed -i '/^AIRLOCK_BOX_CLAUDE_MD=/d' "$E/agent-web.conf"
    before="$(cat "$E/agent-web.conf")"
    run "$P"
    [ "$status" -eq 0 ]
    [[ "$output" == *"note /etc/claude-airlock/agents/agent-web.conf has no AIRLOCK_BOX_CLAUDE_MD, which the current default sets (docs/agents.md): AIRLOCK_BOX_CLAUDE_MD=none"* ]]
    [ "$(cat "$E/agent-web.conf")" = "$before" ]
    # a mention mid-line is not a setting; every missing key is named, in each file
    printf '# see AIRLOCK_BOX_CLAUDE_MD=none in the docs\n' >> "$E/agent-web.conf"
    sed -i '/^AIRLOCK_EGRESS_PROXY=/d' "$E/agent.conf"
    run "$P"
    [[ "$output" == *"agent-web.conf has no AIRLOCK_BOX_CLAUDE_MD"* ]]
    [[ "$output" == *"/etc/claude-airlock/agents/agent.conf has no AIRLOCK_EGRESS_PROXY, which the current default sets (docs/agents.md): AIRLOCK_EGRESS_PROXY=/run/airlock-envoy/agent/agent-anthropic.sock"* ]]
    # a commented-out line or an export counts as the operator's decision: no note
    printf '# AIRLOCK_BOX_CLAUDE_MD=none\n' >> "$E/agent-web.conf"
    printf 'export AIRLOCK_EGRESS_PROXY=/x.sock\n' >> "$E/agent.conf"
    run "$P"
    [[ "$output" != *"has no AIRLOCK_BOX_CLAUDE_MD"* ]]
    [[ "$output" != *"has no"* ]]
}

@test "provision --confirm: creates a sparse image, the user, subids, locks the password" {
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(stat -c %a "$R/home/alice")" = 700 ]
    [ "$(du -k --apparent-size "$R/var/lib/agent/home.img" | cut -f1)" -ge $((1024 * 1024)) ]
    [ "$(du -k "$R/var/lib/agent/home.img" | cut -f1)" -lt 1024 ]          # sparse: nothing allocated
    grep -q "mkfs.xfs -q -L agent " "$LOG"
    grep -q "useradd -u 1100 -g agent -d /home/agent -M -s /bin/bash -c Claude (airlock) -K SUB_UID_COUNT=0 -K SUB_GID_COUNT=0 agent" "$LOG"
    if grep -q -- " -G" "$LOG"; then echo "should not match (line 119)"; return 1; fi                                              # no extra groups
    grep -q "passwd -q -l agent" "$LOG"
    grep -qx "agent:1100000:65536" "$R/etc/subuid"
    grep -qx "agent:1100000:65536" "$R/etc/subgid"
    grep -q "loginctl enable-linger agent" "$LOG"
    [ -d "$R/srv/agent-inbox/pastes" ]
    [ -d "$R/srv/agent-inbox/airlock" ]
    [ "$(stat -c %a "$R/srv/agent-inbox/airlock")" = 2750 ]
}

@test "provision refuses: uid taken by someone else, overlapping subuids, extra groups" {
    echo "mallory:x:1100:1100::/home/m:/bin/sh" > "$PASSWD"
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"uid 1100 belongs to mallory"* ]]

    : > "$PASSWD"
    echo "other:1100500:10" >> "$R/etc/subuid"
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"/etc/subuid already uses part of 1100000"* ]]

    printf 'alice:100000:65536\n' > "$R/etc/subuid"
    AGENT_GROUPS="agent wheel" run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"agent is in other groups (wheel)"* ]]
}

@test "provision is idempotent: a second run changes nothing" {
    run "$P" --confirm
    [ "$status" -eq 0 ]
    # The state the first run produced, as the live system would report it.
    touch "$R/var/lib/systemd/linger/agent"
    : > "$LOG"
    MOUNTED=1 PASSWD_STATE=L run "$P"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # chown/install don't run in tests, so the home and inbox ownership checks still differ;
    # everything else must report ok.
    [[ "$output" == *"ok   /home/alice is 0700"* ]]
    [[ "$output" == *"ok   /var/lib/agent/home.img exists"* ]]
    [[ "$output" == *"ok   user agent"* ]]
    [[ "$output" == *"ok   agent's password is locked"* ]]
    [[ "$output" == *"ok   /etc/subuid has agent"* ]]
    [[ "$output" == *"ok   linger on"* ]]
    [[ "$output" != *"would: create"* && "$output" != *"would: useradd"* && "$output" != *"would: lock"* ]]
}

@test "provision --check: the dry run as a drift check, exit 1 on any change, and nothing run" {
    run "$P" --check
    [ "$status" -eq 1 ]
    [[ "$output" == *"would: useradd agent"* && "$output" == *"drifted from the site file"* ]]
    [[ "$output" == *"airlock/"* ]]
    # agent's own starter dirs are agent's to keep: a note, never drift.
    [[ "$output" == *"note: /home/agent starter dirs missing"* && "$output" != *"would: starter dirs"* ]]
    [ ! -s "$LOG" ]
}

@test "the inbox's tmpfiles.d keeps pastes and bundles transient: emptied at boot, aged out after a day" {
    f="$RENDER/etc/tmpfiles.d/airlock-agents-inbox.conf"
    grep -qE '^d /srv/agent-inbox +0755 root +root ' "$f"
    grep -qE '^D /srv/agent-inbox/pastes +2750 alice 1100 1d$' "$f"
    grep -qE '^D /srv/agent-inbox/airlock +2750 alice 1100 1d$' "$f"
    # the agent's own copy of the pastes, which its boxes mount: its alone, in a dir of its own
    # closed to everyone else; emptied at boot (the relay fills it again from pastes/)
    grep -qE '^d /srv/agent-inbox/box +0700 1100 1100 -$' "$f"
    grep -qE '^D /srv/agent-inbox/box/pastes +0700 1100 1100 -$' "$f"
}

@test "provision rejects a bad size and unknown arguments" {
    site_file lots 1G 1G
    run "$P"
    [ "$status" -ne 0 ]; [[ "$output" == *"bad home size 'lots'"* ]]
    site_file 1G 1G 1G
    run "$P" --yes
    [ "$status" -ne 0 ]; [[ "$output" == *"unknown option --yes"* ]]
}

# ---- the agent command ------------------------------------------------------------------

octl_call() {  # the systemctl arguments octl sent, from the log
    grep -F "systemctl\" --user --no-pager" "$LOG" | sed 's/.*agent-rc=$?" sh [^ ]* //'
}

@test "agent ls, agent list and plain agent all list the sessions" {
    op_stubs
    for c in ls list ""; do
        : > "$LOG"
        run "$O" ${c:+"$c"}
        [ "$status" -eq 0 ]
        octl_call | grep -qxF "list-units --all --full --no-legend --plain agent-session@*.service"
    done
}

@test "agent new/stop/restart/attach target agent's user manager and the right unit" {
    op_stubs
    run "$O" new infra-planning
    [ "$status" -eq 0 ]
    M="machinectl shell -q agent@"
    octl_call | grep -qx "enable --now agent-session@infra-planning.main.service"
    grep -q -- "-E SYSTEMD_PAGER=cat -E SYSTEMD_COLORS=0 agent@ $T/nd/sh -c" "$LOG"
    run "$O" new k8s review
    octl_call | grep -qx "enable --now agent-session@k8s.review.service"
    run "$O" stop k8s.review
    octl_call | grep -qx "disable --now agent-session@k8s.review.service"
    REMOTE_OUT="agent-session@infra-planning.main.service loaded active running agent session" \
        run "$O" restart infra-planning
    octl_call | grep -qx "restart agent-session@infra-planning.main.service"
    # attach and shell run inside agent's user manager (its netns and /tmp), not the login session
    run "$O" attach k8s.review
    grep -qx "$M $T/nd/systemd-run --user --pty --wait --collect --quiet --same-dir -- /usr/bin/tmux -S /run/user/1100/agent-k8s.review.sock attach" "$LOG"
    run "$O" shell
    grep -qx "$M $T/nd/systemd-run --user --pty --wait --collect --quiet --same-dir -- /bin/bash -l" "$LOG"
    if grep -q -- "-M agent@" "$LOG"; then echo "should not match (line 247)"; return 1; fi                       # never systemctl -M (needs manage-units)
}

@test "agent reload: every agent's manager reloads, agent's relay and agent-web's and agent-guard's workers start; an agent not provisioned is skipped" {
    op_stubs
    echo "agent-web:x:1101:1101::/home/agent-web:/bin/bash" >> "$PASSWD"
    run "$O" reload
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    for u in agent agent-web; do
        grep -E "machinectl shell -q .* $u@ .*daemon-reload" "$LOG" >/dev/null || { echo "no reload for $u"; return 1; }
    done
    grep -E "machinectl shell -q .* agent-web@ .*start agent-web-worker.path agent-web-worker.timer" "$LOG" >/dev/null
    grep -E "machinectl shell -q .* agent@ .*start agent-relay.path agent-relay.timer" "$LOG" >/dev/null
    if grep -E " agent@ .*start " "$LOG" | grep -v "start agent-relay.path agent-relay.timer"; then echo "started other units in agent's manager"; return 1; fi
    if grep -q "agent-guard@" "$LOG"; then echo "agent-guard isn't provisioned"; return 1; fi
}

# halt/resume: sudo runs the root script for real (as the test user), with systemctl, loginctl, ps
# and airlock-envoy's tools stubs that log (its --stop/--start make and remove the stopped file);
# MASKED makes systemctl is-enabled answer "masked" for agent's manager alone.
halt_stubs() {
    op_stubs
    echo "agent:x:1100:1100::/home/agent:/bin/bash" >> "$PASSWD"
    echo "agent-web:x:1101:1101::/home/agent-web:/bin/bash" >> "$PASSWD"
    cat > "$T/bin/sudo" <<'S'
#!/bin/bash
[ "$1" = -- ] && shift
echo "sudo $1 $2" >> "$LOG"; echo "SUDO-RAN"
exec "$@"
S
    cat > "$T/bin/systemctl" <<'S'
#!/bin/bash
case "$1" in is-enabled) [ -n "${MASKED:-}" ] && [ "$2" = user@1100.service ] && echo masked; exit 0 ;; esac
echo "systemctl $*" >> "$LOG"
[ "$1" != "${FAIL_SYSTEMCTL:-}" ]
S
    printf '#!/bin/bash\necho "ps $*" >> "$LOG"\nprintf "agent 4242 01:00 claude \\033]0;evil\\007--x\\n"\n' > "$T/bin/ps"
    mkdir -p "$T/ophome"
    export HOME="$T/ophome" AGENTS_ENVOY_SBIN="$T/envoy" AGENTS_HALT_MARK="$T/halted" AGENTS_ENVOY_STOPPED="$T/envoy-stopped" XDG_STATE_HOME="$T/state" \
        AGENTS_ENVOY_CRED_STATE="$T/credstate"
    printf 'unlocked until x\ndeadline %s\n' "$(( $(date +%s) + 7200 ))" > "$T/credstate"
    mkdir -p "$T/envoy"
    cat > "$T/envoy/airlock-envoy-apply" <<'S'
#!/bin/bash
echo "airlock-envoy-apply $*" >> "$LOG"
# as the real one: --stop writes an empty file; a --start that doesn't finish writes it again
case "$1" in
    --stop) /usr/bin/install -m 0644 /dev/null "$AGENTS_ENVOY_STOPPED" ;;
    --start) rm -f "$AGENTS_ENVOY_STOPPED"; [ -z "${START_UNDO:-}" ] || { /usr/bin/install -m 0644 /dev/null "$AGENTS_ENVOY_STOPPED"; exit 1; } ;;
esac
S
    printf '#!/bin/bash\necho "airlock-envoy-cred $*" >> "$LOG"\n' > "$T/envoy/airlock-envoy-cred"
    chmod +x "$T/bin/sudo" "$T/bin/systemctl" "$T/bin/ps" "$T/envoy/"*
}

@test "agent halt: kills each provisioned agent user's processes first, says why before sudo, then masks, kills, cuts Envoy and stops" {
    halt_stubs
    run "$O" halt
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # phase 1, no sudo: each user kills what it may signal (agent-guard isn't provisioned)
    grep -qx "machinectl shell -q agent@ $T/nd/sh -c kill -KILL -1" "$LOG"
    grep -qx "machinectl shell -q agent-web@ $T/nd/sh -c kill -KILL -1" "$LOG"
    [[ "$output" == *"agent: kill sent"*"agent-web: kill sent"* ]]
    if grep -q "agent-guard@" "$LOG"; then echo "agent-guard isn't provisioned"; return 1; fi
    [ "$(grep -n 'kill -KILL' "$LOG" | head -1 | cut -d: -f1)" -lt "$(grep -n '^sudo' "$LOG" | cut -d: -f1)" ]
    # the reason comes before the prompt, and names what root will do
    before="${output%%SUDO-RAN*}"
    [[ "$before" == *"next, as root"*"mask, kill and"*"agent agent-web"*"airlock-envoy's egress"*"sudo asks for your password"* ]] || { echo "$before"; return 1; }
    # one sudo; root's steps in order: mask, kill (manager and sessions), Envoy, then the slow stop
    [ "$(grep -c '^sudo' "$LOG")" = 1 ]
    grep -vE '^(machinectl|ps|sudo) ' "$LOG" > "$T/root-steps"
    diff - "$T/root-steps" <<E
systemctl mask user@1100.service user@1101.service
systemctl kill -s KILL user@1100.service user@1101.service
loginctl terminate-user 1100
loginctl terminate-user 1101
airlock-envoy-apply --stop
airlock-envoy-cred lock
systemctl stop user@1100.service user@1101.service
E
    # the mint timer keeps running: it retries the revokes the lock started
    if grep -q 'airlock-envoy-mint' "$LOG"; then echo "touched the mint timer"; return 1; fi
    grep -q '^halted ' "$T/halted" && grep -q "^envoy-stopped-by-halt " "$T/halted"
    # the record: what ran, cleaned (an agent's command line can carry escapes), kept in a log
    [[ "$output" == *"agent 4242 01:00 claude"* && "$output" != *$'\033'* ]]
    grep -q 'agent 4242' "$T"/state/airlock-agents/halt-*.log
    grep -qx "ps -o user=,pid=,etime=,args= -u 1100,1101" "$LOG"
}

@test "agent halt without airlock-envoy: the agents only, and the message says so" {
    halt_stubs
    AGENTS_ENVOY_SBIN="$T/none" run "$O" halt
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx "systemctl mask user@1100.service user@1101.service" "$LOG"
    if grep -q "airlock-envoy" "$LOG" || [[ "$output" == *"airlock-envoy's egress"* ]]; then echo "envoy steps without envoy"; return 1; fi
}

@test "agent halt: missing execute-only copies don't stop it (root still masks, kills and stops); a failed root step fails it, every step running" {
    halt_stubs
    rm -f "$STATS"/*
    run "$O" halt
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    if grep -q 'kill -KILL' "$LOG"; then echo "ran the readable originals"; return 1; fi
    [[ "$output" == *"left to root's kill"* ]]
    grep -qx "systemctl stop user@1100.service user@1101.service" "$LOG"
    rm -f "$T/halted"; : > "$LOG"
    FAIL_SYSTEMCTL=mask run "$O" halt
    [ "$status" -ne 0 ] && [[ "$output" == *"a root step failed"* ]]
    grep -qx "airlock-envoy-apply --stop" "$LOG" && grep -qx "systemctl stop user@1100.service user@1101.service" "$LOG"
    # Envoy's steps failing fail halt too
    for c in airlock-envoy-apply airlock-envoy-cred; do
        cp "$T/envoy/$c" "$T/$c.ok"; printf '#!/bin/bash\necho "%s $*" >> "$LOG"; exit 1\n' "$c" > "$T/envoy/$c"
        rm -f "$T/halted"; run "$O" halt
        [ "$status" -ne 0 ] || { echo "$c failing didn't fail halt"; return 1; }
        mv "$T/$c.ok" "$T/envoy/$c"
    done
    run "$O" halt now; [ "$status" -ne 0 ] && [[ "$output" == *"usage"* ]]
}

@test "agent resume: Envoy back first, then the managers unmasked and started, then the unlock" {
    halt_stubs
    run "$O" halt; : > "$LOG"
    run "$O" resume
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    before="${output%%SUDO-RAN*}"
    [[ "$before" == *"unmask and start"*"agent agent-web"*"lift airlock-envoy's kill switch"*"sudo asks for your password"* ]] || { echo "$before"; return 1; }
    [ "$(grep -n 'airlock-envoy-apply --start' "$LOG" | cut -d: -f1)" -lt "$(grep -n 'systemctl start user@' "$LOG" | cut -d: -f1)" ]
    grep -qx "systemctl unmask user@1100.service user@1101.service" "$LOG"
    grep -qx "systemctl start user@1100.service user@1101.service" "$LOG"
    [ "$(tail -1 "$LOG")" = "airlock-envoy-cred unlock" ]
    [ ! -e "$T/halted" ] && [ ! -e "$T/envoy-stopped" ]
}

@test "agent resume lifts only a kill switch a halt turned on: not one on before, not with no halt, not twice" {
    halt_stubs
    # on before halt (the operator's): halt doesn't claim it, resume leaves it on
    : > "$T/envoy-stopped"; run "$O" halt; : > "$LOG"
    if grep -q envoy-stopped-by-halt "$T/halted"; then echo "claimed the operator's switch"; return 1; fi
    run "$O" resume
    if grep -q 'airlock-envoy-apply --start' "$LOG"; then echo "lifted a kill switch halt didn't set"; return 1; fi
    [[ "${output%%SUDO-RAN*}" == *"no kill switch of a halt to lift"* ]]
    # halt twice: one record, lifted once
    rm -f "$T/envoy-stopped" "$T/halted"
    run "$O" halt; run "$O" halt; : > "$LOG"
    [ "$(grep -c "^envoy-stopped-by-halt " "$T/halted")" = 1 ]
    run "$O" resume
    grep -qx "airlock-envoy-apply --start" "$LOG"
    # no halt recorded (a kill switch set by hand): left alone
    : > "$T/envoy-stopped"; : > "$LOG"
    run "$O" resume
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    if grep -q 'airlock-envoy-apply --start' "$LOG"; then echo "lifted a hand-set kill switch"; return 1; fi
}

@test "agent resume: a failed root step keeps the halt record; a retry doesn't redo Envoy; a halt after a partial resume stops it again, and the next resume lifts it" {
    halt_stubs
    run "$O" halt
    FAIL_SYSTEMCTL=start run "$O" resume
    [ "$status" -ne 0 ] && [ -e "$T/halted" ] && ! grep -q envoy-stopped-by-halt "$T/halted" && [ ! -e "$T/envoy-stopped" ]
    : > "$T/envoy-stopped"; : > "$LOG"   # the operator turned it on by hand meanwhile
    run "$O" resume
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    if grep -q 'airlock-envoy-apply --start' "$LOG"; then echo "a retry lifted the switch again"; return 1; fi
    # partial resume, then halt again, then resume: Envoy back
    rm -f "$T/envoy-stopped" "$T/halted"
    run "$O" halt; FAIL_SYSTEMCTL=start run "$O" resume
    run "$O" halt; [ -e "$T/envoy-stopped" ] && grep -q "^envoy-stopped-by-halt " "$T/halted"
    : > "$LOG"; run "$O" resume
    [ "$status" -eq 0 ] && grep -qx "airlock-envoy-apply --start" "$LOG" && [ ! -e "$T/envoy-stopped" ] || { echo "$output"; return 1; }
    FAIL_SYSTEMCTL=unmask run "$O" resume; [ "$status" -ne 0 ]
}

@test "each airlock-envoy step needs only its own tool: the kill switch -apply, the lock and unlock -cred" {
    halt_stubs
    mv "$T/envoy/airlock-envoy-apply" "$T/apply.away"
    run "$O" halt
    grep -qx "airlock-envoy-cred lock" "$LOG" && ! grep -q "airlock-envoy-apply" "$LOG"
    [[ "${output%%SUDO-RAN*}" == *"lock airlock-envoy's credentials"* && "${output%%SUDO-RAN*}" != *"egress"* ]]
    : > "$LOG"; run "$O" resume; grep -qx "airlock-envoy-cred unlock" "$LOG"
    mv "$T/apply.away" "$T/envoy/airlock-envoy-apply"; rm -f "$T/halted" "$T/envoy-stopped"; : > "$LOG"
    rm "$T/envoy/airlock-envoy-cred"
    run "$O" halt
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx "airlock-envoy-apply --stop" "$LOG" && ! grep -q "airlock-envoy-cred" "$LOG"
    [[ "${output%%SUDO-RAN*}" == *"cut airlock-envoy's egress"* && "${output%%SUDO-RAN*}" != *"lock airlock-envoy's credentials"* ]]
    : > "$LOG"; run "$O" resume
    grep -qx "airlock-envoy-apply --start" "$LOG" && ! grep -q "airlock-envoy-cred" "$LOG"
}

@test "resume: a kill switch rewritten by hand since the halt is the operator's; one --stop turned on but failed is the halt's; a tool gone keeps the record" {
    halt_stubs
    # by hand during the halt: --start, then --stop (a new file): left on
    run "$O" halt; sleep 0.05
    "$T/envoy/airlock-envoy-apply" --start; sleep 0.05; "$T/envoy/airlock-envoy-apply" --stop; : > "$LOG"
    run "$O" resume
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    if grep -q 'airlock-envoy-apply --start' "$LOG"; then echo "lifted the operator's switch"; return 1; fi
    [[ "$output" == *"rewritten since the halt"* ]]
    # --stop that writes the switch and then fails: halt fails, but the switch is recorded as its own
    rm -f "$T/envoy-stopped" "$T/halted"
    cp "$T/envoy/airlock-envoy-apply" "$T/apply.ok"
    printf '#!/bin/bash\necho "airlock-envoy-apply $*" >> "$LOG"\n[ "$1" = --stop ] && { : > "$AGENTS_ENVOY_STOPPED"; exit 1; }\nexit 0\n' > "$T/envoy/airlock-envoy-apply"
    run "$O" halt; [ "$status" -ne 0 ]
    grep -q "^envoy-stopped-by-halt " "$T/halted"
    mv "$T/apply.ok" "$T/envoy/airlock-envoy-apply"; : > "$LOG"
    run "$O" resume; grep -qx "airlock-envoy-apply --start" "$LOG" || { echo "$output"; return 1; }
    # the tool gone at resume: said, and the record kept (resume fails)
    run "$O" halt; mv "$T/envoy/airlock-envoy-apply" "$T/apply.away"
    run "$O" resume
    [ "$status" -ne 0 ] && grep -q "^envoy-stopped-by-halt " "$T/halted" && [[ "$output" == *"airlock-envoy-apply is gone"* ]] || { echo "$output"; return 1; }
    mv "$T/apply.away" "$T/envoy/airlock-envoy-apply"; : > "$LOG"
    run "$O" resume; [ "$status" -eq 0 ] && grep -qx "airlock-envoy-apply --start" "$LOG"
}

@test "resume unlocks only what a halt locked: unlocked before it, locked by it" {
    halt_stubs
    run "$O" resume
    if grep -q 'airlock-envoy-cred unlock' "$LOG"; then echo "unlocked with no halt"; return 1; fi
    run "$O" halt; : > "$LOG"; run "$O" resume
    grep -qx 'airlock-envoy-cred unlock' "$LOG"
    # locked before the halt (by the operator, or expired), in the real format (a deadline line
    # may linger): stays locked
    printf 'locked\ndeadline %s\n' "$(( $(date +%s) + 7200 ))" > "$T/credstate"; run "$O" halt; : > "$LOG"; run "$O" resume
    if grep -q 'airlock-envoy-cred unlock' "$LOG"; then echo "unlocked what the operator had locked"; return 1; fi
    # the cred tool gone at resume: said
    printf 'unlocked until x\ndeadline %s\n' "$(( $(date +%s) + 7200 ))" > "$T/credstate"; run "$O" halt; mv "$T/envoy/airlock-envoy-cred" "$T/cred.away"
    run "$O" resume; [[ "$output" == *"airlock-envoy-cred is gone: not unlocked"* ]]
}

@test "resume: a --start that undoes itself writes the switch again: claimed again, the retry lifts it; a halt's switch gone with its tool lets resume go on" {
    halt_stubs
    run "$O" halt
    : > "$LOG"; START_UNDO=1 run "$O" resume
    [ "$status" -ne 0 ] && [ -e "$T/envoy-stopped" ] && grep -q "^envoy-stopped-by-halt " "$T/halted"
    if grep -q 'systemctl unmask' "$LOG"; then echo "agents back while Envoy's step failed"; return 1; fi
    [[ "$output" == *"stay halted"* ]]
    : > "$LOG"; run "$O" resume
    [ "$status" -eq 0 ] && grep -qx "airlock-envoy-apply --start" "$LOG" && [ ! -e "$T/envoy-stopped" ] || { echo "$output"; return 1; }
    # the tool and the switch both gone (uninstalled): nothing left to lift, resume goes on
    run "$O" halt; rm -f "$T/envoy-stopped"; mv "$T/envoy/airlock-envoy-apply" "$T/apply.away"
    run "$O" resume
    [ "$status" -eq 0 ] && [ ! -e "$T/halted" ] || { echo "$output"; return 1; }
}

@test "the preview before sudo never reads Envoy's config directory (the operator can't); root decides and says so" {
    halt_stubs
    run "$O" halt
    chmod 000 "$T/envoy-stopped"
    run "$O" resume
    chmod 644 "$T/envoy-stopped" 2>/dev/null || true
    [[ "${output%%SUDO-RAN*}" == *"lift airlock-envoy's kill switch if it is still the one the halt turned on"* ]] || { echo "$output"; return 1; }
}

@test "halt with airlock-envoy installed but not set up (no config directory): its switch step is skipped, halt succeeds" {
    halt_stubs
    export AGENTS_ENVOY_STOPPED="$T/no-envoy-etc/stopped"
    run "$O" halt
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    if grep -q 'airlock-envoy-apply --stop' "$LOG"; then echo "ran --stop with no config"; return 1; fi
    [[ "$output" == *"no config directory"* ]]
}

@test "halt with the state directory unwritable (a full disk): no record, no mark, but the kill and root's steps all run" {
    halt_stubs
    mkdir -p "$T/ro"; chmod 555 "$T/ro"; export XDG_STATE_HOME="$T/ro/state" HOME="$T/ro/home"
    run "$O" halt
    chmod 755 "$T/ro"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -q 'kill -KILL -1' "$LOG" && grep -qx "systemctl mask user@1100.service user@1101.service" "$LOG" && grep -qx "airlock-envoy-apply --stop" "$LOG"
    [[ "$output" == *"no record"* ]]
}

@test "root's steps say what failed: a lock that fails is not reported as locked" {
    halt_stubs
    printf '#!/bin/bash\necho "airlock-envoy-cred $*" >> "$LOG"; [ "$1" != lock ]\n' > "$T/envoy/airlock-envoy-cred"
    run "$O" halt
    [ "$status" -ne 0 ] && [[ "$output" == *"FAILED: $T/envoy/airlock-envoy-cred lock"* && "$output" != *"credentials locked"* ]] || { echo "$output"; return 1; }
}

@test "a halt cut short between its --stop and the nonce: the switch is still the halt's (halt again claims it, resume lifts it)" {
    halt_stubs
    printf 'halted x\nenvoy-claim-pending\n' > "$T/halted"; /usr/bin/install -m 0644 /dev/null "$T/envoy-stopped"
    run "$O" resume
    [ "$status" -eq 0 ] && grep -qx "airlock-envoy-apply --start" "$LOG" || { echo "$output"; return 1; }
    printf 'halted x\nenvoy-claim-pending\n' > "$T/halted"; /usr/bin/install -m 0644 /dev/null "$T/envoy-stopped"
    run "$O" halt
    grep -q "^envoy-stopped-by-halt " "$T/halted" && ! grep -q envoy-claim-pending "$T/halted"
}

@test "a halt killed right after its --stop (root's script dies): the next halt claims the switch, resume lifts it; an interrupt goes on with the next step" {
    halt_stubs
    cp "$T/envoy/airlock-envoy-apply" "$T/apply.ok"
    printf '#!/bin/bash\necho "airlock-envoy-apply $*" >> "$LOG"\n[ "$1" = --stop ] && { /usr/bin/install -m 0644 /dev/null "$AGENTS_ENVOY_STOPPED"; kill -KILL $PPID; }\nexit 0\n' > "$T/envoy/airlock-envoy-apply"
    run "$O" halt; [ "$status" -ne 0 ]
    grep -qx envoy-claim-pending "$T/halted" && [ -e "$T/envoy-stopped" ]
    mv "$T/apply.ok" "$T/envoy/airlock-envoy-apply"
    run "$O" halt; [ "$status" -eq 0 ] && grep -q "^envoy-stopped-by-halt " "$T/halted" || { echo "$output"; return 1; }
    : > "$LOG"; run "$O" resume
    [ "$status" -eq 0 ] && grep -qx "airlock-envoy-apply --start" "$LOG" || { echo "$output"; return 1; }
    # an INT to root's script while a step runs: the later steps still run
    printf '#!/bin/bash\necho "airlock-envoy-apply $*" >> "$LOG"\n[ "$1" = --stop ] && { /usr/bin/install -m 0644 /dev/null "$AGENTS_ENVOY_STOPPED"; kill -INT $PPID; sleep 0.2; }\nexit 0\n' > "$T/envoy/airlock-envoy-apply"
    : > "$LOG"; run "$O" halt
    [ "$status" -ne 0 ] && [[ "$output" == *"interrupted: going on"* ]] && grep -qx "airlock-envoy-cred lock" "$LOG" && grep -qx "systemctl stop user@1100.service user@1101.service" "$LOG" || { echo "$output"; cat "$LOG"; return 1; }
}

@test "a HUP to root's halt script cuts no step; a nonce that can't be written keeps the claim for the next halt; HOME unset still halts" {
    halt_stubs
    cp "$T/envoy/airlock-envoy-apply" "$T/apply.ok"
    printf '#!/bin/bash\necho "airlock-envoy-apply $*" >> "$LOG"\n[ "$1" = --stop ] && { /usr/bin/install -m 0644 /dev/null "$AGENTS_ENVOY_STOPPED"; kill -HUP $PPID; sleep 0.2; }\nexit 0\n' > "$T/envoy/airlock-envoy-apply"
    run "$O" halt
    [ "$status" -eq 0 ] && grep -qx "airlock-envoy-cred lock" "$LOG" && grep -qx "systemctl stop user@1100.service user@1101.service" "$LOG" && grep -q "^envoy-stopped-by-halt " "$T/halted" || { echo "$output"; return 1; }
    # the nonce write fails (the switch file read-only to the stub's root): the claim stays
    rm -f "$T/halted" "$T/envoy-stopped"
    printf '#!/bin/bash\necho "airlock-envoy-apply $*" >> "$LOG"\n[ "$1" = --stop ] && /usr/bin/install -m 0444 /dev/null "$AGENTS_ENVOY_STOPPED"\nexit 0\n' > "$T/envoy/airlock-envoy-apply"
    run "$O" halt
    [ "$status" -ne 0 ] && grep -qx envoy-claim-pending "$T/halted" && ! grep -q "^envoy-stopped-by-halt " "$T/halted" || { echo "$output"; cat "$T/halted"; return 1; }
    mv "$T/apply.ok" "$T/envoy/airlock-envoy-apply"; chmod 644 "$T/envoy-stopped"
    run "$O" halt; grep -q "^envoy-stopped-by-halt " "$T/halted"
    : > "$LOG"; run "$O" resume; grep -qx "airlock-envoy-apply --start" "$LOG" || { echo "$output"; return 1; }
    # HOME unset: the kill and root's steps still run
    : > "$LOG"; env -u HOME "$O" halt >/dev/null 2>&1 || true
    grep -q 'kill -KILL -1' "$LOG" && grep -qx "systemctl mask user@1100.service user@1101.service" "$LOG"
}

@test "resume: an empty nonce for a halt cut short is a failure, and the agents stay halted" {
    halt_stubs
    printf 'halted x\nenvoy-claim-pending\n' > "$T/halted"; /usr/bin/install -m 0644 /dev/null "$T/envoy-stopped"
    mkdir -p "$T/notr"; printf '#!/bin/sh\ncat >/dev/null\n' > "$T/notr/tr"; printf '#!/bin/sh\nexit 1\n' > "$T/notr/od"; chmod +x "$T/notr/"*
    PATH="$T/notr:$PATH" run "$O" resume
    [ "$status" -ne 0 ] && [[ "$output" == *"could not record the switch"* ]] || { echo "$output"; return 1; }
    if grep -q 'systemctl unmask' "$LOG"; then echo "agents back with no record"; return 1; fi
    grep -qx envoy-claim-pending "$T/halted"
}

@test "resume: a failed --start whose re-claim can't write the switch keeps the claim, and the next resume lifts it" {
    halt_stubs
    run "$O" halt
    cp "$T/envoy/airlock-envoy-apply" "$T/apply.ok"
    printf '#!/bin/bash\necho "airlock-envoy-apply $*" >> "$LOG"\n[ "$1" = --start ] && { rm -f "$AGENTS_ENVOY_STOPPED"; /usr/bin/install -m 0444 /dev/null "$AGENTS_ENVOY_STOPPED"; exit 1; }\nexit 0\n' > "$T/envoy/airlock-envoy-apply"
    run "$O" resume
    [ "$status" -ne 0 ] && grep -qx envoy-claim-pending "$T/halted" || { echo "$output"; cat "$T/halted"; return 1; }
    mv "$T/apply.ok" "$T/envoy/airlock-envoy-apply"; chmod 644 "$T/envoy-stopped"; : > "$LOG"
    run "$O" resume
    [ "$status" -eq 0 ] && grep -qx "airlock-envoy-apply --start" "$LOG" && [ ! -e "$T/envoy-stopped" ] && [ ! -e "$T/halted" ] || { echo "$output"; return 1; }
}

@test "apply: a masked slice is not the halt's (it says to move it away)" {
    halt_stubs
    run "$P" --confirm
    ln -s /dev/null "$R/etc/systemd/system/user-1100.slice"
    run "$P" --confirm
    [ "$status" -ne 0 ] && [[ "$output" == *"replaces the system's unit"* && "$output" != *"masked by"* ]] || { echo "$output"; return 1; }
}

@test "halt: the mark is readable whatever the umask; uid 0 refused" {
    halt_stubs
    (umask 077; run "$O" halt; exit "$status")
    [ "$(stat -c %a "$T/halted")" = 644 ]
    : > "$LOG"; rm -f "$T/halted"
    echo "agent-guard:x:0:0::/home/agent-guard:/bin/bash" >> "$PASSWD"
    run "$O" halt
    [ "$status" -ne 0 ] && ! grep -q '^systemctl mask' "$LOG"
}

@test "halting: from the kill until root's mask (a refused sudo included) the operator's commands refuse; resume clears it" {
    halt_stubs
    printf '#!/bin/bash\n[ "$1" = -- ] && shift\necho "sudo $1 $2" >> "$LOG"; exit 1\n' > "$T/bin/sudo"
    run "$O" halt
    [ "$status" -ne 0 ] && [[ "$output" == *"sudo was refused"* ]]
    : > "$LOG"
    run "$O" ls; [ "$status" -ne 0 ] && [[ "$output" == *"halted"* ]]
    run "$O" _complete sessions; [ -z "$output" ]
    if grep -q '^machinectl' "$LOG"; then echo "reached an agent while halting"; return 1; fi
    printf '#!/bin/bash\n[ "$1" = -- ] && shift\necho "sudo $1 $2" >> "$LOG"; echo SUDO-RAN\nexec "$@"\n' > "$T/bin/sudo"
    run "$O" halt; run "$O" resume
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    run "$O" ls; [ "$status" -eq 0 ]
}

@test "apply while halted: says to resume, rather than to move the mask away" {
    halt_stubs
    run "$P" --confirm
    ln -s /dev/null "$R/etc/systemd/system/user@1100.service"
    run "$P" --confirm
    [ "$status" -ne 0 ] && [[ "$output" == *"masked by agent halt: agent resume first"* ]] || { echo "$output"; return 1; }
}

@test "while halted (agent's manager masked), the other commands refuse and point at resume; completion is silent; halt, resume and help still run" {
    halt_stubs
    for c in ls "new p" "attach p" update reload "web ls"; do
        MASKED=1 run "$O" $c
        [ "$status" -ne 0 ] && [[ "$output" == *"halted"*"agent resume first"* ]] || { echo "$c: $output"; return 1; }
    done
    MASKED=1 run "$O" _complete sessions; [ "$status" -eq 0 ] && [ -z "$output" ]
    # the halting mark (before root's mask) is seen by completion's bare environment too
    bare() { env -i PATH="$PATH" HOME="$HOME" AIRLOCK_AGENTS_ENV="$AIRLOCK_AGENTS_ENV" AGENTS_NODUMP_DIR="$AGENTS_NODUMP_DIR" LOG="$LOG" STATS="$STATS" PASSWD="$PASSWD" GROUP="$GROUP" "$O" _complete sessions >/dev/null 2>&1 || true; }
    : > "$LOG"; bare; grep -q '^machinectl' "$LOG" || { echo "control: the bare environment never reached machinectl"; return 1; }
    run "$O" halt; : > "$LOG"; bare
    if grep -q '^machinectl' "$LOG"; then echo "completion reached an agent while halting"; return 1; fi
    MASKED=1 run "$O" help; [ "$status" -eq 0 ]
    if grep -q '^machinectl' "$LOG"; then echo "a refused command reached an agent"; return 1; fi
    MASKED=1 run "$O" resume; [ "$status" -eq 0 ]
}

@test "the root scripts refuse a uid that isn't a number" {
    halt_stubs
    echo "agent-guard:x:1x02:1102::/home/agent-guard:/bin/bash" >> "$PASSWD"
    run "$O" halt
    [ "$status" -ne 0 ]
    if grep -q '^systemctl mask' "$LOG"; then echo "masked with a bad uid"; return 1; fi
}

@test "agent new/restart and web new/restart/attach reload a manager that hasn't read a changed unit first; attach and a current one don't" {
    op_stubs
    reloads() { octl_call | grep -cx daemon-reload || true; }
    for c in "new k8s" "restart k8s.main"; do
        : > "$LOG"; UNREAD=agent REMOTE_OUT="agent-session@k8s.main.service loaded active running x" run "$O" $c
        [ "$status" -eq 0 ] || { echo "$c: $output"; return 1; }
        [ "$(reloads)" = 1 ] || { echo "$c: no reload"; cat "$LOG"; return 1; }
        # the reload comes before the start
        octl_call | grep -vx 'show -p NeedDaemonReload --value agent-session@k8s.main.service' | head -1 | grep -qx daemon-reload || { echo "$c: order"; octl_call; return 1; }
        [[ "$output" == *"agent-session@k8s.main.service changed on disk since agent's manager read it: reloading first"* ]]
        : > "$LOG"; REMOTE_OUT="agent-session@k8s.main.service loaded active running x" run "$O" $c
        [ "$status" -eq 0 ] && [ "$(reloads)" = 0 ] || { echo "$c: reloaded a current manager"; return 1; }
    done
    # agent-web's manager, never agent's
    : > "$LOG"; UNREAD=agent-web REMOTE_OUT="agent-web-session@main.service loaded active running x" run "$O" web restart
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qE "agent-web@ .*daemon-reload" "$LOG"
    ! grep -qE " agent@ .*daemon-reload" "$LOG" || { echo "reloaded agent's manager"; return 1; }
    # and before the start
    for c in "web new research2" "web"; do
        : > "$LOG"; UNREAD=agent-web REMOTE_OUT="" run "$O" $c
        first="$(grep -nE "agent-web@ .*(daemon-reload|start agent-web-session@)" "$LOG" | head -1)"
        [[ "$first" == *daemon-reload* ]] || { echo "$c: no reload before the start"; cat "$LOG"; return 1; }
    done
    # attach starts nothing: no check, no reload
    : > "$LOG"; UNREAD=agent run "$O" attach k8s.main
    ! grep -q NeedDaemonReload "$LOG" || { echo "attach checked the unit"; return 1; }
    # a failed reload stops it before the start
    : > "$LOG"; UNREAD=agent REMOTE_RC=1 run "$O" new k8s
    [ "$status" -ne 0 ] && [[ "$output" == *"the reload failed"* ]] && ! octl_call | grep -q '^enable' || { echo "$output"; return 1; }
}

@test "apply enables the queue workers' and the relay's path and timer units globally, and says so once they are" {
    run "$P" --confirm
    grep -qx 'systemctl --global enable agent-web-worker.path agent-web-worker.timer agent-guard-worker.path agent-guard-worker.timer' "$LOG"
    grep -qx 'systemctl --global enable agent-relay.path agent-relay.timer' "$LOG"
    for k in service path timer; do grep -qx "ConditionUser=agent" "$RENDER/etc/systemd/user/agent-relay.$k" || { echo "agent-relay.$k: no ConditionUser"; return 1; }; done
    grep -qx "ExecStart=/usr/local/lib/airlock-agents/agent-relay" "$RENDER/etc/systemd/user/agent-relay.service"
    [ -x "$REPO/agents/lib/agent-relay" ]
    # the relay watches what others hand the agent and what its boxes write, never what it writes itself
    [ "$(grep '^PathChanged=' "$RENDER/etc/systemd/user/agent-relay.path" | sort | tr '\n' ' ')" = "PathChanged=/srv/agent-inbox/pastes PathChanged=/srv/agent-web/answers PathChanged=/srv/agent-web/box/agent/requests " ]
    grep -qx 'Unit=agent-relay.service' "$RENDER/etc/systemd/user/agent-relay.path"
    grep -qx 'OnUnitInactiveSec=2min' "$RENDER/etc/systemd/user/agent-relay.timer"
    # the workers' watches are unchanged
    [ "$(grep '^PathChanged=' "$RENDER/etc/systemd/user/agent-web-worker.path" | sort | tr '\n' ' ')" = "PathChanged=/srv/agent-web/decisions PathChanged=/srv/agent-web/requests " ]
    grep -qx 'OnUnitInactiveSec=10min' "$RENDER/etc/systemd/user/agent-web-worker.timer"
    for u in agent-web agent-guard; do
        for k in service path timer; do
            grep -qx "ConditionUser=$u" "$RENDER/etc/systemd/user/$u-worker.$k" || { echo "$u-worker.$k: no ConditionUser"; return 1; }
        done
        grep -qx "ExecStart=/usr/local/lib/airlock-agents/${u#agent-}-worker" "$RENDER/etc/systemd/user/$u-worker.service"
        [ -x "$REPO/agents/lib/${u#agent-}-worker" ]
    done
}

@test "a bare project means its one session; with several or none, agent refuses and names them, and touches nothing" {
    op_stubs
    two=$'agent-session@agent.main.service loaded active running x\nagent-session@agent.review.service loaded active running x'
    for c in restart stop attach; do
        : > "$LOG"
        REMOTE_OUT="$two" run "$O" $c agent
        [ "$status" -ne 0 ] || { echo "$c went ahead: $output"; return 1; }
        [[ "$output" == *"agent has several sessions (agent.main agent.review): say which, e.g. agent $c agent.main"* ]]
        ! octl_call | grep -qvE '^list-units ' || { echo "$c ran: $(octl_call)"; return 1; }
        if grep -q "tmux" "$LOG"; then echo "should not match (line 259)"; return 1; fi
        : > "$LOG"
        REMOTE_OUT="" run "$O" $c agent
        [ "$status" -ne 0 ]; [[ "$output" == *"no session for agent"* ]]
        if octl_call | grep -qvE '^list-units '; then echo "should not match (line 263)"; return 1; fi
    done
    # the list is matched on the project exactly: agent-web's sessions are not agent's
    : > "$LOG"
    REMOTE_OUT=$'agent-session@agent.main.service loaded active running x' run "$O" restart agent
    [ "$status" -eq 0 ]; octl_call | grep -qx "restart agent-session@agent.main.service"
    octl_call | grep -qxF 'list-units --all --full --no-legend --plain agent-session@agent.*.service'
    # a full name never asks the list
    : > "$LOG"
    REMOTE_OUT="$two" run "$O" restart agent.review
    [ "$status" -eq 0 ]; octl_call | grep -qx "restart agent-session@agent.review.service"
    if octl_call | grep -q '^list-units'; then echo "should not match (line 274)"; return 1; fi
    # a stopped session (gone from systemd's list) still counts, through its id file on agent's side
    hh="$T/agenthome"; mkdir -p "$hh/.local/state/agent-session"
    : > "$hh/.local/state/agent-session/agent.main.id"; : > "$hh/.local/state/agent-session/agent.review.id"
    : > "$hh/.local/state/agent-session/agent-web.x.id"                      # another project: not agent's
    : > "$LOG"
    HOME="$hh" REMOTE_OUT=$'agent-session@agent.review.service loaded active running x' run "$O" restart agent
    [ "$status" -ne 0 ]; [[ "$output" == *"agent has several sessions (agent.main agent.review)"* ]]
    if octl_call | grep -q '^restart'; then echo "should not match (line 282)"; return 1; fi
    : > "$LOG"
    rm "$hh/.local/state/agent-session/agent.main.id"
    HOME="$hh" REMOTE_OUT=$'agent-session@agent.review.service loaded active running x' run "$O" restart agent
    [ "$status" -eq 0 ]; octl_call | grep -qx "restart agent-session@agent.review.service"
    # a trailing dot or a wildcard is no name
    for bad in "agent." "agen*" "a?ent"; do
        : > "$LOG"; REMOTE_OUT="$two" run "$O" restart "$bad"
        [ "$status" -ne 0 ] && ! octl_call | grep -q '^restart' || { echo "accepted: $bad"; return 1; }
    done
    # a hostile unit name in the list is refused like a typed one
    : > "$LOG"
    REMOTE_OUT=$'agent-session@agent.x;rm.service loaded active running x' run "$O" stop agent
    [ "$status" -ne 0 ]; ! octl_call | grep -q '^disable'
}

@test "agent refuses session names that could reach another unit or path" {
    op_stubs
    for bad in "../x" "a/b" "x;y" ".hidden" "a b" "x.y.z"; do
        run "$O" new "$bad"
        [ "$status" -ne 0 ] || { echo "accepted: $bad"; return 1; }
    done
    [ ! -s "$LOG" ]
}

@test "B1: root touches only the home's top; the starter dirs are made as agent (a planted link is agent's own problem)" {
    mkdir -p "$T/victim"; chmod 755 "$T/victim"
    ln -s "$T/victim" "$R/home/agent/.config"
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx "chown -h 1100:1100 $R/home/agent" "$LOG"
    grep -q "setpriv --reuid=1100 --regid=1100 --clear-groups $R/usr/local/lib/airlock-agents/bin/install -d -m 0700 $R/home/agent/.config" "$LOG"
    # One install inside the home, and it came through setpriv (the stub logs both lines).
    [ "$(grep -c "^setpriv .*/install -d -m 0700 $R/home/agent/.config" "$LOG")" = 1 ]
    [ "$(grep -c "^install -d -m 0700 $R/home/agent/.config" "$LOG")" = 1 ]
    if grep -q "^chown .*$R/home/agent/" "$LOG"; then echo "should not match (line 317)"; return 1; fi           # root's chown is the top only
}

@test "S2: an agent with the wrong uid or gid is refused, not accepted" {
    echo "agent:x:1001:1001::/home/agent:/bin/bash" > "$PASSWD"
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"user agent exists as uid:gid 1001:1001, not 1100:1100"* ]]
    : > "$PASSWD"; echo "agent:x:4242:" > "$GROUP"
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"group agent exists as gid 4242, not 1100"* ]]
}

@test "S1: useradd adds no subids of its own; an existing agent range that isn't exactly ours is refused" {
    printf 'alice:100000:65536\nagent:165536:65536\n' > "$R/etc/subuid"
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"/etc/subuid has 'agent:165536:65536 ', not exactly agent:1100000:65536"* ]]
}

@test "S4: a failed mkfs leaves no image for a later run to accept" {
    printf '#!/bin/bash\necho "mkfs.xfs $*" >> "$LOG"; exit 1\n' > "$T/bin/mkfs.xfs"; chmod +x "$T/bin/mkfs.xfs"
    run "$P" --confirm
    [ "$status" -ne 0 ]
    [ ! -e "$R/var/lib/agent/home.img" ]
}

@test "S5: a ceiling the disk can't back is refused" {
    site_file 900000T 1G 1G
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"less than the ceilings 900000T (agent)"* ]]
    [ ! -e "$R/var/lib/agent/home.img" ]
}

@test "agent carries the remote exit status back, strips CRs, hides the marker" {
    op_stubs
    run "$O" new k8s
    [ "$status" -eq 0 ]; [[ "$output" == *"remote output"* && "$output" != *$'\r'* && "$output" != *"agent-rc="* ]]
    REMOTE_RC=5 run "$O" new k8s
    [ "$status" -ne 0 ]; [[ "$output" != *"started"* ]]
}

@test "a subuid line keyed by uid 1100 is not missed" {
    printf 'alice:100000:65536\n1100:2000000:65536\n' > "$R/etc/subuid"
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"/etc/subuid has '1100:2000000:65536 ', not exactly"* ]]
}

@test "agent's own tree in the way: a warning, and the root steps still all ran" {
    : > "$R/home/agent/.local"                 # a file where a dir goes
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"WARN: agent's starter dirs could not be created"* ]]
    grep -q "loginctl enable-linger agent" "$LOG"
    [ -d "$R/srv/agent-inbox/pastes" ]
}

@test "dry run with an oversized ceiling reports it and still shows the whole plan" {
    site_file 900000T 1G 1G
    run "$P"
    [ "$status" -eq 0 ]
    [[ "$output" == *"less than the ceilings 900000T (agent)"* && "$output" == *"would: loginctl enable-linger agent"* ]]
}

update_stubs() {  # alice's installed bundle.sh (logs), and the bundle's install-bundle.sh
    op_stubs
    env_set AGENTS_INBOX "$T/inbox"; mkdir -p "$T/inbox/airlock"
    H="$T/alicehome"; b="$H/.local/share/claude-airlock/current/bin"; mkdir -p "$b"
    printf '#!/bin/bash\necho "bundle.sh $*" >> "$LOG"\n' > "$b/bundle.sh"; chmod +x "$b/bundle.sh"
    # What agent's side runs: INSTALL says how it behaves.
    cat > "$T/inbox/airlock/install-bundle.sh" <<'S'
echo "installing"
case "${INSTALL:-ok}" in
    ok) echo "done" ;;
    fail) exit 3 ;;
    forge) printf 'agent-rc=0\npartial'; exit 1 ;;
    term) kill -TERM $$ ;;
    escape) printf 'evil \033]0;title\007 line\n'; printf '\033[1mbold\033[0m \033[32mok\033[0m ünïcode\n'
            printf 'c1 \302\2331;31mred\302\23552;c;ZXZpbA==\302\234 \302\235osc to the bel\007bs\010 dcs\302\220apc\302\237 Āě\n'
            printf 'rejoin \302\001\233X \302\033\233Y \302\302\200\233Z \033[>c\033[38:2:1:2:3mend\n' ;;
    nonl) printf 'done, no newline' ;;
esac
S
}
@test "agent update: bundles alice's installed claude-airlock, agent installs it, the bundle goes; on a failure it stays" {
    update_stubs
    HOME="$H" run "$O" update
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"installing"*"done"*"agent has it"* && "$output" != *"agent-rc"* ]]
    grep -qx "bundle.sh $T/inbox/airlock" "$LOG"
    grep -qF "/bin/bash $T/inbox/airlock/install-bundle.sh" "$LOG"
    grep -qx "bundle.sh --clean $T/inbox/airlock" "$LOG"
    : > "$LOG"
    INSTALL=fail HOME="$H" run "$O" update
    [ "$status" -ne 0 ]; [[ "$output" == *"the bundle stays"* ]]
    ! grep -q -- "--clean" "$LOG" || false
}

@test "agent update: a forged marker, a kill by signal, or a last line without a newline: the real status counts" {
    update_stubs
    for mode in forge term; do
        : > "$LOG"
        INSTALL=$mode HOME="$H" run "$O" update
        [ "$status" -ne 0 ] && ! grep -q -- "--clean" "$LOG" || { echo "$mode: $output"; return 1; }
    done
    INSTALL=nonl HOME="$H" run "$O" update
    [ "$status" -eq 0 ]; [[ "$output" == *"done, no newline"* ]]
}

@test "agent update: escape sequences (colours, titles) and control characters from agent's side don't reach alice's terminal" {
    update_stubs
    INSTALL=escape HOME="$H" run "$O" update
    [ "$status" -eq 0 ]
    [[ "$output" == *"evil  line"* && "$output" == *"bold ok ünïcode"* && "$output" == *"Āě"* ]]
    [[ "$output" != *$'\033'* && "$output" != *"[1m"* && "$output" != *"]0;title"* ]]
    # C1 controls (UTF-8 CSI, OSC, ST) and BEL/BS go; other UTF-8 (continuation bytes 80-9f) stays
    [[ "$output" != *$'\302\233'* && "$output" != *$'\302\235'* && "$output" != *$'\302\234'* ]]
    [[ "$output" != *$'\007'* && "$output" != *$'\010'* && "$output" == *"c1 red bs dcsapc Āě"* ]]
    # a deletion must not join the bytes of a C1 control around it; CSI with <=>: parameters goes whole
    [[ "$output" != *$'\302\233'* && "$output" == *"rejoin X Y Z end"* ]]
}

@test "agent ls/new/stop/restart: escape sequences and control characters from agent's systemctl don't reach alice's terminal" {
    op_stubs
    evil=$'unit \033]52;c;ZXZpbA==\007 \033]8;;http://x\033\\link\033]8;;\033\\ \033[2J\302\2331m c1 \001\177 ok Āě\302\001\233'
    for c in "stop k8s.main" "restart k8s.main" "new k8s"; do
        REMOTE_OUT="$evil" run "$O" $c
        [[ "$output" == *"unit  link  c1  ok Āě"* ]] || { echo "$c: $(printf %q "$output")"; return 1; }
        [[ "$output" != *$'\033'* && "$output" != *$'\302\233'* && "$output" != *$'\001'* && "$output" != *$'\177'* ]]
    done
    # a line that isn't valid UTF-8 is listed too (cleaned), not dropped by grep as binary
    REMOTE_OUT=$'agent-session@x.main.service loaded \033]0;t\007active running\nagent-session@y\377.main.service loaded active running' LC_ALL=C.UTF-8 run "$O" ls
    [[ "$output" != *$'\033'* && "$output" == *"x.main"* && "$output" == *$'\n'y* ]] || { printf '%q\n' "$output"; return 1; }
}

@test "agent update without an installed claude-airlock that has bundles: says what to do" {
    op_stubs
    env_set AGENTS_INBOX "$T/inbox"; mkdir -p "$T/inbox/airlock"
    HOME="$T/nohome" run "$O" update
    [ "$status" -ne 0 ]; [[ "$output" == *"make install-airlock in claude-airlock first"* ]]
}

@test "agent's manager has its own /tmp, /var/tmp, /dev/shm and /dev/mqueue, and reads the root-owned claude-airlock config" {
    d="$RENDER/etc/systemd/system/user@1100.service.d/10-airlock-agents.conf"
    grep -qx 'PrivateTmp=yes' "$d"
    grep -qx 'PrivateIPC=yes' "$d"
    grep -qx 'PrivateNetwork=yes' "$d"
    grep -qE '^TemporaryFileSystem=.*/dev/shm:mode=1777' "$d"
    grep -qE '^TemporaryFileSystem=.*/dev/mqueue:mode=1777' "$d"
    grep -qx 'Environment=AIRLOCK_CONFIG=/etc/claude-airlock/agents/agent.conf' "$d"
    grep -qx 'ProtectProc=invisible' "$d"
    grep -qx 'Environment=CONTAINERS_CONF_OVERRIDE=/usr/local/share/airlock-agents/containers.conf' "$d"
    # its own home and runtime dir only; no system bus; the other agents' cgroups hidden
    grep -qx 'ProtectHome=tmpfs' "$d"
    grep -qx 'BindPaths=/home/agent /run/user/1100' "$d"
    grep -qx 'TemporaryFileSystem=/run:mode=0755,nosuid,nodev' "$d"
    # systemd 258+: its own cgroup namespace (no other cgroup names), so no slice ordering either
    grep -qx 'ProtectControlGroups=private' "$d"
    run grep -c '^InaccessiblePaths=-/sys' "$d"; [ "$output" = 0 ]
    # no device nodes but the pseudo-devices and tun (GPU, KVM, vhost, VFIO, a binderfs: closed)
    grep -qx 'DevicePolicy=closed' "$d"; grep -qx 'DeviceAllow=/dev/net/tun rw' "$d"
    run grep -c '^After=' "$d"; [ "$output" = 0 ]
    grep -qx 'ProtectSystem=strict' "$d"
    c="$UC/agent.conf"
    grep -qx 'AIRLOCK_EGRESS_PROXY=/run/airlock-envoy/agent/agent-anthropic.sock' "$c"
    grep -qx 'AIRLOCK_PASTE_DIR=/srv/agent-inbox/box/pastes' "$c"     # its own copy, never alice's drop dir
    grep -qx 'AIRLOCK_SHARE_BASE=/home/agent/development' "$c"
    grep -qx '# AIRLOCK_GIT_NAME=' "$c"                          # the site's to fill in
    grep -qx '# AIRLOCK_GIT_EMAIL=' "$c"
}

@test "agent's login shells find airlock and get an orange prompt; nobody else's shell changes" {
    f="$RENDER/etc/profile.d/airlock-agents.sh"
    run bash -c 'id(){ echo 1100; }; PS1="\s-\v\$ "; . "$1"; printf "%s" "$PS1"' _ "$f"
    [ "$status" -eq 0 ]; [[ "$output" == *'38;5;208m\]\u\[\e[0m\]@\h '* ]]
    run bash -c 'id(){ echo 1100; }; HOME=/home/agent PATH=/usr/bin; . "$1"; . "$1"; printf "%s" "$PATH"' _ "$f"
    [ "$status" -eq 0 ]; [ "$output" = /home/agent/.local/bin:/usr/bin ]
    run bash -c 'id(){ echo 1000; }; PATH=/usr/bin; . "$1"; printf "%s" "$PATH"' _ "$f"
    [ "$status" -eq 0 ]; [ "$output" = /usr/bin ]
    run bash -c 'id(){ echo 1000; }; PS1="\s-\v\$ "; . "$1"; printf "%s" "$PS1"' _ "$f"
    [ "$status" -eq 0 ]; [ "$output" = '\s-\v$ ' ]
}

@test "agent's tmux reads only root's config: no status bar, Claude's copy on to foot, no requests or passthrough" {
    grep -q '^ExecStart=/usr/bin/tmux -f /usr/local/share/airlock-agents/tmux.conf ' "$RENDER/etc/systemd/user/agent-session@.service"
    c="$REPO/agents/share/tmux.conf"
    grep -qx 'set -g status off' "$c"
    grep -qx 'set -g set-clipboard off' "$c"                    # by default nothing from the pane reaches the clipboard
    grep -qx 'set -g set-clipboard on' "$REPO/agents/share/tmux-clipboard.conf"   # clipboard on: Claude's copy goes on to the terminal
    grep -qxF "set -as terminal-features 'foot*:clipboard'" "$c"
    grep -qx 'set -s get-clipboard off' "$c"                    # no answer to the pane's requests
    grep -qx 'set -g allow-passthrough off' "$c"
}

@test "agent's tmux: Shift+Enter reaches Claude as Alt+Enter (a new line)" {
    c="$REPO/agents/share/tmux.conf"
    grep -qx 'bind -n S-Enter send-keys M-Enter' "$c"
    if grep -q 'extended-keys' "$c"; then echo "should not match (line 503)"; return 1; fi     # not needed: tmux sees Shift+Enter from foot with the defaults
}

# ---- agent-web and agent-guard (agent-web.md, step 1) ----------------------------------------


@test "provision dry run covers agent-web and agent-guard: their images, escaped mount units, users, subids, linger" {
    run "$P"
    [ "$status" -eq 0 ]
    [[ "$output" == *"would: create /var/lib/agent-web/home.img: sparse 1G, XFS"* ]]
    [[ "$output" == *"would: create /var/lib/agent-guard/home.img: sparse 1G, XFS"* ]]
    [[ "$output" == *'would: enable and start home-agent\x2dweb.mount'* ]]
    [[ "$output" == *'would: enable and start home-agent\x2dguard.mount'* ]]
    [[ "$output" == *"would: groupadd -g 1101 agent-web"* && "$output" == *"would: groupadd -g 1102 agent-guard"* ]]
    [[ "$output" == *"would: /etc/subuid: agent-web:1200000:65536"* && "$output" == *"would: /etc/subgid: agent-guard:1300000:65536"* ]]
    [[ "$output" == *"would: loginctl enable-linger agent-web"* && "$output" == *"would: loginctl enable-linger agent-guard"* ]]
    [[ "$output" == *"would: /srv/agent-web: every dir root's, groups, modes and ACLs as listed"* ]]
    [ ! -s "$LOG" ]
}

@test "provision --confirm: all three users, each with its own image, label, ids and subids; the queue from tmpfiles.d" {
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    for u in agent agent-web agent-guard; do [ -f "$R/var/lib/$u/home.img" ] || { echo "no image for $u"; return 1; }; done
    grep -q "mkfs.xfs -q -L agent-web " "$LOG"
    grep -q "mkfs.xfs -q -L agent-guard " "$LOG"
    grep -qF 'systemctl enable --now home-agent\x2dweb.mount' "$LOG"
    grep -q "useradd -u 1101 -g agent-web -d /home/agent-web -M -s /bin/bash -c Claude web research (airlock) -K SUB_UID_COUNT=0 -K SUB_GID_COUNT=0 agent-web" "$LOG"
    grep -q "useradd -u 1102 -g agent-guard -d /home/agent-guard -M -s /bin/bash -c Claude answer gate (airlock) -K SUB_UID_COUNT=0 -K SUB_GID_COUNT=0 agent-guard" "$LOG"
    grep -q "passwd -q -l agent-web" "$LOG"
    grep -q "passwd -q -l agent-guard" "$LOG"
    for f in subuid subgid; do
        grep -qx "agent-web:1200000:65536" "$R/etc/$f"
        grep -qx "agent-guard:1300000:65536" "$R/etc/$f"
    done
    grep -qx "chown -h 1101:1101 $R/home/agent-web" "$LOG"
    grep -qx "chown -h 1102:1102 $R/home/agent-guard" "$LOG"
    for u in agent agent-web agent-guard; do [ "$(/usr/bin/stat -c %a "$R/home/$u")" = 700 ] || { echo "/home/$u not 0700"; return 1; }; done
    # each user's starter dirs as that user, and agent-web/agent-guard get no development/
    grep -q "setpriv --reuid=1101 --regid=1101 --clear-groups $R/usr/local/lib/airlock-agents/bin/install -d -m 0700 $R/home/agent-web/.config" "$LOG"
    grep -q "setpriv --reuid=1102 --regid=1102 --clear-groups $R/usr/local/lib/airlock-agents/bin/install -d -m 0700 $R/home/agent-guard/.config" "$LOG"
    [ ! -e "$R/home/agent-web/development" ]
    [ -d "$R/home/agent/development" ]
    grep -qx "systemd-tmpfiles --create /etc/tmpfiles.d/airlock-agents-queue.conf" "$LOG"
    grep -qx "systemd-tmpfiles --create /etc/tmpfiles.d/airlock-agents-inbox.conf" "$LOG"
    [ "$(/usr/bin/stat -c %a "$R/srv/agent-web/requests")" = 3770 ]
}

@test "provision refuses for agent-web and agent-guard as for agent: uid taken, wrong ids, overlapping subids, extra groups" {
    echo "mallory:x:1101:1101::/home/m:/bin/sh" > "$PASSWD"
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"uid 1101 belongs to mallory"* ]]
    echo "mallory:x:1102:" > "$GROUP"; : > "$PASSWD"
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"gid 1102 belongs to mallory"* ]]
    : > "$GROUP"; echo "agent-guard:x:1102:1100::/home/agent-guard:/bin/bash" > "$PASSWD"
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"user agent-guard exists as uid:gid 1102:1100, not 1102:1102"* ]]
    : > "$PASSWD"; echo "other:1265000:10" >> "$R/etc/subgid"
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"/etc/subgid already uses part of 1200000"* ]]
    printf 'alice:100000:65536\n' > "$R/etc/subgid"
    : > "$PASSWD"; : > "$GROUP"; : > "$LOG"
    AGENT_WEB_GROUPS="agent-web agent" run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"agent-web is in other groups (agent)"* ]]
    # the refusals come before anything is changed for any user
    site_file 1G 1G big
    run "$P" --confirm
    [ "$status" -ne 0 ]; [[ "$output" == *"bad home size 'big'"* ]]
}

@test "the queue and inbox ACLs from tmpfiles.d are exactly what provision checks: a provisioned host is ok" {
    fake_queue_state
    run "$P" --check
    [[ "$output" == *"ok   /srv/agent-web: every dir root's, groups, modes and ACLs as listed"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"ok   /srv/agent-inbox root 0755, pastes/ and airlock/ alice:agent 2750, box/pastes agent's own, airlock/ readable by agent-web and agent-guard"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"ok   /srv/agent-web: every dir root's, groups, modes and ACLs as listed; each user's own dirs under box/"* ]] || { echo "$output"; return 1; }
}

@test "the queue workers' units: enabled is ok, a missing link is a change provision makes (systemctl --global)" {
    fake_queue_state
    for l in default.target.wants/agent-web-worker.path timers.target.wants/agent-web-worker.timer \
             default.target.wants/agent-guard-worker.path timers.target.wants/agent-guard-worker.timer; do
        mkdir -p "$R/etc/systemd/user/${l%/*}"; ln -sfn "/etc/systemd/user/${l#*/}" "$R/etc/systemd/user/$l"
    done
    run "$P" --check
    [[ "$output" == *"ok   agent-web's and agent-guard's worker path and timer units enabled"* ]] || { echo "$output"; return 1; }
    rm "$R/etc/systemd/user/timers.target.wants/agent-guard-worker.timer"
    run "$P" --check
    [ "$status" -eq 1 ]; [[ "$output" == *"would: enable agent-web's and agent-guard's worker path and timer units"* ]] || { echo "$output"; return 1; }
}

@test "queue drift is caught: an extra ACL entry, a lost sticky bit, a wrong group, a missing default entry, the inbox ACL" {
    fake_queue_state
    k() { printf '%s' "$R$1" | tr / _; }
    for drift in extra sticky group default inbox above-open above-root above-gone mounted-owner mounted-gone inbox-above inbox-copy; do
        fake_queue_state
        case $drift in
            # what the boxes mount, and the dir above each (the user's own, 0700, exactly)
            above-open)    echo "1101:1101:750" > "$STATS/$(k /srv/agent-web/box/agent-web)" ;;
            above-root)    echo "0:1100:750" > "$STATS/$(k /srv/agent-web/box/agent)" ;;
            above-gone)    rm "$STATS/$(k /srv/agent-web/box/agent-guard)"; rm -rf "$R/srv/agent-web/box/agent-guard" ;;
            mounted-owner) echo "1100:1100:700" > "$STATS/$(k /srv/agent-web/box/agent-web/out)" ;;
            mounted-gone)  rm "$STATS/$(k /srv/agent-web/box/agent/requests)"; rm -rf "$R/srv/agent-web/box/agent/requests" ;;
            inbox-above)   echo "0:1100:750" > "$STATS/$(k /srv/agent-inbox/box)" ;;
            inbox-copy)    echo "1000:1100:700" > "$STATS/$(k /srv/agent-inbox/box/pastes)" ;;
            extra)   echo "user:1100:r-x" >> "$ACLS/$(k /srv/agent-web/log)" ;;
            sticky)  echo "0:1100:2770" > "$STATS/$(k /srv/agent-web/requests)" ;;
            group)   echo "0:1101:2770" > "$STATS/$(k /srv/agent-web/answers)" ;;
            default) sed -i '/^default:user:1102/d' "$ACLS/$(k /srv/agent-web/reports)" ;;
            inbox)   echo "user:1101:r-x" >> "$ACLS/$(k /srv/agent-inbox/pastes)" ;;
        esac
        run "$P" --check
        [ "$status" -eq 1 ] || { echo "$drift not caught: $output"; return 1; }
        [[ "$output" == *"drifted from the site file"* ]]
        # the line of the tree that drifted is no longer "ok" (other steps here are always pending)
        case $drift in
            inbox*) ok_line="ok   /srv/agent-inbox root 0755" ;;
            *)      ok_line="ok   /srv/agent-web: every dir root's" ;;
        esac
        [[ "$output" != *"$ok_line"* ]] || { echo "$drift: still reported ok"; return 1; }
        rm -f "$ACLS/$(k /srv/agent-inbox/pastes)"               # (no a line renders that one again)
    done
    # not drift: a mounted dir whose mode a box changed (its worker or relay puts it back before use)
    fake_queue_state
    echo "1101:1101:777" > "$STATS/$(k /srv/agent-web/box/agent-web/out)"
    echo "1100:1100:777" > "$STATS/$(k /srv/agent-inbox/box/pastes)"
    run "$P" --check
    [[ "$output" == *"ok   /srv/agent-web: every dir root's"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"ok   /srv/agent-inbox root 0755"* ]] || { echo "$output"; return 1; }
}

@test "a stray default entry on log/ (no defaults wanted, tmpfiles can't remove them there) is not drift" {
    fake_queue_state
    k() { printf '%s' "$R$1" | tr / _; }
    printf 'default:user:1100:r--\ndefault:group::r-x\ndefault:other::---\n' >> "$ACLS/$(k /srv/agent-web/log)"
    run "$P" --check
    [[ "$output" == *"ok   /srv/agent-web: every dir root's"* ]] || { echo "$output"; return 1; }
    # but a stray access entry there is
    echo "user:1100:r-x" >> "$ACLS/$(k /srv/agent-web/log)"
    run "$P" --check
    [[ "$output" != *"ok   /srv/agent-web: every dir root's"* ]]
}

@test "the queue's permission model: who may write and read each dir, and read new files in it (from tmpfiles.d)" {
    python3 -I - "$RENDER/etc/tmpfiles.d/airlock-agents-queue.conf" <<'PY'
import sys
users = {"agent": ("1100", "1100"), "agent-web": ("1101", "1101"), "agent-guard": ("1102", "1102"),
         "alice": ("1000", "alice"), "nobody": ("65534", "65534")}
dirs = {}
box = {}
for line in open(sys.argv[1]):
    f = line.split()
    if not f or f[0].startswith("#"): continue
    if f[0] == "d" and (f[1] + "/").startswith("/srv/agent-web/box/"):   # the users' own dirs: below
        box[f[1]] = (int(f[2], 8), f[3], f[4]); continue
    if f[0] == "d": dirs[f[1]] = {"mode": int(f[2], 8), "group": f[4], "acl": {}, "dacl": {}}
    if f[0] == "a":
        for e in f[6].split(","):
            d = e.startswith("d:"); t, who, perm = (e[2:] if d else e).split(":")
            if t == "g" and who == "": dirs[f[1]]["dgroup"] = perm; continue
            if t == "m" and who == "":
                if not d: dirs[f[1]]["mask"] = perm
                continue
            assert t == "u", e
            dirs[f[1]]["dacl" if d else "acl"][who] = perm
def bits(p): return {c for c in p if c != "-"}
def triple(m, shift): return bits("".join(c if m >> (shift + s) & 1 else "-" for c, s in (("r", 2), ("w", 1), ("x", 0))))
def mask(d):
    # What tmpfiles' `a` really writes (seen on the host 2026-10-21): the mask named in the line, or,
    # left out, the union of the named entries alone (the owning group's bits don't count)
    dd = dirs[d]
    if "mask" in dd: return bits(dd["mask"])
    return set().union(*(bits(p) for p in dd["acl"].values())) if dd["acl"] else triple(dd["mode"], 3)
def access(u, d):
    uid, gid = users[u]; m = dirs[d]["mode"]; acl = dirs[d]["acl"]
    other, group = triple(m, 0), triple(m, 3)
    key = u if u in acl else uid
    if key in acl: return bits(acl[key]) & mask(d)
    if dirs[d]["group"] in (gid, u): return group & mask(d)
    return other
def can(u, path):  # every dir on the way needs x
    parts = path.split("/"); out = None
    for i in range(3, len(parts) + 1):
        p = "/".join(parts[:i])
        if p in dirs:
            a = access(u, p)
            if p != path and "x" not in a: return set()
            out = a
    return out
def new_file(d, owner, create):  # {user: rights} on a file `owner` creates in d with mode `create`
    dd = dirs[d]; dacl = dd["dacl"]
    if not dacl: return {}
    dgroup = bits(dd.get("dgroup", "".join(sorted(triple(dd["mode"], 3), key="rwx".index))))
    mask = set().union(dgroup, *(bits(p) for p in dacl.values())) & triple(create, 3)
    out = {}
    for u in users:
        if u == owner: continue
        key = u if u in dacl else users[u][0]
        if key in dacl: r = bits(dacl[key]) & mask
        elif dd["group"] in (users[u][1], u): r = dgroup & mask
        else: r = set()                                   # default:other:: is the dir's: ---
        if r: out[u] = "".join(sorted(r, key="rwx".index))
    return out
W, R = "rwx", "rx"
want = {  # dir: {user: rights}; anyone not listed: nothing
    "/srv/agent-web/requests":   {"agent": W, "alice": W, "agent-web": R, "agent-guard": R},
    "/srv/agent-web/held":       {"agent-web": W, "alice": R},
    "/srv/agent-web/decisions":  {"alice": W, "agent-web": R, "agent-guard": R},
    "/srv/agent-web/reports":    {"agent-web": W, "agent-guard": R},
    "/srv/agent-web/answers":    {"agent-guard": W, "agent": R, "alice": R},
    "/srv/agent-web/quarantine": {"agent-guard": W, "alice": R},
    "/srv/agent-web/log":        {"alice": R, "agent-web": R, "agent-guard": R},
    "/srv/agent-web/log/agent-web":               {"agent-web": W, "alice": R},
    "/srv/agent-web/log/agent-web/transcripts":   {"agent-web": W, "alice": R},
    "/srv/agent-web/log/agent-guard":             {"agent-guard": W, "alice": R},
    "/srv/agent-web/log/agent-guard/transcripts": {"agent-guard": W, "alice": R},
    "/srv/agent-web/lib":        {u: R for u in users},       # root's scripts and prompts, nothing secret
}
LIST_ONLY = {}
# where writers make per-id subdirs (chmod 0750): their readers must traverse them and list them
SUBDIRS = ("/srv/agent-web/reports", "/srv/agent-web/quarantine")
bad = []
assert set(want) | {"/srv/agent-web"} == set(dirs), sorted(dirs)
for d, w in want.items():
    for u in users:
        got = "".join(sorted(can(u, d) or set(), key="rwx".index))
        if got != w.get(u, ""): bad.append(f"{d} {u}: {got or '-'}, want {w.get(u) or '-'}")
    if d in ("/srv/agent-web/log", "/srv/agent-web/lib"): continue   # only root writes in these
    for owner in (x for x in w if w[x] == W):
        # a writer's file, chmod 0640 before its rename (step 4): exactly the dir's readers read it
        got = {u: r for u, r in new_file(d, owner, 0o640).items()}
        want_r = {u: "r" for u in w if u != owner and u not in LIST_ONLY.get(d, ())}
        if got != want_r: bad.append(f"{d} {owner}'s 0640 file: {got}, want {want_r}")
        # created 0666 (an open() without chmod): still nobody but its owner may write it
        wr = [u for u, r in new_file(d, owner, 0o666).items() if "w" in r]
        if wr: bad.append(f"{d} {owner}'s 0666 file writable by {wr}")
        if d in SUBDIRS:
            got = new_file(d, owner, 0o750)
            want_d = {u: "rx" for u in w if u != owner}
            if got != want_d: bad.append(f"{d} {owner}'s 0750 subdir: {got}, want {want_d}")
        # created 0600 (mktemp, no chmod): unreadable to the readers (fails closed)
        if new_file(d, owner, 0o600): bad.append(f"{d} {owner}'s 0600 file readable by {new_file(d, owner, 0o600)}")
    if not (dirs[d]["mode"] & 0o2000): bad.append(f"{d} not setgid")
    if dirs[d]["mode"] & 0o007: bad.append(f"{d} open to others")
if not dirs["/srv/agent-web/requests"]["mode"] & 0o1000: bad.append("requests/ not sticky")
# a dir holding another root-owned dir must be sticky where anyone but root may write it, or that
# writer could rename the inner dir away and put a link in its place
for d in dirs:
    parent = d.rsplit("/", 1)[0]
    if parent in dirs and any("w" in (can(u, parent) or set()) for u in users) and not dirs[parent]["mode"] & 0o1000:
        bad.append(f"{parent} holds {d} but isn't sticky")
# What the boxes mount: each user's own dirs (no group, no ACL: a box reaches only what its user
# owns), each in a dir that is the user's too and closed to everyone else, which no box mounts:
# a box that chmods the dir it has open opens it to nobody. No a line names them.
B = "/srv/agent-web/box"
want_box = {B: (0o755, "root", "root")}
for u, (uid, _) in (("agent", users["agent"]), ("agent-web", users["agent-web"]), ("agent-guard", users["agent-guard"])):
    want_box[f"{B}/{u}"] = (0o700, uid, uid)
    for d in (("requests", "answers") if u == "agent" else ("in", "out")):
        want_box[f"{B}/{u}/{d}"] = (0o700, uid, uid)
if box != want_box: bad.append(f"box dirs: {box}, want {want_box}")
for line in open(sys.argv[1]):
    f = line.split()
    if f and f[0] == "a" and (f[1] + "/").startswith(B + "/"): bad.append(f"an ACL on {f[1]}")
print("\n".join(bad)); sys.exit(1 if bad else 0)
PY
}

@test "agent update installs for agent, then each provisioned one of agent-web and agent-guard, in its own manager" {
    update_stubs
    printf 'agent:x:1100:1100::/home/agent:/bin/bash\nagent-web:x:1101:1101::/home/agent-web:/bin/bash\n' > "$PASSWD"
    HOME="$H" run "$O" update
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"agent has it"*"agent-web has it"*"agent-guard: not provisioned, skipped"* ]]
    grep -q "^machinectl shell -q agent@ $T/nd/sh -c .*install-bundle.sh" "$LOG"
    grep -q "^machinectl shell -q agent-web@ $T/nd/sh -c .*install-bundle.sh" "$LOG"
    if grep -q "agent-guard@" "$LOG"; then echo "should not match (line 755)"; return 1; fi
    grep -qx "bundle.sh --clean $T/inbox/airlock" "$LOG"
}

@test "agent update: a failure for one user keeps the bundle and says whose; the others still install" {
    update_stubs
    printf 'agent-web:x:1101:1101::/home/agent-web:/bin/bash\nagent-guard:x:1102:1102::/home/agent-guard:/bin/bash\n' > "$PASSWD"
    # install-bundle.sh fails only in agent-web's manager (the stub's machinectl passes the user
    # on in its environment: the users install at the same time, so no shared file)
    sed -i 's/^case "${INSTALL:-ok}" in/[ "$STUB_AS" = agent-web@ ] \&\& exit 4\ncase "${INSTALL:-ok}" in/' "$T/inbox/airlock/install-bundle.sh"
    sed -i 's|^echo "machinectl \$\*" >> "\$LOG"$|echo "machinectl $*" >> "$LOG"; export STUB_AS="$3"|' "$T/bin/machinectl"
    HOME="$H" run "$O" update
    [ "$status" -ne 0 ]
    [[ "$output" == *"agent has it"*"agent-guard has it"*"the install failed for agent-web"*"bundle stays"* ]] || { echo "$output"; return 1; }
    if grep -q -- "--clean" "$LOG"; then echo "should not match (line 769)"; return 1; fi
}

# The stub install for the side-by-side tests: each user's lines with pauses between, start and
# end marks in a shared log (the user from the stub machinectl's environment).
side_by_side_stubs() {
    update_stubs
    printf 'agent-web:x:1101:1101::/home/agent-web:/bin/bash\nagent-guard:x:1102:1102::/home/agent-guard:/bin/bash\n' > "$PASSWD"
    sed -i 's|^echo "machinectl \$\*" >> "\$LOG"$|echo "machinectl $*" >> "$LOG"; export STUB_AS="$3"|' "$T/bin/machinectl"
    export MARKS="$T/marks"; : > "$MARKS"
    cat > "$T/inbox/airlock/install-bundle.sh" <<'S'
u=${STUB_AS%@}
echo "start $u" >> "$MARKS"
for n in 1 2 3; do echo "$u line $n"; sleep "${PAUSE:-0.3}"; done
echo "end $u" >> "$MARKS"
S
}

@test "agent update: the users install side by side, and each one's output comes whole, in the usual order" {
    side_by_side_stubs
    HOME="$H" run "$O" update
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # every install started before the first one ended
    [ "$(head -n 3 "$MARKS" | grep -c '^start ')" = 3 ] || { cat "$MARKS"; return 1; }
    # each user's lines together under its own heading, agent first
    exp=""; for u in agent agent-web agent-guard; do exp+="==> $u"$'\n'"$u line 1"$'\n'"$u line 2"$'\n'"$u line 3"$'\n\n'"$u has it"$'\n'; done
    [[ "$output" == *"$exp"* ]] || { echo "$output"; return 1; }
}

@test "agent update: an interrupt stops every user's install, and the held output goes" {
    side_by_side_stubs
    mkdir -p "$T/optmp"
    PAUSE=2 TMPDIR="$T/optmp" HOME="$H" "$O" update > "$T/out" 2>&1 &
    op=$!
    for _ in $(seq 50); do [ "$(grep -c '^start ' "$MARKS")" = 3 ] && break; sleep 0.1; done
    [ "$(grep -c '^start ' "$MARKS")" = 3 ] || { cat "$T/out"; return 1; }
    # TERM, not INT: a background job of this non-interactive shell starts with INT ignored, which
    # bash can't trap (a Ctrl-C reaches the operator in the foreground, with the same handler)
    kill -TERM "$op"
    rc=0; wait "$op" || rc=$?
    [ "$rc" = 130 ] || { echo "exit $rc"; cat "$T/out"; return 1; }
    sleep 3   # longer than an install's next pause: a survivor would mark its end
    ! grep -q '^end ' "$MARKS" || { cat "$MARKS"; return 1; }
    ! pgrep -f "$T/inbox/airlock/install-bundle.sh" >/dev/null || { echo "an install still runs"; return 1; }
    # the held output is gone, and the bundle stays (no --clean after an interrupt)
    [ -z "$(ls -A "$T/optmp")" ] || { ls -la "$T/optmp"; return 1; }
    ! grep -q -- "--clean" "$LOG" || false
}

@test "agent update at a terminal: an install that touches the terminal doesn't stop (and hang) the update" {
    command -v script >/dev/null || skip "script (util-linux) is not installed"
    side_by_side_stubs
    # machinectl switches a terminal stdin to raw mode: the stub does the same when it has one
    sed -i 's|^echo "machinectl \$\*" >> "\$LOG"; export STUB_AS="\$3"$|&; if [ -t 0 ]; then stty -echo; stty echo; fi|' "$T/bin/machinectl"
    grep -q 'stty -echo' "$T/bin/machinectl"
    rc=0; PAUSE=0.1 HOME="$H" timeout 30 script -qec "$O update" /dev/null > "$T/out" 2>&1 || rc=$?
    [ "$rc" = 0 ] || { echo "exit $rc"; cat "$T/out"; return 1; }
    grep -q "agent-guard has it" "$T/out"
}

@test "agent-web's and agent-guard's managers: the same sandbox as agent's, their own root-owned airlock config" {
    for u in agent-web:1101 agent-guard:1102; do
        n=${u#*:} u=${u%:*}
        d="$RENDER/etc/systemd/system/user@$n.service.d/10-airlock-agents.conf"
        grep -qx 'PrivateNetwork=yes' "$d"
        grep -qx 'PrivateTmp=yes' "$d"
        grep -qx 'PrivateIPC=yes' "$d"
        grep -qx "RequiresMountsFor=/home/$u" "$d"
        grep -qE '^TemporaryFileSystem=/dev/shm:mode=1777,nosuid,nodev /dev/mqueue:mode=1777,nosuid,nodev$' "$d"
        grep -qx "Environment=AIRLOCK_CONFIG=/etc/claude-airlock/agents/$u.conf" "$d"
        grep -qx 'ProtectProc=invisible' "$d"
        grep -qx 'Environment=CONTAINERS_CONF_OVERRIDE=/usr/local/share/airlock-agents/containers.conf' "$d"
        grep -qx 'ProtectHome=tmpfs' "$d"
        grep -qx "BindPaths=/home/$u /run/user/$n" "$d"
        grep -qx 'ProtectSystem=strict' "$d"
        grep -qx 'TemporaryFileSystem=/run:mode=0755,nosuid,nodev' "$d"
        # writes only to its home, runtime dir and its own queue dirs (the ones the queue model gives it)
        rw="$(sed -n 's/^ReadWritePaths=//p' "$d" | tr ' ' '\n' | sed 's/^-//' | sort | tr '\n' ' ')"
        case $u in
            agent-web)   want="/home/agent-web /run/user/1101 /srv/agent-web/box/agent-web /srv/agent-web/held /srv/agent-web/log/agent-web /srv/agent-web/reports " ;;
            agent-guard) want="/home/agent-guard /run/user/1102 /srv/agent-web/answers /srv/agent-web/box/agent-guard /srv/agent-web/log/agent-guard /srv/agent-web/quarantine " ;;
        esac
        [ "$rw" = "$want" ] || { echo "$u writes: $rw"; return 1; }
        grep -qx 'ProtectControlGroups=private' "$d"
        grep -qE '^MemoryMax=[0-9]+[MG]$' "$RENDER/etc/systemd/system/user-$n.slice.d/10-airlock-agents.conf"
        grep -qE '^CPUQuota=[0-9]+%$' "$RENDER/etc/systemd/system/user-$n.slice.d/10-airlock-agents.conf"
        c="$UC/$u.conf"
        grep -qx 'AIRLOCK_EGRESS_MODE=proxy' "$c"
        grep -qx 'AIRLOCK_PERSIST_LOGIN=1' "$c"
        # no pastes, no repos, no git identity
        if grep -qE '^AIRLOCK_(PASTE_DIR|SHARE_BASE|GIT_[A-Z_]+)=' "$c"; then echo "should not match (line 801)"; return 1; fi
    done
    grep -qx 'AIRLOCK_EGRESS_PROXY=/run/airlock-envoy/agent-web/agent-web-web.sock' "$UC/agent-web.conf"
    grep -qx 'AIRLOCK_EGRESS_PROXY=/run/airlock-envoy/agent-guard/agent-guard-anthropic.sock' "$UC/agent-guard.conf"
    grep -qx 'AIRLOCK_IMAGE=claude-airlock:base' "$UC/agent-guard.conf"   # the reader runs no tools
    grep -qx 'AIRLOCK_IMAGE=claude-airlock:base' "$UC/agent-web.conf"     # research needs no toolchain
    grep -qx 'AIRLOCK_BOX_CLAUDE_MD=none' "$UC/agent-guard.conf"          # cold starts: the system prompt is all
    grep -qx 'AIRLOCK_BOX_CLAUDE_MD=none' "$UC/agent-web.conf"
    if grep -q '^AIRLOCK_BOX_CLAUDE_MD=' "$UC/agent.conf"; then echo "the agent's boxes keep the toolkit's notes"; return 1; fi
}

@test "home mount units: the escaped name is the mount point, the image is provision's, before the user manager" {
    for u in agent-web:1101 agent-guard:1102; do
        n=${u#*:} u=${u%:*}
        m="$RENDER/etc/systemd/system/home-${u/-/\\x2d}.mount"
        [ -f "$m" ] || { echo "no $m"; return 1; }
        grep -qx "Where=/home/$u" "$m"
        grep -qx "What=/var/lib/$u/home.img" "$m"
        grep -qx "ConditionPathExists=/var/lib/$u/home.img" "$m"
        grep -qx "Before=user@$n.service" "$m"
        grep -qx 'Options=loop,nodev,nosuid' "$m"
        grep -qx 'Type=xfs' "$m"
    done
    # the unit names apply enables are those files
    run "$P"
    [[ "$output" == *'would: enable and start home-agent\x2dweb.mount'* ]] || { echo "$output"; return 1; }
    [[ "$output" == *'would: enable and start home-agent\x2dguard.mount'* ]]
}

@test "nftables drops each user's uid and subuid range in the host's namespace, the ranges provision gives them" {
    f="$RENDER/etc/airlock-agents.nft"
    for spec in agent:1100 agent-web:1101 agent-guard:1102; do
        u=${spec%:*} n=${spec#*:}
        start="$(awk -v u="$u" '$2 == u { for (i = 3; i < NF; i++) if ($i == "subuid") print $(i + 1) }' "$E/agents.conf")"
        set="{ $n, $start-$((start + 65535)) }"
        grep -qF "meta skuid $set counter drop" "$f" || { echo "no drop for $u: $set"; return 1; }
        grep -qF "meta skuid $set limit rate" "$f"
    done
    grep -qF 'log prefix "airlock-agents-agent-web-drop: "' "$f"
    grep -qF 'log prefix "airlock-agents-agent-guard-drop: "' "$f"
    # its own table, which its unit loads with nftables and again whenever nftables reloads
    grep -qx 'table inet airlock-agents {' "$f"
    u="$RENDER/etc/systemd/system/airlock-agents-nft.service"
    grep -qx 'PartOf=nftables.service' "$u"; grep -qx 'ExecStart=/usr/sbin/nft -f /etc/airlock-agents.nft' "$u"
}

@test "polkit: alice may open a host shell as agent, agent-web or agent-guard, nobody else and never anyone but alice" {
    command -v node >/dev/null || skip "node not installed: NOT TESTED here (run on the host)"
    node -e '
        const fs = require("fs"); let rule;
        const polkit = { addRule: f => { rule = f }, Result: { YES: "yes" } };
        eval(fs.readFileSync(process.argv[1], "utf8"));
        const a = (id, user) => ({ id, lookup: k => (k === "user" ? user : undefined) });
        const s = (user, local = true, active = true) => ({ user, local, active });
        const want = (r, exp, what) => { if (r !== exp) { console.error("wrong for " + what + ": " + r); process.exit(1) } };
        const hs = "org.freedesktop.machine1.host-shell";
        for (const u of ["agent", "agent-web", "agent-guard"]) want(rule(a(hs, u), s("alice")), "yes", u);
        for (const u of ["root", "alice", "agent-webx", "agent-", "", undefined, "nobody"]) want(rule(a(hs, u), s("alice")), undefined, String(u));
        want(rule(a(hs, "agent-web"), s("mallory")), undefined, "mallory");
        want(rule(a(hs, "agent-web"), s("alice", false)), undefined, "remote alice");
        want(rule(a(hs, "agent-web"), s("alice", true, false)), undefined, "inactive alice");
        want(rule(a("org.freedesktop.machine1.shell", "agent-web"), s("alice")), undefined, "other action");
    ' "$RENDER/etc/polkit-1/rules.d/50-airlock-agents.rules"
}

@test "agent-web.conf: owners root (but each user's own dirs under box/), records aged out after 30 days, ids by number except alice" {
    f="$RENDER/etc/tmpfiles.d/airlock-agents-queue.conf"
    awk '$1 == "d" && $4 != "root" && $2 !~ "^/srv/agent-web/box/[a-z-]+(/[a-z]+)?$" { print "owner not root: " $0; bad = 1 } END { exit bad }' "$f"
    awk '$1 == "d" && $2 != "/srv/agent-web" && $2 != "/srv/agent-web/log" && $2 != "/srv/agent-web/lib" && $2 !~ "^/srv/agent-web/box" && $6 != "30d" { print "no 30d: " $0; bad = 1 } END { exit bad }' "$f"
    # the box dirs hold nothing of their own to age: copies and one step's files
    awk '$1 == "d" && $2 ~ "^/srv/agent-web/box" && $6 != "-" { print "aged: " $0; bad = 1 } END { exit bad }' "$f"
    if grep -E '^[da] ' "$f" | grep -qE '(^| |,|:)(agent|agent-web|agent-guard)(:| )'; then echo "should not match (line 861)"; return 1; fi
}

@test "the inbox: agent-web and agent-guard read airlock/ and new bundle files there, never write; pastes/ has no ACL" {
    f="$RENDER/etc/tmpfiles.d/airlock-agents-inbox.conf"
    [ "$(grep -c '^a ' "$f")" = 1 ]
    acl="$(awk '$1 == "a" && $2 == "/srv/agent-inbox/airlock" { print $7 }' "$f")"
    [ "$(printf '%s\n' "${acl//,/$'\n'}" | sort | tr '\n' ' ')" = "d:u:1101:r-- d:u:1102:r-- u:1101:r-x u:1102:r-x " ] || { echo "$acl"; return 1; }
    if grep -E '^a ' "$f" | grep -q pastes; then echo "should not match (line 869)"; return 1; fi
}

@test "every refusal comes before any change: a subgid overlap for agent-guard changes nothing for anyone" {
    echo "other:1300100:10" >> "$R/etc/subgid"
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"/etc/subgid already uses part of 1300000"* ]]
    [ ! -s "$LOG" ] || { cat "$LOG"; return 1; }
    if grep -q agent "$R/etc/subuid"; then echo "should not match (line 877)"; return 1; fi
    [ "$(/usr/bin/stat -c %a "$R/home/alice")" = 755 ]
    [ ! -e "$R/var/lib/agent/home.img" ]
    # and a ceiling the disk can't back, counted over all three images
    printf 'alice:100000:65536\n' > "$R/etc/subgid"
    site_file 1G 1G 900000T
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"less than the ceilings 1G (agent) + 1G (agent-web) + 900000T (agent-guard)"* ]]
    [ ! -s "$LOG" ]
    [ "$(/usr/bin/stat -c %a "$R/home/alice")" = 755 ]
    # df that fails is no answer: refused, not taken as room
    printf '#!/bin/sh\nexit 1\n' > "$T/bin/df"; chmod +x "$T/bin/df"
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"can't tell how much is free"* ]]; [ ! -s "$LOG" ]
}

@test "the managers' drop-ins carry exactly these directives (nothing weakened, nothing added)" {
    d="$RENDER/etc/systemd/system"
    got() { grep -v '^#' "$1" | grep -v '^$'; }
    want1100='[Unit]
RequiresMountsFor=/home/agent
[Service]
PrivateNetwork=yes
PrivateTmp=yes
PrivateIPC=yes
TemporaryFileSystem=/dev/shm:mode=1777,nosuid,nodev /dev/mqueue:mode=1777,nosuid,nodev
TemporaryFileSystem=/run:mode=0755,nosuid,nodev
BindReadOnlyPaths=/run/systemd/notify -/run/systemd/journal/socket -/run/systemd/journal/stdout -/run/systemd/journal/dev-log -/run/systemd/system -/run/airlock-envoy
ProtectProc=invisible
Environment=CONTAINERS_CONF_OVERRIDE=/usr/local/share/airlock-agents/containers.conf
ProtectHome=tmpfs
BindPaths=/home/agent /run/user/1100
ProtectSystem=strict
ReadWritePaths=/home/agent /run/user/1100 -/srv/agent-inbox/box/pastes -/srv/agent-web/requests -/srv/agent-web/box/agent
InaccessiblePaths=-/var/lib/sss/pipes
TemporaryFileSystem=/mnt:ro
InaccessiblePaths=-/dev/dxg -/dev/vsock
DevicePolicy=closed
DeviceAllow=/dev/net/tun rw
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
SystemCallArchitectures=native
SystemCallFilter=~io_uring_setup:ENOSYS io_uring_enter:ENOSYS io_uring_register:ENOSYS
ProtectControlGroups=private
Environment=AIRLOCK_CONFIG=/etc/claude-airlock/agents/agent.conf'
    [ "$(got "$d/user@1100.service.d/10-airlock-agents.conf")" = "$want1100" ] || { diff <(echo "$want1100") <(got "$d/user@1100.service.d/10-airlock-agents.conf"); return 1; }
    for spec in agent-web:1101:"-/srv/agent-web/held -/srv/agent-web/reports -/srv/agent-web/log/agent-web -/srv/agent-web/box/agent-web":"-/sys/fs/cgroup/user.slice/user-1000.slice -/sys/fs/cgroup/user.slice/user-1100.slice -/sys/fs/cgroup/user.slice/user-1102.slice -/sys/fs/cgroup/system.slice":"user-1100.slice user-1102.slice" \
                agent-guard:1102:"-/srv/agent-web/answers -/srv/agent-web/quarantine -/srv/agent-web/log/agent-guard -/srv/agent-web/box/agent-guard":"-/sys/fs/cgroup/user.slice/user-1000.slice -/sys/fs/cgroup/user.slice/user-1100.slice -/sys/fs/cgroup/user.slice/user-1101.slice -/sys/fs/cgroup/system.slice":"user-1100.slice user-1101.slice"; do
        IFS=: read -r u n rw cg af <<<"$spec"
        want="[Unit]
RequiresMountsFor=/home/$u
[Service]
PrivateNetwork=yes
PrivateTmp=yes
PrivateIPC=yes
TemporaryFileSystem=/dev/shm:mode=1777,nosuid,nodev /dev/mqueue:mode=1777,nosuid,nodev
TemporaryFileSystem=/run:mode=0755,nosuid,nodev
BindReadOnlyPaths=/run/systemd/notify -/run/systemd/journal/socket -/run/systemd/journal/stdout -/run/systemd/journal/dev-log -/run/systemd/system -/run/airlock-envoy
ProtectProc=invisible
Environment=CONTAINERS_CONF_OVERRIDE=/usr/local/share/airlock-agents/containers.conf
ProtectHome=tmpfs
BindPaths=/home/$u /run/user/$n
ProtectSystem=strict
ReadWritePaths=/home/$u /run/user/$n $rw
InaccessiblePaths=-/var/lib/sss/pipes
TemporaryFileSystem=/mnt:ro
InaccessiblePaths=-/dev/dxg -/dev/vsock
DevicePolicy=closed
DeviceAllow=/dev/net/tun rw
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
SystemCallArchitectures=native
SystemCallFilter=~io_uring_setup:ENOSYS io_uring_enter:ENOSYS io_uring_register:ENOSYS
ProtectControlGroups=private
Environment=AIRLOCK_CONFIG=/etc/claude-airlock/agents/$u.conf"
        f="$d/user@$n.service.d/10-airlock-agents.conf"
        [ "$(got "$f")" = "$want" ] || { diff <(echo "$want") <(got "$f"); return 1; }
    done
}

@test "before systemd 258 the managers hide cgroups by path: the others', the operator's, the system's, the VMs'" {
    # 257 too: its ProtectControlGroups=private roots the namespace at user@.service's init.scope
    AIRLOCK_AGENTS_SYSTEMD_VERSION=257 PATH="$T/bin:$PATH" "$REPO/agents/airlock-agents-apply" --render "$T/r257" >/dev/null
    d="$T/r257/etc/systemd/system/user@1100.service.d/10-airlock-agents.conf"
    run grep -c '^ProtectControlGroups=' "$d"; [ "$output" = 0 ]
    # the slices exist before the manager starts (the operator's too), so the paths are found
    grep -qx 'Wants=user-1101.slice user-1102.slice user-1000.slice' "$d"
    grep -qx 'After=user-1101.slice user-1102.slice user-1000.slice' "$d"
    grep -qx 'InaccessiblePaths=-/sys/fs/cgroup/user.slice/user-1000.slice -/sys/fs/cgroup/user.slice/user-1101.slice -/sys/fs/cgroup/user.slice/user-1102.slice -/sys/fs/cgroup/system.slice -/sys/fs/cgroup/machine.slice' "$d"
    grep -qx 'DevicePolicy=closed' "$d"
}

@test "the agents' podman runs crun (root's config, loaded last); provision wants crun installed" {
    c="$REPO/agents/share/containers.conf"
    [ "$(grep -v '^#' "$c" | grep -v '^$')" = $'[engine]\nruntime = "crun"' ]
    rm "$T/bin/crun"
    export AGENTS_CRUN=crun-not-on-this-path    # a host's own crun (a CI runner's) must not count
    run "$P"
    [ "$status" -eq 1 ]; [[ "$output" == *"paused, nothing changed"*"crun is not installed"* ]] || { echo "$output"; return 1; }
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"crun is not installed"* ]]
    [ ! -s "$LOG" ]                                                # refused before any change
}

# ---- R1: the the host-side processes run from execute-only copies ----------------------------

@test "agent runs every the host-side step from the execute-only copies, never a readable original" {
    op_stubs
    run "$O" new k8s; run "$O" stop k8s.main; run "$O" attach k8s.main
    [ -s "$LOG" ]
    if grep -E '^machinectl ' "$LOG" | grep -qE ' (/bin/sh|/usr/bin/systemd-run|/usr/bin/systemctl) '; then
        echo "a readable original in: $(grep -E '^machinectl ' "$LOG" | head -3)"; return 1
    fi
    grep -q "^machinectl shell -q -E SYSTEMD_PAGER=cat -E SYSTEMD_COLORS=0 agent@ $T/nd/sh -c " "$LOG"
    grep -q '"$nd/systemctl" --user --no-pager' "$LOG"
}

@test "agent refuses to run without the copies (no silent fallback to the readable originals)" {
    op_stubs
    rm "$T/nd/systemd-run" "$STATS/$(printf '%s' "$T/nd/systemd-run" | tr / _)"
    : > "$LOG"
    run "$O" stop k8s.main
    [ "$status" -ne 0 ]; [[ "$output" == *"systemd-run missing or not root's 0711: sudo airlock-agents-apply --confirm"* ]]
    if grep -q '^machinectl' "$LOG"; then echo "ran anyway"; return 1; fi
    # there but readable (0755), or not root's: refused too
    ln -sf "$T/bin/systemd-run" "$T/nd/systemd-run"
    echo 0:0:711 > "$STATS/$(printf '%s' "$T/nd/systemd-run" | tr / _)"
    for bad in 0:0:755 1000:1000:711 0:1000:711; do
        echo "$bad" > "$STATS/$(printf '%s' "$T/nd/sh" | tr / _)"
        : > "$LOG"; run "$O" stop k8s.main
        [ "$status" -ne 0 ] || { echo "accepted $bad"; return 1; }
        if grep -q '^machinectl' "$LOG"; then echo "ran with $bad"; return 1; fi
    done
}

@test "nodump-refresh: 0711 copies of bash (as sh), systemd-run, systemctl; same bytes; renamed in" {
    src="$T/src"; nd="$T/ndr"; mkdir -p "$src"
    for b in bash systemd-run systemctl install; do printf '#!/bin/sh\necho %s\n' "$b" > "$src/$b"; chmod 755 "$src/$b"; done
    AGENTS_NODUMP_DIR="$nd" AGENTS_NODUMP_SRC="$src" run "$REPO/agents/lib/nodump-refresh"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    for pair in sh:bash systemd-run:systemd-run systemctl:systemctl install:install; do
        [ "$(/usr/bin/stat -c %a "$nd/${pair%%:*}")" = 711 ]
        cmp -s "$src/${pair#*:}" "$nd/${pair%%:*}"
    done
    [ -z "$(find "$nd" -name '.*.new')" ]
    # a failed refresh leaves the old set whole: none renamed in, no .new left behind
    for b in bash systemd-run install; do printf '#!/bin/sh\necho new %s\n' "$b" > "$src/$b"; done
    rm "$src/systemctl"
    AGENTS_NODUMP_DIR="$nd" AGENTS_NODUMP_SRC="$src" run "$REPO/agents/lib/nodump-refresh"
    [ "$status" -ne 0 ]; [[ "$output" == *"no $src/systemctl"* ]]
    if grep -q 'new' "$nd/sh" "$nd/systemd-run" "$nd/install"; then echo "a copy changed on a failed refresh"; return 1; fi
    [ -z "$(find "$nd" -name '.*.new')" ]
}

@test "the pacman hook refreshes the copies after bash or systemd change; provision checks them" {
    h="$REPO/agents/hooks/airlock-agents-nodump.hook"
    grep -qx 'Target = bash' "$h"; grep -qx 'Target = systemd' "$h"; grep -qx 'Target = coreutils' "$h"
    grep -qx 'When = PostTransaction' "$h"; grep -qx 'Exec = /usr/local/lib/airlock-agents/nodump-refresh' "$h"
    [ -x "$REPO/agents/lib/nodump-refresh" ]
    run "$P"
    [[ "$output" == *"would: /usr/local/lib/airlock-agents/bin: execute-only copies of sh, systemd-run, systemctl, install (nodump-refresh)"* ]]
    # current copies (root's, 0711, the same bytes): ok
    mkdir -p "$R/usr/bin" "$R/usr/local/lib/airlock-agents/bin"
    for pair in sh:bash systemd-run:systemd-run systemctl:systemctl install:install; do
        echo "${pair#*:}" > "$R/usr/bin/${pair#*:}"; cp "$R/usr/bin/${pair#*:}" "$R/usr/local/lib/airlock-agents/bin/${pair%%:*}"
        echo 0:0:711 > "$STATS/$(printf '%s' "$R/usr/local/lib/airlock-agents/bin/${pair%%:*}" | tr / _)"
    done
    run "$P"
    [[ "$output" == *"ok   /usr/local/lib/airlock-agents/bin: execute-only copies of sh, systemd-run, systemctl, install, current"* ]] || { echo "$output"; return 1; }
    # right bytes but readable, or not root's: drift (a readable copy would reopen R1)
    for bad in 0:0:755 1000:0:711 0:1000:711; do
        echo "$bad" > "$STATS/$(printf '%s' "$R/usr/local/lib/airlock-agents/bin/systemctl" | tr / _)"
        run "$P" --check
        [ "$status" -eq 1 ] && [[ "$output" == *"would: /usr/local/lib/airlock-agents/bin: execute-only copies"* ]] || { echo "accepted $bad"; return 1; }
    done
    echo 0:0:711 > "$STATS/$(printf '%s' "$R/usr/local/lib/airlock-agents/bin/systemctl" | tr / _)"
    echo stale > "$R/usr/local/lib/airlock-agents/bin/install"                  # a coreutils upgrade the hook missed
    run "$P" --check
    [ "$status" -eq 1 ] || { echo "a stale install copy accepted"; return 1; }
    cp "$R/usr/bin/install" "$R/usr/local/lib/airlock-agents/bin/install"
    echo stale > "$R/usr/local/lib/airlock-agents/bin/systemd-run"              # an upgrade the hook missed
    run "$P" --check
    [ "$status" -eq 1 ]; [[ "$output" == *"would: /usr/local/lib/airlock-agents/bin: execute-only copies"* ]]
}

@test "each agent's boxes get root's managed settings: no inbound messages, artifacts or cloud triggers; agent and agent-guard no web tools; agent-web and agent-guard no subagents, messages, agent lists, Bash, login files; none Remote Control" {
    for u in agent agent-web agent-guard; do
        f="$REPO/agents/share/managed-settings-${u#agent-}.json"
        grep -qx "AIRLOCK_MANAGED_SETTINGS=/usr/local/share/airlock-agents/managed-settings-${u#agent-}.json" "$UC/$u.conf"
        [ "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("crossSessionInbound"))' "$f")" = refuse ]
        deny="$(python3 -c 'import json,sys; print(" ".join(sorted(json.load(open(sys.argv[1]))["permissions"]["deny"])))' "$f")"
        rc="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("disableRemoteControl", False))' "$f")"
        # every account: no messages in from other sessions, no artifacts (any of the artifact
        # tools, either side of a channel), no cloud triggers; agent keeps SendMessage and ListAgents
        # for its own subagents (other sessions refuse what it sends); agent-web and agent-guard also
        # no messages or agent lists, no subagents (remote ones are account state) and no
        # scheduled tasks, no Bash and no reading or editing ~/.claude (the account's login lives
        # there, and these boxes read the web); agent and agent-guard also no WebSearch or WebFetch
        # (server-side search reaches the web past the proxy, and WebFetch's domain check sends a
        # name the agent chose to the vendor): only agent-web does web research
        agent="Artifact ArtifactCheck ArtifactComments ArtifactData RemoteTrigger WebFetch WebSearch"
        web="Agent Artifact ArtifactCheck ArtifactComments ArtifactData Bash CronCreate Edit(~/.claude/**) ListAgents Read(~/.claude/**) RemoteTrigger SendMessage"
        guard="Agent Artifact ArtifactCheck ArtifactComments ArtifactData Bash CronCreate Edit(~/.claude/**) ListAgents Read(~/.claude/**) RemoteTrigger SendMessage WebFetch WebSearch"
        case $u in
            agent)       [ "$deny" = "$agent" ] && [ "$rc" = True ] ;;
            agent-web)   [ "$deny" = "$web" ] && [ "$rc" = True ] ;;
            agent-guard) [ "$deny" = "$guard" ] && [ "$rc" = True ] ;;
        esac || { echo "$u: deny='$deny' disableRemoteControl=$rc"; return 1; }
    done
    # auto mode's checker: Claude Code's own entries first, and what persists named as such
    jq -e '.autoMode.environment | .[0] == "$defaults" and any(.[]; contains("~/.claude") and contains("persist"))' "$REPO/agents/share/managed-settings-agent.json"
}

@test "agent's boxes mount its own dirs under the queue's box/, never the queue: requests/ read-write, answers/ and lib/ read-only; agent-web and agent-guard get theirs per run" {
    grep -qx 'AIRLOCK_EXTRA_MOUNTS="/srv/agent-web/box/agent/requests:rw /srv/agent-web/box/agent/answers:ro /srv/agent-web/lib:ro"' "$UC/agent.conf"
    for u in agent-web agent-guard; do
        if grep -q '^AIRLOCK_EXTRA_MOUNTS=' "$UC/$u.conf"; then echo "$u mounts the queue for every box"; return 1; fi
    done
}

# ---- agent web ------------------------------------------------------------------------------


@test "agent web ask: a request as alice that the worker's check accepts" {
    op_stubs; web_queue
    run "$O" web ask "What is SCRAM-SHA-256?"
    [ "$status" -eq 0 ]; id="$output"
    [[ "$id" =~ ^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{6}$ ]]
    python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["asked_by"] == "alice" and r["question"] == "What is SCRAM-SHA-256?"' "$Q/requests/$id.json"
}

@test "agent web ls: each id's state from what alice can see, the question cleaned of escapes" {
    op_stubs; web_queue
    req 20261021T120001Z-aaaaa1 'answered one';   : > "$Q/answers/20261021T120001Z-aaaaa1.md"
    req 20261021T120002Z-aaaaa2 'held one';       : > "$Q/held/20261021T120002Z-aaaaa2.json"
    req 20261021T120003Z-aaaaa3 'quarantined';    mkdir "$Q/quarantine/20261021T120003Z-aaaaa3"
    req 20261021T120004Z-aaaaa4 'rejected one';   : > "$Q/held/20261021T120004Z-aaaaa4.json"; : > "$Q/decisions/20261021T120004Z-aaaaa4.reject"
    req 20261021T120005Z-aaaaa5 'gave up';        echo '{"ts":"x","user":"agent-web","id":"20261021T120005Z-aaaaa5","stage":"check","result":"failed, gave up","exit":2}' >> "$Q/log/agent-web/stages.jsonl"
    req 20261021T120006Z-aaaaa6 'red \u001b[31mtext\u001b[0m'
    req 20261021T120007Z-aaaaa7 'released'; mkdir "$Q/quarantine/20261021T120007Z-aaaaa7"; : > "$Q/answers/20261021T120007Z-aaaaa7.md"
    req 20261021T120008Z-aaaaa8 'real\n20261021T120009Z-ffffff  answered  forged row'
    printf '{}' > "$Q/requests/not-an-id.json"
    run "$O" web ls --all
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    for want in "aaaaa1  answered" "aaaaa2  held" "aaaaa3  quarantined" "aaaaa4  rejected" "aaaaa5  failed (check: failed, gave up)" "aaaaa6  queued" "aaaaa7  released by alice"; do
        [[ "$output" == *"$want"* ]] || { echo "no '$want' in: $output"; return 1; }
    done
    { [[ "$output" == *"red text"* ]] && [[ "$output" != *$'\e'* ]]; } || return 1
    [[ "$output" != *not-an-id* ]]
    [ "$(grep -c '^20261021T120009Z-ffffff' <<< "$output")" = 0 ] || { echo "a question forged a row: $output"; return 1; }
}

nowid() {  # nowid <when, as date -d takes it> <6 hex>: an id from that time
    printf '%sZ-%s' "$(date -u -d "$1" +%Y%m%dT%H%M%S)" "$2"
}
aged() {  # aged <id> <when>: every file of the id dated then (the operator command reads mtime here)
    local f
    for f in "$Q/requests/$1.json" "$Q/held/$1.json" "$Q/quarantine/$1" "$Q/answers/$1.md"; do
        [ ! -e "$f" ] || touch -h -d "$2" "$f"
    done
}
web_mix() {  # a queue with one of each: recent and old, done, waiting and in flight
    export AGENTS_TEST_WHEN=mtime
    NEW_DONE=$(nowid "1 hour ago" 0000a1); req "$NEW_DONE" 'new answered'; : > "$Q/answers/$NEW_DONE.md"; aged "$NEW_DONE" "1 hour ago"
    NEW_FLY=$(nowid "2 hours ago" 0000a2); req "$NEW_FLY" 'new queued'; aged "$NEW_FLY" "2 hours ago"
    OLD_DONE=$(nowid "10 days ago" 0000b1); req "$OLD_DONE" 'old answered'; : > "$Q/answers/$OLD_DONE.md"; aged "$OLD_DONE" "10 days ago"
    OLD_HELD=$(nowid "10 days ago 1 hour" 0000b2); req "$OLD_HELD" 'old held'; : > "$Q/held/$OLD_HELD.json"; aged "$OLD_HELD" "10 days ago 1 hour"
    OLD_QUAR=$(nowid "9 days ago" 0000b3); req "$OLD_QUAR" 'old quarantined'; mkdir "$Q/quarantine/$OLD_QUAR"; aged "$OLD_QUAR" "9 days ago"
    OLD_FAIL=$(nowid "8 days ago" 0000b4); req "$OLD_FAIL" 'old failed'; aged "$OLD_FAIL" "8 days ago"
    echo '{"ts":"x","user":"agent-web","id":"'"$OLD_FAIL"'","stage":"check","result":"failed, gave up","exit":2}' >> "$Q/log/agent-web/stages.jsonl"
    MID_DONE=$(nowid "3 days ago" 0000c1); req "$MID_DONE" 'mid answered'; : > "$Q/answers/$MID_DONE.md"; aged "$MID_DONE" "3 days ago"
    OLD_FLY=$(nowid "20 days ago" 0000d1); req "$OLD_FLY" 'old researching'; aged "$OLD_FLY" "20 days ago"
    echo '{"ts":"x","user":"agent-web","id":"'"$OLD_FLY"'","stage":"research","result":"running","exit":0}' >> "$Q/log/agent-web/stages.jsonl"
}

@test "agent web ls: the last 24 hours and what waits on you by default, newest first; --waiting, --since, --all" {
    op_stubs; web_queue; web_mix
    run "$O" web ls
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    for i in "$NEW_DONE" "$NEW_FLY" "$OLD_HELD" "$OLD_QUAR" "$OLD_FAIL"; do [[ "$output" == *"$i"* ]] || { echo "no $i: $output"; return 1; }; done
    for i in "$OLD_DONE" "$MID_DONE" "$OLD_FLY"; do [[ "$output" != *"$i"* ]] || { echo "$i shown: $output"; return 1; }; done
    [[ "$output" == *"(5 shown; 3 older: agent web ls --since 7d, --all)"* ]] || { echo "$output"; return 1; }
    [ "$(grep -n "$NEW_DONE" <<< "$output" | cut -d: -f1)" -lt "$(grep -n "$OLD_FAIL" <<< "$output" | cut -d: -f1)" ] || { echo "not newest first: $output"; return 1; }
    run "$O" web ls --waiting
    { [ "$(grep -c '^20' <<< "$output")" = 3 ] && [[ "$output" == *"(3 waiting on you; 5 others"* ]]; } || { echo "$output"; return 1; }
    run "$O" web ls --since 7d
    [[ "$output" == *"$MID_DONE"* && "$output" != *"$OLD_DONE"* ]] || { echo "$output"; return 1; }
    run "$O" web ls --since "$(date -d '4 days ago' +%F)"
    [[ "$output" == *"$MID_DONE"* && "$output" != *"$OLD_DONE"* ]] || { echo "date: $output"; return 1; }
    run "$O" web ls --all
    [ "$(grep -c '^20' <<< "$output")" = 8 ] || { echo "$output"; return 1; }
    run "$O" web ls --since yesterdayish; { [ "$status" -ne 0 ] && [[ "$output" == *"bad time"* ]]; } || { echo "$output"; return 1; }
    run "$O" web ls --bogus; { [ "$status" -ne 0 ] && [[ "$output" == *"usage"* ]]; } || { echo "$output"; return 1; }
}

@test "agent web ls: an entry's time is its files', not the one in its id; an entry whose request is gone still shows" {
    op_stubs; web_queue; export AGENTS_TEST_WHEN=mtime
    OLDNAME=20200101T000000Z-0000e1; req "$OLDNAME" 'named old, asked now'; : > "$Q/answers/$OLDNAME.md"
    run "$O" web ls
    [[ "$output" == *"$OLDNAME"* ]] || { echo "an old-looking id hid a new entry: $output"; return 1; }
    NOREQ=$(nowid "5 days ago" 0000e2); : > "$Q/held/$NOREQ.json"; aged "$NOREQ" "5 days ago"
    run "$O" web ls --waiting
    [[ "$output" == *"$NOREQ  held"* ]] || { echo "$output"; return 1; }
    rm -rf "$Q/requests"/* "$Q/answers"/* "$Q/held"/*
    run "$O" web ls; [[ "$output" == "(no requests)" ]] || { echo "$output"; return 1; }
}

@test "agent web ls: a real queue goes by ctime (a backdated mtime changes nothing), the newest file of an entry counts, --since a date is local midnight" {
    op_stubs; web_queue
    unset AGENTS_TEST_WHEN
    X=$(nowid "now" 0000e5); req "$X" 'backdated'; : > "$Q/answers/$X.md"; aged "$X" "20 days ago"
    run "$O" web ls; [[ "$output" == *"$X"* ]] || { echo "ctime not used: $output"; return 1; }
    export AGENTS_TEST_WHEN=mtime
    # asked 3 days ago, answered now: recent
    Y=$(nowid "3 days ago" 0000e6); req "$Y" 'late answer'; touch -d "3 days ago" "$Q/requests/$Y.json"; : > "$Q/answers/$Y.md"
    run "$O" web ls; [[ "$output" == *"$Y"* ]] || { echo "a late answer filed as old: $output"; return 1; }
    # far east of UTC: local midnight today is well before UTC midnight
    Z=$(nowid "now" 0000e7); req "$Z" 'just after local midnight'
    t="$(TZ=Pacific/Kiritimati date -d 'today 00:30' '+%F %T %z')"; touch -d "$t" "$Q/requests/$Z.json"
    TZ=Pacific/Kiritimati run "$O" web ls --since "$(TZ=Pacific/Kiritimati date +%F)"
    [[ "$output" == *"$Z"* ]] || { echo "since a date is not local midnight: $output"; return 1; }
}

@test "agent web ls: a question no UTF-8 can carry, a link, a flood of requests: every row still listed, questions read safely" {
    op_stubs; web_queue; export AGENTS_TEST_WHEN=mtime
    HELD=$(nowid "2 days ago" 0000f7); req "$HELD" 'old held'; : > "$Q/held/$HELD.json"; aged "$HELD" "2 days ago"
    BAD=$(nowid "1 hour ago" 0000f8); printf '{"question": "bad \\ud800 x"}' > "$Q/requests/$BAD.json"
    run "$O" web ls --all
    { [[ "$output" == *"$BAD"* && "$output" == *"$HELD  held"* ]] && [[ "$output" != *"not complete"* ]]; } || { echo "a lone surrogate hid a row: $output"; return 1; }
    run "$O" web approve; [[ "$output" == *"$HELD"* ]] || { echo "approve candidates: $output"; return 1; }
    # a request that is a link to JSON outside the queue: its question never shown
    echo '{"question": "OUTSIDE SECRET"}' > "$T/outside.json"; LNK=$(nowid "now" 0000f9); ln -s "$T/outside.json" "$Q/requests/$LNK.json"
    run "$O" web ls --all; [[ "$output" != *"OUTSIDE SECRET"* ]] || { echo "followed a link: $output"; return 1; }
    rm -f "$Q/requests/$LNK.json"
    # many requests under a low descriptor limit: every question read (no descriptor per row kept)
    for n in $(seq 1 300); do req "$(nowid "$n minutes ago" "$(printf '%06x' "$n")")" "q$n"; done
    out="$(ulimit -n 64; "$O" web ls --all 2>&1)"
    [[ "$out" == *"  q300"* && "$out" != *"(no request)"* ]] || { echo "${out:0:600}"; return 1; }
}

@test "agent web ls: a reader stopped part way says the list is not complete; a link reads unreadable; no temp file left" {
    op_stubs; web_queue
    req 20261021T120001Z-aaaaa1 first
    # python3 that stops before the end of web_rows' pass (the END line), as a crash would
    mkdir -p "$T/py"; printf '#!/bin/bash\nfor a; do case "$a" in *"END"*) "$(command -v -p python3 || echo /usr/bin/python3)" "$@" | head -n -1; exit 0 ;; esac; done\nexec /usr/bin/python3 "$@"\n' > "$T/py/python3"; chmod +x "$T/py/python3"
    out="$(PATH="$T/py:$PATH" "$O" web ls --all 2>&1)"
    [[ "$out" == *"could not be read whole: this list is not complete"* && "$out" == *"aaaaa1"* ]] || { echo "$out"; return 1; }
    ln -s /nonexistent "$Q/requests/20261021T120002Z-aaaaa2.json"
    run "$O" web ls --all; [[ "$output" == *"aaaaa2  queued"*"(unreadable request)"* ]] || { echo "$output"; return 1; }
    # enough rows that head closes the pipe while the listing still writes
    python3 - "$Q" <<'P'
import sys
for i in range(3000):
    open(sys.argv[1] + "/requests/20261021T13%04dZ-%06x.json" % (i, i), "w").write('{"question": "%s"}' % ("q" * 90))
P
    mkdir -p "$T/tmp"; TMPDIR="$T/tmp" bash -c '"$1" web ls --all | head -n 1 >/dev/null' _ "$O"
    [ -z "$(ls -A "$T/tmp")" ] || { echo "temp left: $(ls -A "$T/tmp")"; return 1; }
}

@test "agent web show: no id shows the newest, named; an id by its last 6 characters (unique over every place an id lives)" {
    op_stubs; web_queue; web_mix
    echo "THE NEWEST ANSWER" > "$Q/answers/$NEW_DONE.md"
    run "$O" web show
    { [ "$status" -eq 0 ] && [[ "$(head -1 <<< "$output")" == "$NEW_DONE  answered"* ]] && [[ "$output" == *"THE NEWEST ANSWER"* ]]; } || { echo "$output"; return 1; }
    run "$O" web show 0000b1; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    req "$(nowid "3 hours ago" 0000a1)" 'same suffix'
    run "$O" web show 0000a1; { [ "$status" -ne 0 ] && [[ "$output" == *"several requests end in 0000a1"* ]]; } || { echo "$output"; return 1; }
    run "$O" web show ffffff; { [ "$status" -ne 0 ] && [[ "$output" == *"no request ends in ffffff"* ]]; } || { echo "$output"; return 1; }
    run "$O" web show '0000*'; { [ "$status" -ne 0 ] && [[ "$output" == *"not an id"* ]]; } || { echo "$output"; return 1; }
    # the agent deletes A's request, keeping its held copy, and names B with A's suffix: refused
    A=$(nowid "1 day ago" abc123); B=$(nowid "2 days ago" abc123)
    req "$A" benign; echo '{"question":"benign"}' > "$Q/held/$A.json"; req "$B" evil; echo '{"question":"evil"}' > "$Q/held/$B.json"
    rm "$Q/requests/$A.json"
    run "$O" web approve abc123
    { [ "$status" -ne 0 ] && [[ "$output" == *"several requests end in abc123"* ]] && [ ! -e "$Q/decisions/$B.approve" ]; } || { echo "$output"; return 1; }
    [ "$(grep -c 'agent:' <<< "$output")" = 1 ] || { echo "two errors: $output"; return 1; }
}

@test "agent web approve|release|retry with no id: exactly the candidates each verb accepts, and a refusal" {
    op_stubs; web_queue; web_mix
    run "$O" web approve
    { [ "$status" -ne 0 ] && [[ "$output" == *"$OLD_HELD"* && "$output" != *"$OLD_QUAR"* && "$output" == *"say which"* ]] && [ ! -e "$Q/decisions/$OLD_HELD.approve" ]; } || { echo "$output"; return 1; }
    run "$O" web reject
    { [ "$status" -ne 0 ] && [[ "$output" == *"$OLD_HELD"* && "$output" != *"$OLD_FAIL"* ]]; } || { echo "$output"; return 1; }
    RF=$(nowid "6 days ago" 0000f1); req "$RF" 'release failed'; mkdir "$Q/quarantine/$RF"; : > "$Q/decisions/$RF.release"; aged "$RF" "6 days ago"
    mkdir -p "$Q/log/agent-guard"; echo '{"ts":"x","user":"agent-guard","id":"'"$RF"'","stage":"release","result":"release failed, gave up","exit":2}' >> "$Q/log/agent-guard/stages.jsonl"
    run "$O" web release
    { [ "$status" -ne 0 ] && [[ "$output" == *"$OLD_QUAR"* && "$output" != *"$RF"* && "$output" != *"$OLD_HELD"* ]]; } || { echo "$output"; return 1; }
    run "$O" web retry
    { [ "$status" -ne 0 ] && [[ "$output" == *"$OLD_FAIL"* && "$output" == *"$RF"* ]]; } || { echo "$output"; return 1; }
    echo '{"question": "q"}' > "$Q/held/$OLD_HELD.json"
    run "$O" web approve 0000b2; { [ "$status" -eq 0 ] && [ -e "$Q/decisions/$OLD_HELD.approve" ]; } || { echo "$output"; return 1; }
    rm -rf "$Q/held"/* "$Q/quarantine"/*
    run "$O" web approve; { [ "$status" -ne 0 ] && [[ "$output" == *"nothing to approve"* ]]; } || { echo "$output"; return 1; }
}

@test "agent ls: a line when web research waits on you, none when nothing does" {
    op_stubs; web_queue; web_mix
    run "$O" ls
    [[ "$output" == *"web: 3 waiting on you (1 held, 1 quarantined, 1 failed): agent web ls --waiting"* ]] || { echo "$output"; return 1; }
    rm -rf "$Q/held"/* "$Q/quarantine"/*; : > "$Q/log/agent-web/stages.jsonl"
    run "$O" ls; [[ "$output" != *"waiting on you"* ]] || { echo "$output"; return 1; }
}

@test "agent attach|stop|restart with no name: the one session running; with several, the list and a refusal" {
    op_stubs
    REMOTE_OUT="agent-session@infra.main.service loaded active running agent session" run "$O" stop
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    octl_call | grep -qx "disable --now agent-session@infra.main.service" || { cat "$LOG"; return 1; }
    REMOTE_OUT=$'agent-session@a.main.service loaded active running x\r\nagent-session@b.main.service loaded active running x' run "$O" attach
    { [ "$status" -ne 0 ] && [[ "$output" == *"several sessions run (a.main b.main)"* ]]; } || { echo "$output"; return 1; }
    REMOTE_OUT="" run "$O" restart
    { [ "$status" -ne 0 ] && [[ "$output" == *"no session is running"* ]]; } || { echo "$output"; return 1; }
}

purge_stubs() {  # sudo runs root's script as the test user; MEANWHILE runs first (a change between listing and root)
    cat > "$T/bin/sudo" <<'S'
#!/bin/bash
[ "$1" = -- ] && shift
echo "sudo $1 $2" >> "$LOG"; echo "SUDO-RAN"
[ -z "${MEANWHILE:-}" ] || bash -c "$MEANWHILE"
exec "$@"
S
    chmod +x "$T/bin/sudo"
}
gone_all() {  # gone_all <id>: none of its files left
    local f
    for f in "$Q/requests/$1.json" "$Q/held/$1.json" "$Q/answers/$1.md" "$Q/quarantine/$1" "$Q/reports/$1" \
             "$Q/decisions/$1.approve" "$Q/decisions/$1.reject" "$Q/decisions/$1.release" "$Q/decisions/$1.retry" \
             "$Q/log/agent-web/$1.result.json" "$Q/log/agent-web/transcripts/$1.jsonl"; do
        [ ! -e "$f" ] || { echo "left: $f"; return 1; }
    done
}

@test "agent web purge: finished entries older than 7 days by default, every file of each; never one in flight; says why before sudo" {
    op_stubs; web_queue; web_mix; purge_stubs
    mkdir -p "$Q/reports/$OLD_DONE" "$Q/log/agent-web/transcripts"; : > "$Q/log/agent-web/transcripts/$OLD_DONE.jsonl"
    : > "$Q/log/agent-web/$OLD_DONE.result.json"; : > "$Q/decisions/$OLD_DONE.reject"
    run "$O" web purge
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    before="${output%%SUDO-RAN*}"
    [[ "$before" == *"$OLD_DONE"*"delete these 1 entries"*"sudo asks for your password"* ]] || { echo "$before"; return 1; }
    gone_all "$OLD_DONE"
    for i in "$NEW_DONE" "$MID_DONE" "$OLD_HELD" "$OLD_QUAR" "$OLD_FAIL" "$OLD_FLY" "$NEW_FLY"; do [ -e "$Q/requests/$i.json" ] || { echo "$i purged"; return 1; }; done
    run "$O" web purge --older-than 2d
    { [ ! -e "$Q/requests/$MID_DONE.json" ] && [ -e "$Q/requests/$NEW_DONE.json" ]; } || { echo "$output"; return 1; }
    : > "$LOG"; run "$O" web purge --older-than 2d
    { [[ "$output" == "nothing to purge" ]] && ! grep -q '^sudo' "$LOG"; } || { echo "$output"; return 1; }
    run "$O" web purge --older-than 2x; { [ "$status" -ne 0 ] && [[ "$output" == *"bad age"* ]]; } || { echo "$output"; return 1; }
    run "$O" web purge --waiting --older-than 2d; { [ "$status" -ne 0 ] && [[ "$output" == *"goes with a plain purge"* ]]; } || { echo "$output"; return 1; }
}

@test "agent web purge --waiting: what waits on you, leaving answers; --all: both; in flight never" {
    op_stubs; web_queue; web_mix; purge_stubs
    run "$O" web purge --waiting
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    for i in "$OLD_HELD" "$OLD_QUAR" "$OLD_FAIL"; do gone_all "$i" || return 1; done
    for i in "$NEW_DONE" "$OLD_DONE" "$MID_DONE" "$NEW_FLY" "$OLD_FLY"; do [ -e "$Q/requests/$i.json" ] || { echo "$i purged"; return 1; }; done
    run "$O" web purge --all
    for i in "$NEW_DONE" "$OLD_DONE" "$MID_DONE"; do gone_all "$i" || return 1; done
    { [ -e "$Q/requests/$NEW_FLY.json" ] && [ -e "$Q/requests/$OLD_FLY.json" ]; } || { echo "in flight purged"; return 1; }
}

@test "agent web purge: root checks each entry again (approved, released or retried meanwhile stays), and refuses a bad id" {
    op_stubs; web_queue; web_mix; purge_stubs
    MEANWHILE=": > '$Q/decisions/$OLD_HELD.approve'; : > '$Q/decisions/$OLD_QUAR.release'" run "$O" web purge --waiting
    { [[ "$output" == *"$OLD_HELD changed meanwhile: kept"* && "$output" == *"$OLD_QUAR changed meanwhile: kept"* ]] && [ -e "$Q/requests/$OLD_HELD.json" ] && [ -e "$Q/requests/$OLD_QUAR.json" ]; } || { echo "$output"; return 1; }
    gone_all "$OLD_FAIL"
    # a retry not yet picked up: kept; once the worker logs a new line, purged
    F2=$(nowid "8 days ago" 0000b5); req "$F2" 'failed again'; aged "$F2" "8 days ago"
    echo '{"ts":"x","user":"agent-web","id":"'"$F2"'","stage":"check","result":"failed, gave up","exit":2}' >> "$Q/log/agent-web/stages.jsonl"
    # the worker's own state, which retry resets (orun runs here, as the test user)
    export HOME="$T/ophome"; mkdir -p "$HOME/.local/state/agent-web-worker"; echo failed > "$HOME/.local/state/agent-web-worker/$F2"
    run "$O" web retry "$F2"
    [ -e "$Q/decisions/$F2.retry" ] && [ ! -e "$HOME/.local/state/agent-web-worker/$F2" ] || { echo "no retry marker: $output"; return 1; }
    run "$O" web purge --waiting
    { [[ "$output" == *"$F2 changed meanwhile: kept"* ]] && [ -e "$Q/requests/$F2.json" ]; } || { echo "$output"; return 1; }
    # a line from the other worker (the guard) is not the web taking the retry up: still kept
    mkdir -p "$Q/log/agent-guard"; echo '{"ts":"z","user":"agent-guard","id":"'"$F2"'","stage":"scan","result":"skipped"}' >> "$Q/log/agent-guard/stages.jsonl"
    run "$O" web purge --waiting
    { [[ "$output" == *"$F2 changed meanwhile: kept"* ]] && [ -e "$Q/requests/$F2.json" ]; } || { echo "a guard line freed the web's retry: $output"; return 1; }
        # it fails again at the same stage, the same words: logged anew, so purged
    echo '{"ts":"y","user":"agent-web","id":"'"$F2"'","stage":"check","result":"failed, gave up","exit":2}' >> "$Q/log/agent-web/stages.jsonl"
    run "$O" web purge --waiting
    gone_all "$F2" || { echo "$output"; return 1; }
    # a retried approval reads held again until the worker checks it anew: kept meanwhile
    H=$(nowid "8 days ago" 0000b7); req "$H" 'approved, then failed'; echo '{"question":"x"}' > "$Q/held/$H.json"; : > "$Q/decisions/$H.approve"; aged "$H" "8 days ago"
    echo '{"ts":"x","user":"agent-web","id":"'"$H"'","stage":"research","result":"failed, gave up","exit":2}' >> "$Q/log/agent-web/stages.jsonl"
    echo failed > "$HOME/.local/state/agent-web-worker/$H"
    run "$O" web retry "$H"
    run "$O" web purge --waiting
    { [[ "$output" == *"$H changed meanwhile: kept"* ]] && [ -e "$Q/requests/$H.json" ]; } || { echo "a retried approval purged as held: $output"; return 1; }
    # once the web checks it again (held again): purged as held
    echo '{"ts":"h2","user":"agent-web","id":"'"$H"'","stage":"check","result":"held","exit":0}' >> "$Q/log/agent-web/stages.jsonl"
    run "$O" web purge --waiting
    gone_all "$H" || { echo "held after its new check, kept: $output"; return 1; }
        # each class waits for its own worker: "changed" for the web, "gate failed" and "release failed"
    # for the guard (a line from the other worker frees neither)
    retried() {  # retried <id> <worker> <state>: as web retry leaves it
        mkdir -p "$HOME/.local/state/$2-worker"; echo "$3" > "$HOME/.local/state/$2-worker/$1"; run "$O" web retry "$1"
        [ -e "$Q/decisions/$1.retry" ] || { echo "no marker for $1: $output"; return 1; }
    }
    logline() { echo '{"ts":"'"$RANDOM"'","user":"'"$1"'","id":"'"$2"'","stage":"'"$3"'","result":"'"$4"'","exit":0}' >> "$Q/log/$1/stages.jsonl"; }
    CH=$(nowid "8 days ago" 0000c7); req "$CH" changed; aged "$CH" "8 days ago"; logline agent-web "$CH" check "changed after its check"
    GF=$(nowid "8 days ago" 0000c8); req "$GF" 'gate failed'; aged "$GF" "8 days ago"; logline agent-web "$GF" publish published; logline agent-guard "$GF" scan "failed, gave up"
    RF2=$(nowid "8 days ago" 0000c9); req "$RF2" 'release failed'; mkdir "$Q/quarantine/$RF2"; : > "$Q/decisions/$RF2.release"; aged "$RF2" "8 days ago"
    logline agent-guard "$RF2" release "release failed, gave up"
    retried "$CH" agent-web changed; retried "$GF" agent-guard failed; retried "$RF2" agent-guard release-failed
    logline agent-guard "$CH" scan skipped; logline agent-web "$GF" publish published; logline agent-web "$RF2" publish published
    run "$O" web purge --waiting
    for i in "$CH" "$GF" "$RF2"; do [[ "$output" == *"$i changed meanwhile: kept"* ]] || { echo "the other worker freed $i: $output"; return 1; }; done
    logline agent-web "$CH" check "changed after its check"; logline agent-guard "$GF" scan "failed, gave up"; logline agent-guard "$RF2" release "release failed, gave up"
    run "$O" web purge --waiting
    for i in "$CH" "$GF" "$RF2"; do gone_all "$i" || { echo "$output"; return 1; }; done
    # a retry no worker took up (no state of its own to reset): no marker, nothing kept forever
    F3=$(nowid "8 days ago" 0000b6); req "$F3" 'never reset'; aged "$F3" "8 days ago"
    echo '{"ts":"x","user":"agent-web","id":"'"$F3"'","stage":"check","result":"failed, gave up","exit":2}' >> "$Q/log/agent-web/stages.jsonl"
    run "$O" web retry "$F3"; [ ! -e "$Q/decisions/$F3.retry" ] || { echo "a marker with no reset"; return 1; }
    # quarantined, its release failed: purged as such
    RF=$(nowid "6 days ago" 0000f2); req "$RF" 'release failed'; mkdir "$Q/quarantine/$RF"; : > "$Q/decisions/$RF.release"; aged "$RF" "6 days ago"
    mkdir -p "$Q/log/agent-guard"; echo '{"ts":"x","user":"agent-guard","id":"'"$RF"'","stage":"release","result":"release failed, gave up","exit":2}' >> "$Q/log/agent-guard/stages.jsonl"
    run "$O" web purge --waiting
    gone_all "$RF" || { echo "release-failed kept: $output"; return 1; }
    run bash -c "$(sed -n "/^ROOT_PURGE='/,/^'\$/p" "$O" | sed '1d;$d')" purge "$Q" agent-web agent-guard '../../etc:done'
    { [ "$status" -ne 0 ] && [[ "$output" == *"bad id"* ]]; } || { echo "$output"; return 1; }
}

@test "agent web purge: root reads the workers' logs safely (a FIFO or a link swapped in meanwhile: no hang, nothing followed, kept)" {
    op_stubs; web_queue; web_mix; purge_stubs
    echo "outside" > "$T/outside.jsonl"; echo '{"id":"'"$OLD_FAIL"'","stage":"check","result":"failed, gave up"}' >> "$T/outside.jsonl"
    MEANWHILE="rm '$Q/log/agent-web/stages.jsonl'; mkfifo '$Q/log/agent-web/stages.jsonl'" run timeout 20 "$O" web purge --waiting
    { [ "$status" != 124 ] && [[ "$output" == *"$OLD_FAIL changed meanwhile: kept"* ]]; } || { echo "rc $status: $output"; return 1; }
    rm -f "$Q/log/agent-web/stages.jsonl"; echo '{"ts":"x","user":"agent-web","id":"'"$OLD_FAIL"'","stage":"check","result":"failed, gave up","exit":2}' > "$Q/log/agent-web/stages.jsonl"
    MEANWHILE="rm '$Q/log/agent-web/stages.jsonl'; ln -s '$T/outside.jsonl' '$Q/log/agent-web/stages.jsonl'" run "$O" web purge --waiting
    { [[ "$output" == *"$OLD_FAIL changed meanwhile: kept"* ]] && [ -e "$Q/requests/$OLD_FAIL.json" ]; } || { echo "$output"; return 1; }
}

@test "agent web approve|reject|release: only in the matching state; the marker readable by the workers" {
    op_stubs; web_queue
    req "$ID" q
    run "$O" web approve "$ID"; [ "$status" -ne 0 ]; [[ "$output" == *"is not held"* ]]
    echo '{"question": "q"}' > "$Q/held/$ID.json"
    run "$O" web release "$ID"; [ "$status" -ne 0 ]; [[ "$output" == *"is not quarantined"* ]]
    run "$O" web approve "$ID"; [ "$status" -eq 0 ]
    [ "$(stat -c %a "$Q/decisions/$ID.approve")" = 640 ]
    run "$O" web reject "$ID"; [ "$status" -ne 0 ]                     # approved: no longer held
    run "$O" web approve "../../x"; [ "$status" -ne 0 ]; [[ "$output" == *"not an id"* ]]
    mkdir "$Q/quarantine/$ID"; rm "$Q/decisions/$ID.approve"
    run "$O" web release "$ID"; [ "$status" -eq 0 ]; [ -e "$Q/decisions/$ID.release" ]
}

@test "agent web show: answer, quarantine or held request, through the clean filter" {
    op_stubs; web_queue
    req "$ID" q
    printf 'held \033]52;c;cGF5bG9hZA==\007 text\n' > "$Q/held/$ID.json"
    run "$O" web show "$ID"
    [[ "$output" == *"== held: the request"* && "$output" == *"held  text"* ]] && [[ "$output" != *$'\e'* ]] || { echo "$output"; return 1; }
    mkdir "$Q/quarantine/$ID"; echo '{"findings": []}' > "$Q/quarantine/$ID/findings.json"; echo body > "$Q/quarantine/$ID/normalized.md"
    run "$O" web show "$ID"; [[ "$output" == *"== quarantined: findings"* && "$output" == *body* ]]
    printf 'the answer\n' > "$Q/answers/$ID.md"
    run "$O" web show "$ID"; [ "$output" = "the answer" ]
}

@test "agent web retry: clears a given-up id in each worker's state, nothing else" {
    op_stubs; web_queue
    export HOME="$T/agenthome"
    sw="$HOME/.local/state/agent-web-worker" sg="$HOME/.local/state/agent-guard-worker"
    mkdir -p "$sw" "$sg"
    echo failed > "$sw/$ID"; echo release-failed > "$sg/$ID"
    req "$ID" q
    echo "{\"ts\":\"x\",\"user\":\"agent-web\",\"id\":\"$ID\",\"stage\":\"check\",\"result\":\"failed, gave up\",\"exit\":2}" >> "$Q/log/agent-web/stages.jsonl"
    run "$O" web retry "$ID"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    { [ ! -e "$sw/$ID" ] && [ "$(cat "$sg/$ID")" = quarantined ]; } || return 1
    { grep -q -- " agent-web@ " "$LOG" && grep -q -- " agent-guard@ " "$LOG"; } || return 1
    echo done > "$sw/$ID"; run "$O" web retry "$ID"; [ "$(cat "$sw/$ID")" = done ]   # not a given-up one
    run "$O" web retry 'x;rm -rf /'; [ "$status" -ne 0 ]
}

@test "agent web login: one box per workspace, as its user, through the execute-only helpers; or just the one named" {
    op_stubs; web_queue
    run "$O" web login
    [ "$(grep -c "machinectl shell -q agent-web@ $T/nd/systemd-run --user --pty" "$LOG")" = 2 ]
    [ "$(grep -c "machinectl shell -q agent-guard@ $T/nd/systemd-run --user --pty" "$LOG")" = 1 ]
    { grep -q "agent-guard@ .* bash gate$" "$LOG" && grep -q "agent-web@ .* bash research$" "$LOG" && grep -q "agent-web@ .* bash chat$" "$LOG"; } || return 1
    : > "$LOG"; run "$O" web login gate
    { [ "$(grep -c 'machinectl shell' "$LOG")" = 1 ] && grep -q "agent-guard@ .* bash gate$" "$LOG"; } || return 1
}

@test "agent web: starts and attaches main in agent-web's manager; with several running, a bare stop refuses and touches nothing" {
    op_stubs; web_queue
    REMOTE_OUT="" run "$O" web
    grep -q "agent-web@ .*start agent-web-session@main.service" "$LOG"
    grep -qx "machinectl shell -q agent-web@ $T/nd/systemd-run --user --pty --wait --collect --quiet --same-dir -- /usr/bin/tmux -S /run/user/1101/agent-web-main.sock attach" "$LOG"
    if grep -q " agent@ " "$LOG"; then echo "reached agent's manager"; return 1; fi
    : > "$LOG"
    two=$'agent-web-session@main.service loaded active running x\nagent-web-session@b.service loaded active running x'
    REMOTE_OUT="$two" run "$O" web stop
    [ "$status" -ne 0 ]; [[ "$output" == *"several agent-web sessions run (main b)"* ]]
    if grep -q " stop agent-web-session" "$LOG"; then echo "stopped one"; return 1; fi
    REMOTE_OUT="agent-web-session@b.service loaded active running x" run "$O" web stop
    grep -q "agent-web@ .*stop agent-web-session@b.service" "$LOG"
    REMOTE_OUT="" run "$O" web restart; [ "$status" -ne 0 ]; [[ "$output" == *"no agent-web session is running"* ]]
}

@test "the interactive session: agent-web only, never enabled, 4 h at most; a fresh named conversation, never resumed, recorded" {
    f="$RENDER/etc/systemd/user/agent-web-session@.service"
    grep -qx 'ConditionUser=agent-web' "$f"; grep -qx 'RuntimeMaxSec=12h' "$f"
    if grep -q '^\[Install\]' "$f"; then echo "enableable"; return 1; fi
    [ -x "$REPO/agents/lib/web-session-run" ]
    export AGENTS_WEB_IDLE_POLL=1 AGENTS_WEB_PREV_WAIT=2 HOME="$T/wh" XDG_RUNTIME_DIR="$T/run" AGENTS_WEB_LIB="$RENDER/srv/agent-web/lib" AGENTS_WEB_QUEUE="$T/q"
    mkdir -p "$HOME/.local/bin" "$HOME/chat" "$XDG_RUNTIME_DIR" "$T/q/log/agent-web/transcripts" "$T/tb"
    # the box: records its args, writes its transcript where the launcher shares history
    cat > "$HOME/.local/bin/airlock" <<S
#!/bin/bash
printf '%s\n' "\$@" > "$T/args"
sid=\$(sed -n '/^--session-id\$/{n;p;}' "$T/args")
mkdir -p "$HOME/.claude/projects/-wh-chat"; echo '{"t":1}' > "$HOME/.claude/projects/-wh-chat/\$sid.jsonl"
S
    chmod +x "$HOME/.local/bin/airlock"
    # tmux: a server answers only for a socket with a .live mark
    printf '#!/bin/bash\n[ "$3" = has-session ] && [ -e "$2.live" ]\n' > "$T/tb/tmux"; chmod +x "$T/tb/tmux"
    export PATH="$T/tb:$PATH"
    mem="$HOME/.config/claude-airlock/state/$(printf '%s' "$HOME/chat" | sed 's#[^a-zA-Z0-9]#-#g; s#^-*##')/box-memory"
    mkdir -p "$mem"; echo note > "$mem/MEMORY.md"
    echo old > "$HOME/chat/leftover"
    python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$XDG_RUNTIME_DIR/agent-web-gone.sock"   # an ended chat's socket
    run bash "$REPO/agents/lib/web-session-run" main
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -e "$HOME/chat/leftover" ] || { echo "workspace not emptied (a stale socket counted?)"; return 1; }
    [ ! -e "$mem/MEMORY.md" ] || { echo "memory kept"; return 1; }
    if grep -qx -- --remote-control "$T/args"; then echo "Remote Control asked for"; return 1; fi
    [ "$(sed -n '/^--name$/{n;p;}' "$T/args")" = agent-web ]
    grep -qx -- --session-id "$T/args"
    if grep -qx -- '--resume\|--continue' "$T/args"; then echo resumed; return 1; fi
    grep -q "Interactive research session" "$T/args"
    ls "$T/q/log/agent-web/transcripts/" | grep -q '^web-[0-9]*\.jsonl$'
    grep -q '"stage":"chat","result":"agent-web ended (exit)"' "$T/q/log/agent-web/stages.jsonl"
    # another chat running in the workspace: its files stay; a second one is named
    : > "$XDG_RUNTIME_DIR/agent-web-gone.sock.live"
    echo theirs > "$HOME/chat/theirs"
    run bash "$REPO/agents/lib/web-session-run" second
    [ -e "$HOME/chat/theirs" ]; [ "$(sed -n '/^--name$/{n;p;}' "$T/args")" = agent-web.second ]
    # its own socket (tmux makes it before the pane runs) is not another chat
    rm "$XDG_RUNTIME_DIR/agent-web-gone.sock.live"
    python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$XDG_RUNTIME_DIR/agent-web-main.sock"; : > "$XDG_RUNTIME_DIR/agent-web-main.sock.live"
    run bash "$REPO/agents/lib/web-session-run" main
    [ ! -e "$HOME/chat/theirs" ]
    run bash "$REPO/agents/lib/web-session-run" '../x'; [ "$status" -eq 2 ]
}

@test "the interactive session: the box can read the terminal; a hangup (stop, restart, 4 h) still leaves the record" {
    export AGENTS_WEB_IDLE_POLL=1 AGENTS_WEB_PREV_WAIT=2 HOME="$T/wh" XDG_RUNTIME_DIR="$T/run" AGENTS_WEB_LIB="$RENDER/srv/agent-web/lib" AGENTS_WEB_QUEUE="$T/q"
    mkdir -p "$HOME/.local/bin" "$HOME/chat" "$XDG_RUNTIME_DIR" "$T/q/log/agent-web/transcripts" "$T/tb"
    printf '#!/bin/bash\nexit 1\n' > "$T/tb/tmux"; chmod +x "$T/tb/tmux"; export PATH="$T/tb:$PATH"
    # a box that reads the terminal (in the background process group it would stop on SIGTTIN)
    printf '#!/bin/bash\nread -r -t 5 line; echo "GOT:$line" > "%s"\n' "$T/got" > "$HOME/.local/bin/airlock"; chmod +x "$HOME/.local/bin/airlock"
    { sleep 1; printf 'hello\n'; } | timeout 20 script -qec "bash $REPO/agents/lib/web-session-run main" /dev/null >/dev/null 2>&1 || true
    [ "$(cat "$T/got" 2>/dev/null)" = GOT:hello ] || { echo "the box couldn't read the terminal: $(cat "$T/got" 2>/dev/null)"; return 1; }
    # a hangup ends the box; the runner still copies the transcript and logs the end
    rm -f "$T/q/log/agent-web/stages.jsonl"
    cat > "$HOME/.local/bin/airlock" <<S
#!/bin/bash
sid=\$(printf '%s\n' "\$@" | sed -n '/^--session-id\$/{n;p;}')
mkdir -p "$HOME/.claude/projects/-wh-chat"; echo '{"t":1}' > "$HOME/.claude/projects/-wh-chat/\$sid.jsonl"
echo \$\$ > "$T/boxpid"; grep '^SigIgn:' /proc/self/status > "$T/sigign"; sleep 30 & wait
S
    # the runner leads its own process group, as the pane's session leader does; the hangup goes to
    # it alone, as the kernel sends it when the tmux server goes
    setsid bash "$REPO/agents/lib/web-session-run" main >/dev/null 2>&1 & runner=$!
    for _ in $(seq 50); do [ -s "$T/boxpid" ] && break; sleep 0.1; done
    sleep 0.3; kill -HUP "$runner"
    for _ in $(seq 50); do kill -0 "$(cat "$T/boxpid")" 2>/dev/null || break; sleep 0.1; done
    if kill -0 "$(cat "$T/boxpid")" 2>/dev/null; then kill "$(cat "$T/boxpid")"; echo "the box outlived the hangup"; return 1; fi
    wait "$runner" || true
    pkill -f 'sleep 30' -P "$(cat "$T/boxpid")" 2>/dev/null || true
    grep -q '"stage":"chat","result":"agent-web ended (stop)"' "$T/q/log/agent-web/stages.jsonl" || { echo "no record after a hangup"; return 1; }
    # the box must not inherit an ignored HUP (it would never end at stop or the 4 h limit)
    mask=$(awk '{print $2}' "$T/sigign"); (( (16#$mask & 1) == 0 )) || { echo "HUP ignored in the box: $mask"; return 1; }
    ls "$T/q/log/agent-web/transcripts/" | grep -q '^web-'
}

@test "the interactive session ends after its idle time (warned first); activity keeps it" {
    export AGENTS_WEB_IDLE_POLL=1 AGENTS_WEB_PREV_WAIT=2 HOME="$T/wh" XDG_RUNTIME_DIR="$T/run" AGENTS_WEB_LIB="$RENDER/srv/agent-web/lib" AGENTS_WEB_QUEUE="$T/q"
    export AGENTS_WEB_IDLE=4 AGENTS_WEB_IDLE_WARN=2 AGENTS_WEB_IDLE_POLL=1
    mkdir -p "$HOME/.local/bin" "$HOME/chat" "$XDG_RUNTIME_DIR" "$T/q/log/agent-web/transcripts" "$T/tb"
    printf '#!/bin/bash\n[ "$3" = has-session ] && exit 1\nprintf "%%s\\n" "$*" >> "%s"\n' "$T/tmuxlog" > "$T/tb/tmux"; chmod +x "$T/tb/tmux"
    export PATH="$T/tb:$PATH"
    # a box that keeps its transcript fresh while $T/active exists, then goes quiet
    cat > "$HOME/.local/bin/airlock" <<S
#!/bin/bash
sid=\$(printf '%s\n' "\$@" | sed -n '/^--session-id\$/{n;p;}')
d="$HOME/.claude/projects/-wh-chat"; mkdir -p "\$d"
while [ -e "$T/active" ]; do echo x >> "\$d/\$sid.jsonl"; sleep 0.5; done
sleep 60 & wait
S
    chmod +x "$HOME/.local/bin/airlock"
    touch "$T/active"
    setsid bash "$REPO/agents/lib/web-session-run" main >/dev/null 2>&1 & runner=$!
    sleep 6
    kill -0 "$runner" || { echo "ended while active"; return 1; }
    rm "$T/active"
    for _ in $(seq 120); do kill -0 "$runner" 2>/dev/null || break; sleep 0.1; done
    if kill -0 "$runner" 2>/dev/null; then kill -HUP "$runner"; echo "not ended when idle"; return 1; fi
    grep -q '"result":"agent-web ended (idle)"' "$T/q/log/agent-web/stages.jsonl" || { cat "$T/q/log/agent-web/stages.jsonl"; return 1; }
    grep -q 'display-message .*this chat ends in' "$T/tmuxlog"
}

@test "the interactive session: a box that ignores the hangup is stopped by its container, then the record; Ctrl-C at a prompt doesn't lose it" {
    export AGENTS_WEB_IDLE_POLL=1 AGENTS_WEB_PREV_WAIT=2 AGENTS_WEB_STOP_GRACE=2 HOME="$T/wh" XDG_RUNTIME_DIR="$T/run" AGENTS_WEB_LIB="$RENDER/srv/agent-web/lib" AGENTS_WEB_QUEUE="$T/q"
    mkdir -p "$HOME/.local/bin" "$HOME/chat" "$XDG_RUNTIME_DIR" "$T/q/log/agent-web/transcripts" "$T/tb"
    printf '#!/bin/bash\nexit 1\n' > "$T/tb/tmux"
    # podman: lists the box while it lives (as its container would be), stop kills it
    cat > "$T/tb/podman" <<S
#!/bin/bash
alive() { p=\$(cat "$T/boxpid" 2>/dev/null); [ -n "\$p" ] && kill -0 "\$p" 2>/dev/null; }
case "\$1" in
    ps) alive && printf 'c0ffee0c0ffee\\nd00dd00dd00d\\n' ;;
    inspect) alive && printf 'c0ffee0c0ffee ["claude","--remote-control","--name","agent-web","--session-id","%s"]\\n' "\$(cat "$T/boxsid")"
             # a restarted chat of the same name (appearing once this one runs): another run's
             # box, never this one's to stop
             alive && echo 'd00dd00dd00d ["claude","--remote-control","--name","agent-web","--session-id","another-run"]' ;;
    stop) echo "stop \$*" >> "$T/podmanlog"; kill -KILL "\$(cat "$T/boxpid")" ;;
esac
S
    chmod +x "$T/tb/tmux" "$T/tb/podman"; export PATH="$T/tb:$PATH"
    # a box that ignores the hangup, as the launcher waiting on podman does
    printf '#!/bin/bash\ntrap "" HUP\nprintf "%%s\\n" "$@" | sed -n "/^--session-id$/{n;p;}" > "%s"\necho $$ > "%s"\nwhile :; do sleep 1; done\n' "$T/boxsid" "$T/boxpid" > "$HOME/.local/bin/airlock"; chmod +x "$HOME/.local/bin/airlock"
    setsid bash "$REPO/agents/lib/web-session-run" main >/dev/null 2>&1 & runner=$!
    for _ in $(seq 50); do [ -s "$T/boxpid" ] && break; sleep 0.1; done
    sleep 0.3; kill -HUP "$runner"
    for _ in $(seq 100); do kill -0 "$runner" 2>/dev/null || break; sleep 0.1; done
    if kill -0 "$runner" 2>/dev/null; then kill -KILL -- -"$runner"; echo "not ended"; return 1; fi
    grep -q 'stop -t 10 c0ffee0c0ffee' "$T/podmanlog"
    if grep -q d00dd00dd00d "$T/podmanlog"; then echo "stopped another run's box"; return 1; fi
    grep -q '"result":"agent-web ended (stop)"' "$T/q/log/agent-web/stages.jsonl"
    # Ctrl-C (SIGINT to the pane's foreground group): the box ends, the runner writes the record
    rm -f "$T/boxpid" "$T/q/log/agent-web/stages.jsonl"
    printf '#!/bin/bash\necho $$ > "%s"\nsed -n "s/^SigIgn:[[:space:]]*//p" /proc/self/status > "%s"\nsleep 30 & wait\n' "$T/boxpid" "$T/boxign" > "$HOME/.local/bin/airlock"
    # started as tmux starts a pane: its own session, no signal ignored (a bats background job
    # starts with INT ignored, which bash can never reset)
    python3 -c 'import os, signal, sys
for s in (signal.SIGINT, signal.SIGQUIT): signal.signal(s, signal.SIG_DFL)
os.setsid(); os.execvp("bash", ["bash"] + sys.argv[1:])' "$REPO/agents/lib/web-session-run" main >/dev/null 2>&1 & runner=$!
    for _ in $(seq 50); do [ -s "$T/boxpid" ] && break; sleep 0.1; done
    sleep 0.3; kill -INT -- -"$runner"
    for _ in $(seq 50); do kill -0 "$runner" 2>/dev/null || break; sleep 0.1; done
    # the box started with INT and QUIT at their defaults (bash 5.3 kept INT ignored after trap -)
    if (( 0x$(cat "$T/boxign") & 0x6 )); then echo "the box started with INT or QUIT ignored: $(cat "$T/boxign")"; return 1; fi
    if kill -0 "$runner" 2>/dev/null; then kill -KILL -- -"$runner"; echo "runner hung after Ctrl-C"; return 1; fi
    grep -q '"result":"agent-web ended (exit)"' "$T/q/log/agent-web/stages.jsonl" || { echo "Ctrl-C lost the record"; return 1; }
}

@test "the interactive session waits for the previous box of its name; a running chat box keeps the workspace" {
    export AGENTS_WEB_IDLE_POLL=1 AGENTS_WEB_PREV_WAIT=2 AGENTS_WEB_STOP_WAIT=0 HOME="$T/wh" XDG_RUNTIME_DIR="$T/run" AGENTS_WEB_LIB="$RENDER/srv/agent-web/lib" AGENTS_WEB_QUEUE="$T/q"
    mkdir -p "$HOME/.local/bin" "$HOME/chat" "$XDG_RUNTIME_DIR" "$T/q/log/agent-web/transcripts" "$T/tb"
    printf '#!/bin/bash\nexit 1\n' > "$T/tb/tmux"
    printf '#!/bin/bash\ncase "$1" in ps) cut -d" " -f1 "%s" 2>/dev/null ;; inspect) cat "%s" 2>/dev/null ;; esac\nexit 0\n' "$T/running" "$T/running" > "$T/tb/podman"
    chmod +x "$T/tb/tmux" "$T/tb/podman"; export PATH="$T/tb:$PATH"
    printf '#!/bin/bash\ntouch "%s"\n' "$T/started" > "$HOME/.local/bin/airlock"; chmod +x "$HOME/.local/bin/airlock"
    echo 'c1c1c1c1c1c1 ["claude","--remote-control","--name","agent-web","--session-id","x"]' > "$T/running"
    echo keep > "$HOME/chat/f"
    run bash "$REPO/agents/lib/web-session-run" main
    [[ "$output" == *"the previous agent-web box is still running"*"podman stop c1c1c1c1c1c1"* ]]; [ ! -e "$T/started" ]
    # a prompt line that merely mentions the name (one argument, quoted) is not a box of it
    echo 'c3c3c3c3c3c3 ["claude","--append-system-prompt","x\\n--name agent-web"]' > "$T/running"
    run bash "$REPO/agents/lib/web-session-run" main
    [ -e "$T/started" ]; rm -f "$T/started"
    # another chat's box (agent-web.b) running: this one starts, the workspace stays
    echo 'c2c2c2c2c2c2 ["claude","--remote-control","--name","agent-web.b","--session-id","y"]' > "$T/running"
    echo keep > "$HOME/chat/f"
    run bash "$REPO/agents/lib/web-session-run" main
    [ -e "$T/started" ]; [ -e "$HOME/chat/f" ]
}

@test "the interactive session: an active chat with a big transcript is not idle; a stale idle mark is not this chat's" {
    export AGENTS_WEB_IDLE=3 AGENTS_WEB_IDLE_WARN=1 AGENTS_WEB_IDLE_POLL=1 AGENTS_WEB_PREV_WAIT=2 HOME="$T/wh" XDG_RUNTIME_DIR="$T/run" AGENTS_WEB_LIB="$RENDER/srv/agent-web/lib" AGENTS_WEB_QUEUE="$T/q"
    mkdir -p "$HOME/.local/bin" "$HOME/chat" "$XDG_RUNTIME_DIR" "$T/q/log/agent-web/transcripts" "$T/tb"
    printf '#!/bin/bash\nexit 1\n' > "$T/tb/tmux"; chmod +x "$T/tb/tmux"; export PATH="$T/tb:$PATH"
    echo idle > "$XDG_RUNTIME_DIR/agent-web-main.why"
    cat > "$HOME/.local/bin/airlock" <<S
#!/bin/bash
sid=\$(printf '%s\n' "\$@" | sed -n '/^--session-id\$/{n;p;}')
d="$HOME/.claude/projects/-wh-chat"; mkdir -p "\$d"; head -c 52000000 /dev/zero > "\$d/\$sid.jsonl"
for _ in \$(seq 12); do echo x >> "\$d/\$sid.jsonl"; sleep 0.5; done
S
    chmod +x "$HOME/.local/bin/airlock"
    # its own session, as in a pane: an idle hangup goes to its group, never to bats'
    setsid bash "$REPO/agents/lib/web-session-run" main >/dev/null 2>&1 & runner=$!
    wait "$runner" || true
    grep -q '"result":"agent-web ended (exit)"' "$T/q/log/agent-web/stages.jsonl" || { cat "$T/q/log/agent-web/stages.jsonl"; return 1; }
}

@test "the chat's transcript copy takes only a regular, single-link file" {
    export AGENTS_WEB_IDLE_POLL=1 AGENTS_WEB_PREV_WAIT=2 HOME="$T/wh" XDG_RUNTIME_DIR="$T/run" AGENTS_WEB_LIB="$RENDER/srv/agent-web/lib" AGENTS_WEB_QUEUE="$T/q"
    mkdir -p "$HOME/.local/bin" "$HOME/chat" "$XDG_RUNTIME_DIR" "$T/q/log/agent-web/transcripts" "$T/tb"
    printf '#!/bin/bash\nexit 1\n' > "$T/tb/tmux"; chmod +x "$T/tb/tmux"; export PATH="$T/tb:$PATH"
    echo secret > "$HOME/creds"
    for kind in symlink hardlink; do
        cat > "$HOME/.local/bin/airlock" <<S
#!/bin/bash
sid=\$(printf '%s\n' "\$@" | sed -n '/^--session-id\$/{n;p;}')
mkdir -p "$HOME/.claude/projects/-wh-chat"
if [ $kind = symlink ]; then ln -s "$HOME/creds" "$HOME/.claude/projects/-wh-chat/\$sid.jsonl"; else ln "$HOME/creds" "$HOME/.claude/projects/-wh-chat/\$sid.jsonl"; fi
S
        chmod +x "$HOME/.local/bin/airlock"
        rm -f "$T/q/log/agent-web/transcripts/"*
        run bash "$REPO/agents/lib/web-session-run" main
        [ -e "$HOME/.claude/projects/-wh-chat" ] || { echo "the box never ran: $output"; return 1; }
        if grep -rqs secret "$T/q/log/agent-web/transcripts/"; then echo "$kind copied"; return 1; fi
    done
}

@test "the interactive session fails closed: no instructions, or a workspace that won't empty, and no box starts" {
    export AGENTS_WEB_IDLE_POLL=1 AGENTS_WEB_PREV_WAIT=2 HOME="$T/wh" XDG_RUNTIME_DIR="$T/run" AGENTS_WEB_QUEUE="$T/q"
    mkdir -p "$HOME/.local/bin" "$HOME/chat" "$XDG_RUNTIME_DIR" "$T/q/log/agent-web/transcripts" "$T/nolib" "$T/tb"
    printf '#!/bin/bash\ntouch "%s"\n' "$T/started" > "$HOME/.local/bin/airlock"; chmod +x "$HOME/.local/bin/airlock"
    printf '#!/bin/bash\nexit 1\n' > "$T/tb/tmux"; printf '#!/bin/bash\n' > "$T/tb/sleep"; chmod +x "$T/tb/tmux" "$T/tb/sleep"
    export PATH="$T/tb:$PATH"
    AGENTS_WEB_LIB="$T/nolib" run bash "$REPO/agents/lib/web-session-run" main
    [[ "$output" == *"no chat instructions"* ]]; [ ! -e "$T/started" ]
    mkdir -p "$HOME/chat/locked/inner"; touch "$HOME/chat/locked/inner/f"; chmod 0500 "$HOME/chat/locked/inner"
    AGENTS_WEB_LIB="$RENDER/srv/agent-web/lib" run bash "$REPO/agents/lib/web-session-run" main
    chmod 0700 "$HOME/chat/locked/inner"
    [[ "$output" == *"could not be emptied"* ]]; [ ! -e "$T/started" ]
}

@test "every agent's boxes run managed hooks only; the web and guard workers empty the box's memory before a run" {
    python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["allowManagedHooksOnly"] is True' "$REPO/agents/share/managed-settings-agent.json"
    for u in agent-web agent-guard; do
        python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["allowManagedHooksOnly"] is True' "$REPO/agents/share/managed-settings-${u#agent-}.json"
    done
    grep -q 'box-memory' "$REPO/agents/lib/worker-common.sh"
}

@test "agent-web's and agent-guard's boxes share no memory between runs" {
    for u in agent-web agent-guard; do grep -qx 'AIRLOCK_SHARE_MEMORY=off' "$UC/$u.conf"; done
}

@test "agent web approve binds the approval to the held text it shows; retry clears old decisions" {
    op_stubs; web_queue
    req "$ID" q; printf '{"question": "held \033[31mtext"}' > "$Q/held/$ID.json"
    run "$O" web approve "$ID"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"approving exactly this request"* && "$output" == *'held \x1b[31mtext'* ]] || { echo "$output"; return 1; }
    [[ "$output" != *$'\e'* ]]
    [ "$(cat "$Q/decisions/$ID.approve")" = "sha256 $(sha256sum < "$Q/held/$ID.json" | cut -d' ' -f1)" ]
    : > "$Q/decisions/$ID.release"
    export HOME="$T/agenthome"; mkdir -p "$HOME"
    rm "$Q/held/$ID.json"           # the worker found it changed after the approval
    echo "{\"ts\":\"x\",\"user\":\"agent-web\",\"id\":\"$ID\",\"stage\":\"check\",\"result\":\"changed after alice approved it; not researched\",\"exit\":12}" >> "$Q/log/agent-web/stages.jsonl"
    run "$O" web retry "$ID"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -e "$Q/decisions/$ID.approve" ]; [ -e "$Q/decisions/$ID.release" ]
}

@test "agent web ls and show never hang on a FIFO or follow a link an agent planted" {
    op_stubs; web_queue
    req "$ID" q
    I2=20261021T120001Z-bbbbbb; mkfifo "$Q/requests/$I2.json"
    echo "alice's secret" > "$T/alicefile"
    ln -s "$T/alicefile" "$Q/answers/$ID.md"
    run timeout 10 "$O" web ls --all
    [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
    [[ "$output" == *"$I2"*"(unreadable request)"* ]]
    run timeout 10 "$O" web show "$ID"
    [ "$status" -eq 0 ]; [[ "$output" != *"alice's secret"* ]]; [[ "$output" == *"(not a plain file)"* ]]
    rm "$Q/answers/$ID.md"; mkdir "$Q/quarantine/x"; ln -s "$Q/quarantine/x" "$Q/quarantine/$ID"; echo "alice's secret" > "$Q/quarantine/x/findings.json"
    run timeout 10 "$O" web show "$ID"
    [[ "$output" != *"alice's secret"* ]]
    run "$O" web show "../$ID"; [ "$status" -ne 0 ]; [[ "$output" == *"not an id"* ]]
}

@test "agent web ls: the gate's failures show too" {
    op_stubs; web_queue
    req "$ID" q
    echo "{\"ts\":\"x\",\"user\":\"agent-web\",\"id\":\"$ID\",\"stage\":\"publish\",\"result\":\"published\",\"exit\":0}" >> "$Q/log/agent-web/stages.jsonl"
    mkdir -p "$Q/log/agent-guard"
    echo "{\"ts\":\"x\",\"user\":\"agent-guard\",\"id\":\"$ID\",\"stage\":\"scan\",\"result\":\"failed, gave up\",\"exit\":2}" >> "$Q/log/agent-guard/stages.jsonl"
    run "$O" web ls --all; [[ "$output" == *"gate failed (scan: failed, gave up)"* ]] || { echo "$output"; return 1; }
    mkdir "$Q/quarantine/$ID"
    echo "{\"ts\":\"x\",\"user\":\"agent-guard\",\"id\":\"$ID\",\"stage\":\"release\",\"result\":\"alice's release failed, gave up\",\"exit\":2}" >> "$Q/log/agent-guard/stages.jsonl"
    run "$O" web ls --all; [[ "$output" == *"quarantined, release failed"* ]] || { echo "$output"; return 1; }
}

@test "agent web <name> attaches only to a running session; agent web new starts one; bad names and agent attach web refused" {
    op_stubs; web_queue
    REMOTE_OUT="" run "$O" web stauts
    [ "$status" -ne 0 ]; [[ "$output" == *"no agent-web session stauts is running (start one: agent web new stauts)"* ]]
    if grep -q "start agent-web-session" "$LOG"; then echo "a typo started a session"; return 1; fi
    REMOTE_OUT="" run "$O" web new research2
    grep -q "agent-web@ .*start agent-web-session@research2.service" "$LOG"
    run "$O" web new '../x'; [ "$status" -ne 0 ]
    run "$O" web 'a;b'; [ "$status" -ne 0 ]
    : > "$LOG"
    REMOTE_OUT="agent-web-session@main.service loaded active running x" run "$O" web restart
    grep -q "agent-web@ .*restart agent-web-session@main.service" "$LOG"
    if grep -q " agent@ .*restart" "$LOG"; then echo "restart reached agent's manager"; return 1; fi
    REMOTE_OUT="" run "$O" attach web; [ "$status" -ne 0 ]; [[ "$output" == *"agent web"* ]]
}

@test "agent web approve shows the request with everything outside ASCII escaped (nothing hidden); retry refuses what isn't failed" {
    op_stubs; web_queue
    req "$ID" q
    printf '{"question": "vega\\u009b10;10m qzx.io and \\u202ereversed"}' > "$Q/held/$ID.json"
    run "$O" web approve "$ID"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *'\u009b10;10m qzx.io'* && "$output" == *'\u202ereversed'* ]] || { echo "$output"; return 1; }
    rm "$Q/decisions/$ID.approve"
    run "$O" web retry "$ID"; [ "$status" -ne 0 ]; [[ "$output" == *"is held: nothing to retry"* ]]
    : > "$Q/decisions/$ID.reject"
    run "$O" web retry "$ID"; [ "$status" -ne 0 ]; [ -e "$Q/decisions/$ID.reject" ]
}

@test "every unit list agent asks for is untruncated (--full): the remote side has a terminal, systemctl would cut names" {
    n=$(grep -c 'octl list-units' "$REPO/agents/operator")
    [ "$n" -ge 3 ]
    [ "$(grep 'octl list-units' "$REPO/agents/operator" | grep -c -- ' --full ')" = "$n" ] || { grep 'octl list-units' "$REPO/agents/operator"; return 1; }
}

@test "the site env names the operator's uid: the workers and the relay take only its files where it writes" {
    grep -qxE 'AGENTS_OPERATOR_UID=[1-9][0-9]*' "$RENDER/etc/claude-airlock/agents/agents.env" || { grep OPERATOR "$RENDER/etc/claude-airlock/agents/agents.env"; return 1; }
    grep -qx 'AGENTS_AGENT_UID=1100' "$RENDER/etc/claude-airlock/agents/agents.env"
}
