#!/usr/bin/env bats
# The agents toolkit, second half of agents.bats (split so each file stays under the per-file
# test timeout; the same fake root and stubs, from agents-helper.bash): the review fixes
# (ownership, cron/at, nft reloads, image dirs, the stage log), the toolkit record, web ls,
# completion, and the audit store.

load agents-helper

# ---- review fixes: ownership, cron/at, nft reloads, image dirs, the FIFO stage log ----------

@test "a file it would write that isn't its own is refused, never overwritten; nothing changes" {
    mkdir -p "$R/usr/local/bin"; echo '#!/bin/sh' > "$R/usr/local/bin/agent"      # someone else's tool
    run "$P" --confirm
    [ "$status" -ne 0 ]; [[ "$output" == *"paused, nothing changed"*"aren't its own"*"/usr/local/bin/agent"* ]] || { echo "$output"; return 1; }
    [ "$(cat "$R/usr/local/bin/agent")" = '#!/bin/sh' ]; [ ! -s "$LOG" ]
    # its own (its header) is fine to replace
    printf '#!/bin/sh\n# Rendered by airlock-agents-apply: old\n' > "$R/usr/local/bin/agent"
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -q 'exec /usr/local/lib/airlock-agents/operator' "$R/usr/local/bin/agent"
}

@test "another drop-in for an agent user's manager or slice is refused (it could override the sandbox)" {
    mkdir -p "$R/etc/systemd/system/user@1101.service.d"; echo '[Service]' > "$R/etc/systemd/system/user@1101.service.d/10-old.conf"
    run "$P"
    [ "$status" -ne 0 ]; [[ "$output" == *"/etc/systemd/system/user@1101.service.d/10-old.conf"* ]]
    [ ! -s "$LOG" ]
}

@test "an existing directory keeps its mode; a missing one is made 0755" {
    mkdir -p "$R/etc/polkit-1/rules.d"; chmod 0750 "$R/etc/polkit-1/rules.d"
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(/usr/bin/stat -c %a "$R/etc/polkit-1/rules.d")" = 750 ]
    [ "$(/usr/bin/stat -c %a "$R/etc/tmpfiles.d")" = 755 ]
}

@test "cron and at: an existing deny list gets each agent user once; none is created; an allow list naming one is refused" {
    run "$P" --confirm
    [ ! -e "$R/etc/cron.deny" ]         # never created (at would open to everyone)
    [ ! -e "$R/etc/at.deny" ]
    : > "$R/etc/cron.deny"; : > "$R/etc/at.deny"
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    for f in cron at; do [ "$(sort "$R/etc/$f.deny" | tr '\n' ' ')" = "agent agent-guard agent-web " ]; done
    run "$P" --confirm
    for f in cron at; do [ "$(wc -l < "$R/etc/$f.deny")" = 3 ]; done
    echo agent-web > "$R/etc/cron.allow"
    run "$P" --confirm
    [ "$status" -ne 0 ]; [[ "$output" == *"/etc/cron.allow names agent-web"* ]] || { echo "$output"; return 1; }
}

@test "the nft file alone changing restarts its unit; the live table must hold every user's drop" {
    NFT_LOADED=1 run "$P" --confirm
    : > "$LOG"
    sed -i 's/subuid 1300000/subuid 1500000/' "$E/agents.conf"
    sed -i 's/^agent-guard:1300000:/agent-guard:1500000:/' "$R/etc/subuid" "$R/etc/subgid"
    NFT_LOADED=1 run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx 'systemctl restart airlock-agents-nft.service' "$LOG" || { echo "not restarted: $(cat "$LOG")"; return 1; }
    # and with it unchanged, the live table holding every drop is ok, a table missing one is not
    NFT_LOADED=1 run "$P" --check
    [[ "$output" == *"ok   the agents' nftables table is loaded with every user's drop"* ]] || { echo "$output"; return 1; }
    # the live table, apart from the installed file: guard's drop rule gone, its log rule still there
    grep -v '1500000.* counter drop' "$R/etc/airlock-agents.nft" > "$T/live.nft"
    NFT_LIVE="$T/live.nft" NFT_LOADED=1 run "$P" --check
    [[ "$output" == *"would: enable and (re)start airlock-agents-nft.service"* ]] || { echo "$output"; return 1; }
    cp "$R/etc/airlock-agents.nft" "$T/live.nft"
    NFT_LIVE="$T/live.nft" NFT_LOADED=1 run "$P" --check
    [[ "$output" == *"ok   the agents' nftables table is loaded with every user's drop"* ]]
    u="$RENDER/etc/systemd/system/airlock-agents-nft.service"
    grep -qx 'ReloadPropagatedFrom=nftables.service' "$u"
    grep -qx 'ExecReload=/usr/sbin/nft -f /etc/airlock-agents.nft' "$u"
    grep -qx 'Before=user@1100.service user@1101.service user@1102.service ' "$u"
}

@test "/var/lib/<user> that is a link or holds a non-file image is refused before anything changes" {
    mkdir -p "$R/var/lib" "$T/elsewhere"; ln -s "$T/elsewhere" "$R/var/lib/agent-web"
    run "$P" --confirm
    [ "$status" -ne 0 ]; [[ "$output" == *"/var/lib/agent-web is not a plain directory"* ]]
    [ ! -s "$LOG" ]
}

@test "the queue's lib/ holds only what is rendered: anything else pauses the rollout, untouched" {
    fake_queue_state
    echo stale > "$R/srv/agent-web/lib/old_tool.py"
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"/srv/agent-web/lib/old_tool.py is not the toolkit's"* ]] || { echo "$output"; return 1; }
    [ -f "$R/srv/agent-web/lib/old_tool.py" ]
}

@test "an own file changed or removed by hand since apply installed it pauses the rollout; a site change is installed" {
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    run "$P" --confirm; [ "$status" -eq 0 ]                         # converged
    echo "# local edit" >> "$R/etc/profile.d/airlock-agents.sh"
    rm "$R/etc/systemd/system/home-agent\x2dguard.mount"
    run "$P" --confirm
    [ "$status" -eq 1 ]
    [[ "$output" == *"/etc/profile.d/airlock-agents.sh was changed since apply installed it"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"home-agent\x2dguard.mount was removed since apply installed it"* ]]
    grep -q "local edit" "$R/etc/profile.d/airlock-agents.sh"              # left as found
}

# site_ruleset: a live ruleset as `nft -n list ruleset` prints it, the site's own output chain
# dropping each agent user (and, as on a host, the toolkit's own table too)
site_ruleset() {
    export NFT_RULESET="$T/ruleset"
    cat > "$NFT_RULESET" <<'EOF'
table inet filter {
	chain input {
		type filter hook input priority filter; policy drop;
	}
	chain output {
		type filter hook output priority filter; policy accept;
		meta skuid { 1100, 1100000-1165535 } limit rate 10/minute burst 20 packets log prefix "site-drop: " level info
		meta skuid { 1100, 1100000-1165535 } counter packets 0 bytes 0 drop comment "agent"
		meta skuid { 1101, 1200000-1265535 } counter packets 3 bytes 180 drop comment "agent-web"
		meta skuid { 1102, 1300000-1365535 } counter packets 0 bytes 0 drop comment "agent-guard"
	}
}
EOF
}

@test "a part managed elsewhere is never written, and its own copy is withdrawn" {
    run "$P" --confirm; [ "$status" -eq 0 ]
    [ -f "$R/etc/airlock-agents.nft" ]; [ -f "$R/etc/profile.d/airlock-agents.sh" ]
    printf 'external nftables profile\n' >> "$E/agents.conf"
    : > "$LOG"
    site_ruleset
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -e "$R/etc/airlock-agents.nft" ]; [ ! -e "$R/etc/profile.d/airlock-agents.sh" ]
    grep -qx 'systemctl disable --now airlock-agents-nft.service' "$LOG"
    [[ "$output" == *"nftables is managed elsewhere"* ]]
    # --render still shows what the site must provide
    "$P" --render "$T/r2" >/dev/null
    [ -f "$T/r2/external/etc/airlock-agents.nft" ]
    [ ! -e "$T/r2/etc/airlock-agents.nft" ]
    # and a file of the site's own at one of those paths is left alone
    echo '# the site' > "$R/etc/profile.d/airlock-agents.sh"
    run "$P" --confirm; [ "$status" -eq 0 ]
    [ "$(cat "$R/etc/profile.d/airlock-agents.sh")" = '# the site' ]
}

@test "accept: a finding the operator accepts no longer pauses; unknown ones are refused" {
    mkdir -p "$R/etc/systemd/system/user@.service.d"; : > "$R/etc/systemd/system/user@.service.d/90-site.conf"
    run "$P"; [ "$status" -eq 1 ]
    printf 'accept generic-dropins\n' >> "$E/agents.conf"
    run "$P"; [[ "$output" != *"paused"* ]] || { echo "$output"; return 1; }
    printf 'accept everything\n' >> "$E/agents.conf"
    run "$P"; [ "$status" -ne 0 ]; [[ "$output" == *"unknown accept 'everything'"* ]]
}

@test "a user's missing claude-airlock config is written from the default; an existing one is kept" {
    rm "$E/agent-guard.conf"
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx 'AIRLOCK_EGRESS_PROXY=/run/airlock-envoy/agent-guard/agent-guard-anthropic.sock' "$E/agent-guard.conf"
    # an agent config of the site's that doesn't mount the agent's queue dirs pauses the rollout, unchanged
    echo "# mine" > "$E/agent.conf"
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"paused, nothing changed"*"agent.conf doesn't mount agent's queue directories"* ]]
    [ "$(cat "$E/agent.conf")" = "# mine" ]
    # so does one from before boxes had dirs of their own: the queue itself, the operator's paste dir
    printf '%s\n' 'AIRLOCK_EXTRA_MOUNTS="/srv/agent-web/requests:rw /srv/agent-web/answers:ro /srv/agent-web/lib:ro"' > "$E/agent.conf"
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"AIRLOCK_EXTRA_MOUNTS=\"/srv/agent-web/box/agent/requests:rw /srv/agent-web/box/agent/answers:ro /srv/agent-web/lib:ro\""* ]] || { echo "$output"; return 1; }
    new='AIRLOCK_EXTRA_MOUNTS="/srv/agent-web/box/agent/requests:rw /srv/agent-web/box/agent/answers:ro /srv/agent-web/lib:ro"'
    # ...and one moved only in part: any line still naming the queue itself or alice's paste dir
    for old in 'AIRLOCK_PASTE_DIR=/srv/agent-inbox/pastes' 'export AIRLOCK_PASTE_DIR="/srv/agent-inbox/pastes"' '  AIRLOCK_PASTE_DIR=/srv/agent-inbox/pastes/' \
               'AIRLOCK_EXTRA_MOUNTS="/srv/agent-web/box/agent/requests:rw /srv/agent-web/answers:ro /srv/agent-web/lib:ro"' \
               'AIRLOCK_EXTRA_MOUNTS="$AIRLOCK_EXTRA_MOUNTS /srv/agent-web/requests:rw"' 'AIRLOCK_EXTRA_MOUNTS="/srv/agent-inbox/pastes:ro"' \
               'AIRLOCK_EXTRA_MOUNTS="/srv/agent-web/log/agent-web:ro"' \
               "$(printf 'AIRLOCK_EXTRA_MOUNTS="$AIRLOCK_EXTRA_MOUNTS\n\t/srv/agent-web/answers:ro"')" \
               "$(printf 'AIRLOCK_EXTRA_MOUNTS="$AIRLOCK_EXTRA_MOUNTS\t/srv/agent-web/requests:rw"')" \
               'AIRLOCK_PASTE_DIR=/srv/agent-inbox/pastes; true' 'AIRLOCK_PASTE_DIR=$(echo /srv/agent-inbox/pastes)' \
               'AIRLOCK_PASTE_DIR=/srv/agent-inbox/pastes # the old one' 'AIRLOCK_PASTE_DIR=${X:-/srv/agent-inbox/pastes}'; do
        printf '%s\n' "$new" "$old" > "$E/agent.conf"
        run "$P" --confirm
        [ "$status" -eq 1 ] && [[ "$output" == *"paused, nothing changed"*"which agent's boxes no longer mount"*"AIRLOCK_PASTE_DIR=/srv/agent-inbox/box/pastes"* ]] || { echo "$old: $output"; return 1; }
    done
    # the new layout alone goes through, the old paths in comments or as part of the new ones too
    printf '%s\n' "$new" 'AIRLOCK_PASTE_DIR=/srv/agent-inbox/box/pastes   # not /srv/agent-inbox/pastes any more' \
        '# was: AIRLOCK_PASTE_DIR=/srv/agent-inbox/pastes' '  # /srv/agent-web/requests:rw' \
        'AIRLOCK_BOX_CLAUDE_EXTRA=/srv/agent-inbox/pastes-notes.md' 'X=/data/srv/agent-web/requests-old' > "$E/agent.conf"
    run "$P" --confirm
    [[ "$output" != *"paused"* ]] || { echo "$output"; return 1; }
}

@test "a command name that shadows a system tool is refused" {
    mkdir -p "$R/usr/bin"; : > "$R/usr/bin/agent"
    run "$P"
    [ "$status" -ne 0 ]; [[ "$output" == *"would shadow /usr/bin/agent"* ]]
}

@test "web ls never hangs on a FIFO a worker user left as its stage log" {
    op_stubs; web_queue
    req 20261021T120001Z-aaaaa1 "a question"
    mkdir -p "$Q/log/agent-web"; mkfifo "$Q/log/agent-web/stages.jsonl"
    run timeout 10 "$O" web ls --all
    [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
    [[ "$output" == *"20261021T120001Z-aaaaa1  queued"* ]]
}

@test "a deny file without a final newline keeps its last entry; the agents are each on a line of their own" {
    printf 'olduser' > "$R/etc/cron.deny"
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(cat "$R/etc/cron.deny")" = "$(printf 'olduser\nagent\nagent-web\nagent-guard')" ]
}

@test "the queue, its lib/ or the inbox as a link is refused before anything is written there" {
    mkdir -p "$R/srv" "$T/victim"; echo keep > "$T/victim/keep.txt"
    ln -s "$T/victim" "$R/srv/agent-web"
    run "$P" --confirm
    [ "$status" -ne 0 ]; [[ "$output" == *"/srv/agent-web is not a plain directory"* ]]
    [ -f "$T/victim/keep.txt" ]; [ "$(ls "$T/victim")" = keep.txt ]
    rm "$R/srv/agent-web"; mkdir -p "$R/srv/agent-web"; ln -s "$T/victim" "$R/srv/agent-web/lib"
    run "$P" --confirm
    [ "$status" -ne 0 ]; [[ "$output" == *"/srv/agent-web/lib is not a plain directory"* ]]
    [ "$(ls "$T/victim")" = keep.txt ]
}

@test "/var/lib/<user> holding anything but the image is refused (another program's state)" {
    mkdir -p "$R/var/lib/agent-guard"; : > "$R/var/lib/agent-guard/state.db"
    run "$P"
    [ "$status" -ne 0 ]; [[ "$output" == *"/var/lib/agent-guard holds more than a home image"* ]]
}

@test "a unit file replacing an agent's manager or slice is refused; generic drop-ins are named" {
    mkdir -p "$R/etc/systemd/system/user@.service.d"; : > "$R/etc/systemd/system/user@.service.d/90-site.conf"
    run "$P"
    [ "$status" -eq 1 ]; [[ "$output" == *"/etc/systemd/system/user@.service.d/90-site.conf applies to every user's manager"* ]] || { echo "$output"; return 1; }
    rm "$R/etc/systemd/system/user@.service.d/90-site.conf"
    : > "$R/etc/systemd/system/user@1101.service"
    run "$P"
    [ "$status" -ne 0 ]; [[ "$output" == *"/etc/systemd/system/user@1101.service replaces the system's unit"* ]]
}

@test "the toolkit's checksums: recorded without listing themselves; a fresh install passes, a changed file pauses" {
    mkdir -p "$R/usr/local/lib/airlock-agents" "$R/usr/local/share/airlock-agents/box" "$R/usr/local/sbin"
    cp "$REPO/agents/operator" "$R/usr/local/lib/airlock-agents/operator"
    cp "$REPO/agents/box/web.py" "$R/usr/local/share/airlock-agents/box/web.py"
    cp "$REPO/agents/airlock-agents-apply" "$R/usr/local/sbin/airlock-agents-apply"
    run "$P" --record-toolkit
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    run "$P" --record-toolkit                                   # a reinstall: the old list is there now
    s="$R/usr/local/share/airlock-agents/TOOLKIT.sha256"
    grep -q "  /usr/local/share/airlock-agents/box/web.py$" "$s" && grep -q "  /usr/local/sbin/airlock-agents-apply$" "$s"
    run grep -c 'TOOLKIT' "$s"; [ "$output" = 0 ]
    grep -q '  /usr/local/lib/airlock-agents/operator$' "$s"
    run "$P"
    [[ "$output" != *"toolkit files differ"* ]] || { echo "$output"; return 1; }
    echo '# changed' >> "$R/usr/local/lib/airlock-agents/operator"
    run "$P"
    [ "$status" -eq 1 ]; [[ "$output" == *"toolkit files differ from the install"*"operator"* ]]
}

@test "runsc: missing is a note, never a pause; one others can write pauses, with runsc off too; off notes nothing" {
    run "$P"
    [[ "$output" == *"note: no /usr/local/bin/runsc yet (sudo update-runsc installs it)"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"runsc must be"* ]] || { echo "$output"; return 1; }
    mkdir -p "$R/usr/local/bin"; printf '#!/bin/sh\n' > "$R/usr/local/bin/runsc"
    chmod 0775 "$R/usr/local/bin/runsc"
    run "$P"
    [ "$status" -eq 1 ]; [[ "$output" == *"paused, nothing changed"*"/usr/local/bin/runsc must be a regular file owned by root"* ]] || { echo "$output"; return 1; }
    chmod 0755 "$R/usr/local/bin/runsc"
    run "$P"
    [[ "$output" != *"runsc"* ]] || { echo "$output"; return 1; }
    rm "$R/usr/local/bin/runsc"; ln -s /bin/true "$R/usr/local/bin/runsc"
    run "$P"
    [ "$status" -eq 1 ]; [[ "$output" == *"/usr/local/bin/runsc must be a regular file"* ]] || { echo "$output"; return 1; }
    printf 'runsc off\n' >> "$E/agents.conf"
    run "$P"
    [ "$status" -eq 1 ]; [[ "$output" == *"/usr/local/bin/runsc must be a regular file"* ]] || { echo "$output"; return 1; }
    rm "$R/usr/local/bin/runsc"
    run "$P"
    [[ "$output" != *"runsc"* ]] || { echo "$output"; return 1; }
    sed -i 's/^runsc off$/external runsc/' "$E/agents.conf"
    run "$P"
    [[ "$output" == *"note: runsc is managed elsewhere (external runsc), but there is no /usr/local/bin/runsc"* ]] || { echo "$output"; return 1; }
}

@test "the toolkit record lists update-runsc when it is installed" {
    mkdir -p "$R/usr/local/share/airlock-agents" "$R/usr/local/lib/airlock-agents" "$R/usr/local/sbin"
    cp "$REPO/agents/airlock-agents-apply" "$R/usr/local/sbin/airlock-agents-apply"
    run "$P" --record-toolkit
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    ! grep -q 'update-runsc' "$R/usr/local/share/airlock-agents/TOOLKIT.sha256" || return 1
    cp "$REPO/bin/update-runsc" "$R/usr/local/sbin/update-runsc"
    run "$P" --record-toolkit
    grep -q "^$(sha256sum < "$REPO/bin/update-runsc" | cut -d' ' -f1)  /usr/local/sbin/update-runsc$" "$R/usr/local/share/airlock-agents/TOOLKIT.sha256"
    echo '# changed' >> "$R/usr/local/sbin/update-runsc"
    run "$P"
    [ "$status" -eq 1 ]; [[ "$output" == *"toolkit files differ from the install"*"update-runsc"* ]] || { echo "$output"; return 1; }
}

@test "the toolkit record lists update-victorialogs when it is installed" {
    mkdir -p "$R/usr/local/share/airlock-agents" "$R/usr/local/lib/airlock-agents" "$R/usr/local/sbin"
    cp "$REPO/agents/airlock-agents-apply" "$R/usr/local/sbin/airlock-agents-apply"
    cp "$REPO/bin/update-victorialogs" "$R/usr/local/sbin/update-victorialogs"
    run "$P" --record-toolkit
    grep -q "^$(sha256sum < "$REPO/bin/update-victorialogs" | cut -d' ' -f1)  /usr/local/sbin/update-victorialogs$" "$R/usr/local/share/airlock-agents/TOOLKIT.sha256"
    echo '# changed' >> "$R/usr/local/sbin/update-victorialogs"
    run "$P"
    [ "$status" -eq 1 ]; [[ "$output" == *"toolkit files differ from the install"*"update-victorialogs"* ]] || { echo "$output"; return 1; }
}

@test "external nftables: the toolkit's own table, or a drop outside an output chain, is not the site's drop" {
    printf 'external nftables\n' >> "$E/agents.conf"
    export NFT_RULESET="$T/ruleset"
    # only the toolkit's own table (still loaded from before)
    { echo 'table inet airlock-agents {'; echo '	chain output {'; echo '		type filter hook output priority filter; policy accept;'
      echo '		meta skuid { 1100, 1100000-1165535 } counter packets 0 bytes 0 drop'; echo '	}'; echo '}'; } > "$NFT_RULESET"
    run "$P"
    [ "$status" -eq 1 ]; [[ "$output" == *"chain drops agent (uid 1100"* ]] || { echo "$output"; return 1; }
    # a drop in a chain no hook reaches
    { echo 'table inet filter {'; echo '	chain spare {'; echo '		meta skuid { 1100, 1100000-1165535 } counter packets 0 bytes 0 drop'; echo '	}'; echo '}'; } > "$NFT_RULESET"
    run "$P"
    [ "$status" -eq 1 ]; [[ "$output" == *"chain drops agent (uid 1100"* ]]
    # an output chain, but: an ip table (IPv6 gets through), an accept or jump before the drop, a dormant table
    out() { printf 'table %s filter {\n%b\tchain output {\n\t\ttype filter hook output priority filter; policy accept;\n%b\t\tmeta skuid { 1100, 1100000-1165535 } counter packets 0 bytes 0 drop\n\t}\n}\n' "$1" "$2" "$3" > "$NFT_RULESET"; }
    for c in "ip||" "inet||\t\toifname \"lo\" accept\n" "inet||\t\tct state established,related accept\n" "inet||\t\tlog prefix \" comment \" accept\n" "inet||\t\tjump site\n" "inet||\t\tqueue num 0 bypass\n" "inet|\tflags dormant\n|"; do
        IFS='|' read -r fam fl pre <<< "$c"
        out "$fam" "$fl" "$pre"
        run "$P"
        [ "$status" -eq 1 ] && [[ "$output" == *"chain drops agent (uid 1100"* ]] || { echo "counted ($c): $(cat "$NFT_RULESET")"; return 1; }
    done
    # a match in front of the uid narrows the drop: not counted
    for pre in 'oifname "eth0" ' 'ip daddr 8.8.8.8 ' 'limit rate 1/minute '; do
        printf 'table inet filter {\n\tchain output {\n\t\ttype filter hook output priority filter; policy accept;\n\t\t%smeta skuid { 1100, 1100000-1165535 } counter packets 0 bytes 0 drop\n\t}\n}\n' "$pre" > "$NFT_RULESET"
        run "$P"
        [ "$status" -eq 1 ] && [[ "$output" == *"chain drops agent (uid 1100"* ]] || { echo "counted: $pre"; return 1; }
    done
    # the same in a working inet table counts (a log rule before it is fine, whatever its comment says)
    out inet "" '\t\tmeta skuid 1100 log prefix "x" comment "log, then accept nothing"\n'
    run "$P"
    [[ "$output" != *"chain drops agent (uid 1100"* ]] || { echo "$output"; return 1; }
}

@test "external: a site's own copy at a part's path is never removed, even where the toolkit's copy was" {
    run "$P" --confirm; [ "$status" -eq 0 ]
    printf 'external nftables\n' >> "$E/agents.conf"; site_ruleset
    "$P" --render "$T/r3" >/dev/null
    cp "$T/r3/external/etc/airlock-agents.nft" "$R/etc/airlock-agents.nft"     # the site installs the rendered copy
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -f "$R/etc/airlock-agents.nft" ]; grep -q 'for the site to install and keep' "$R/etc/airlock-agents.nft"
    run "$P" --confirm; [ "$status" -eq 0 ]; [ -f "$R/etc/airlock-agents.nft" ]
}

@test "external nftables: the rendered copy, loaded as the site's only firewall, passes the check" {
    printf 'external nftables\n' >> "$E/agents.conf"
    "$P" --render "$T/r4" >/dev/null
    export NFT_RULESET="$T/ruleset"
    # roughly as nft lists it: the table block of the file, with counters
    sed -n '/^table .* {$/,/^}$/p' "$T/r4/external/etc/airlock-agents.nft" | sed 's/counter drop/counter packets 0 bytes 0 drop/' > "$NFT_RULESET"
    grep -q '^table inet airlock-agents-site {' "$NFT_RULESET"
    run grep -c 'table inet airlock-agents ' "$T/r4/external/etc/airlock-agents.nft"; [ "$output" = 0 ]
    run "$P"
    [[ "$output" != *"chain drops"* ]] || { echo "$output"; cat "$NFT_RULESET"; return 1; }
}

@test "a run that stops before its reloads leaves them pending; the next run does them" {
    cat > "$T/bin/systemctl" <<'S'
#!/bin/bash
case "$1" in is-enabled|is-active) [ -n "${NFT_LOADED:-}" ]; exit ;; esac
echo "systemctl $*" >> "$LOG"
[ "$1" = daemon-reload ] && [ -n "${FAIL_RELOAD:-}" ] && exit 1
exit 0
S
    FAIL_RELOAD=1 run "$P" --confirm
    [ "$status" -ne 0 ]
    grep -qx reload "$E/.pending" && grep -qx nft "$E/.pending" && grep -qx user-units "$E/.pending" || { cat "$E/.pending"; return 1; }
    : > "$LOG"
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx 'systemctl daemon-reload' "$LOG"
    grep -q 'systemctl restart airlock-agents-nft.service' "$LOG"
    [ ! -e "$E/.pending" ]
    # a dry run neither records nor clears
    run "$P"; [ ! -e "$E/.pending" ]
}

@test "a running manager that hasn't read the changed user units: every run says to reload, --check fails, until it has" {
    run "$P" --confirm; [ "$status" -eq 0 ]
    [[ "$output" == *"next: agent reload (the agents' user units changed), then agent update"* ]] || { echo "$output"; return 1; }
    # the managers run, each with a session or worker loaded; UNREAD: those holding old units
    cat > "$T/bin/systemctl" <<'S'
#!/bin/bash
if [ "$1" = --user ]; then
    case "$4" in
        is-active) exit 0 ;;
        list-units) echo "${3%@}-session@k8s.main.service loaded active running x" ;;
        show) case " ${UNREAD:-} " in *" ${3%@} "*) echo yes ;; *) echo no ;; esac ;;
        *) echo "systemctl $*" >> "$LOG" ;;
    esac
    exit 0
fi
case "$1" in is-enabled) [ -n "${NFT_LOADED:-}" ]; exit ;; is-active) case "$3" in user@*) exit 0 ;; esac; [ -n "${NFT_LOADED:-}" ]; exit ;; esac
echo "systemctl $*" >> "$LOG"
S
    for i in 1 2; do
        UNREAD="agent agent-guard" run "$P" --confirm
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [[ "$output" == *"next: agent reload (the user managers of agent agent-guard haven't read the agents' changed user units yet)"* ]] || { echo "$output"; return 1; }
    done
    # --check: said even when other drift ends the run first (a converged run then fails on it alone)
    UNREAD=agent-web run "$P" --check
    [ "$status" -eq 1 ] && [[ "$output" == *"of agent-web haven't read"* ]] || { echo "$output"; return 1; }
    run "$P" --check
    [[ "$output" != *"next:"* ]] || { echo "$output"; return 1; }
}

@test "clean(): NUL or a bidi control can't split a C1 or ESC sequence past the filter" {
    eval "$(sed -n '/^clean() {/,/^}/p' "$REPO/agents/operator")"
    out="$(printf 'a\xc2\x00\x9b31mb \x1b\xe2\x80\x8e[2Jc \xc2\xe2\x81\xa6\x9d52;c;x\x07d\n' | clean)"
    [ "$out" = "ab c d" ] || { printf '%s' "$out" | od -c; return 1; }
    # nor can a control between the bytes of a bidi control rebuild it
    out="$(printf 'x\xe2\x80\xc2\x9b\xaeevil\n' | clean)"
    [ "$out" = "xevil" ] || { printf '%s' "$out" | od -c; return 1; }
}

@test "external polkit: a rule of the site's must grant the operator a shell as each user; the toolkit's own doesn't count" {
    printf 'external polkit\n' >> "$E/agents.conf"
    run "$P"
    [ "$status" -eq 1 ]; [[ "$output" == *"no rule lets alice open a host shell as agent"* ]]
    mkdir -p "$R/etc/polkit-1/rules.d"
    printf 'polkit.addRule(function(action, subject) { if (action.id == "org.freedesktop.machine1.host-shell" && subject.user == "alice" && ["agent", "agent-web", "agent-guard"].indexOf(action.lookup("user")) >= 0) return polkit.Result.YES; });\n' > "$R/etc/polkit-1/rules.d/50-airlock-agents.rules"
    run "$P"                                                         # the site's own, at the toolkit's path: counted
    [[ "$output" != *"no rule lets alice"* ]] || { echo "$output"; return 1; }
    mv "$R/etc/polkit-1/rules.d/50-airlock-agents.rules" "$R/etc/polkit-1/rules.d/40-site.rules"
    run "$P"
    [[ "$output" != *"no rule lets alice"* ]] || { echo "$output"; return 1; }
}

@test "external polkit: the toolkit's own installed rule is never the site's grant" {
    run "$P" --confirm; [ "$status" -eq 0 ]
    [ -f "$R/etc/polkit-1/rules.d/50-airlock-agents.rules" ]
    printf 'external polkit\n' >> "$E/agents.conf"
    run "$P"
    [ "$status" -eq 1 ]; [[ "$output" == *"no rule lets alice open a host shell as agent"* ]] || { echo "$output"; return 1; }
}

@test "a user the last apply set up and agents.conf no longer has pauses (removing one is by hand)" {
    run "$P" --confirm; [ "$status" -eq 0 ]
    sed -i '/^web /d; /^guard /d' "$E/agents.conf"
    run "$P" --confirm
    [ "$status" -eq 1 ]; [[ "$output" == *"agent-web was set up by an earlier apply"* && "$output" == *"agent-guard was set up"* ]]
    # once the users are gone (removed by hand), the apply withdraws their files
    sed -i '/^agent-web:/d; /^agent-guard:/d' "$PASSWD"
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -e "$R/etc/systemd/user/agent-web-worker.service" ]
}

@test "a run that stops half-way leaves a true manifest: the rerun finishes without pausing on its own files" {
    chmod 0555 "$R/etc" 2>/dev/null; mkdir -p "$R/usr/local/bin"; chmod 0555 "$R/usr/local/bin"
    run "$P" --confirm                                                # dies at the first file it can't write
    chmod 0755 "$R/etc" "$R/usr/local/bin"
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    run "$P" --confirm; [ "$status" -eq 0 ]; [[ "$output" == *"nothing to change"* || "$output" == *"done"* ]]
}

@test "a lib file an earlier toolkit installed and this one doesn't ship is removed, not a pause" {
    fake_queue_state
    run "$P" --confirm; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    echo old > "$R/srv/agent-web/lib/old.py"
    echo "/srv/agent-web/lib/old.py $(sha256sum < "$R/srv/agent-web/lib/old.py" | cut -d' ' -f1)" >> "$E/.installed"
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -e "$R/srv/agent-web/lib/old.py" ]
}

@test "--render wants a new directory (it never writes into one that exists)" {
    mkdir -p "$T/r4/etc"; ln -s "$T/victim" "$T/r4/etc/claude-airlock"; mkdir -p "$T/victim"
    run "$P" --render "$T/r4"
    [ "$status" -ne 0 ]; [[ "$output" == *"wants a new directory"* ]]
    [ -z "$(ls -A "$T/victim")" ]
}

@test "clipboard on: the sessions' tmux passes Claude's copy on; off (the default) doesn't" {
    grep -q -- '-f /usr/local/share/airlock-agents/tmux.conf ' "$RENDER/etc/systemd/user/agent-session@.service"
    printf 'clipboard on\n' >> "$E/agents.conf"
    "$P" --render "$T/r5" >/dev/null
    grep -q -- '-f /usr/local/share/airlock-agents/tmux-clipboard.conf ' "$T/r5/etc/systemd/user/agent-session@.service"
    grep -q -- '-f /usr/local/share/airlock-agents/tmux-clipboard.conf ' "$T/r5/etc/systemd/user/agent-web-session@.service"
}

@test "subordinate ids that are someone's real id pause; so does a directory service until its ranges are checked" {
    echo "dom:x:1100005:1100005::/home/dom:/bin/bash" >> "$PASSWD"
    run "$P"
    [ "$status" -eq 1 ]; [[ "$output" == *"user dom has a uid inside agent's subordinate ids"* ]] || { echo "$output"; return 1; }
    : > "$PASSWD"
    mkdir -p "$R/etc/sssd"; : > "$R/etc/sssd/sssd.conf"
    run "$P"
    [ "$status" -eq 1 ]; [[ "$output" == *"users come from a directory service"* ]]
    rm "$R/etc/sssd/sssd.conf"
    printf 'passwd: files winbind\n' > "$R/etc/nsswitch.conf"
    run "$P"
    [ "$status" -eq 1 ]; [[ "$output" == *"users come from a directory service"* ]]
    printf 'passwd:sss files\n' > "$R/etc/nsswitch.conf"
    run "$P"
    [ "$status" -eq 1 ]; [[ "$output" == *"users come from a directory service"* ]]
    printf 'passwd: files systemd  # not sss\n' > "$R/etc/nsswitch.conf"
    run "$P"
    [[ "$output" != *"users come from a directory service"* ]] || { echo "$output"; return 1; }
    printf 'passwd: files ldap\n' > "$R/etc/nsswitch.conf"
    printf 'accept id-ranges\n' >> "$E/agents.conf"
    run "$P"
    [[ "$output" != *"users come from a directory service"* ]]
}

@test "the session unit: its start limit is in [Unit], where systemd reads it" {
    f="$RENDER/etc/systemd/user/agent-session@.service"
    sect="$(awk '/^\[/ { s = $0 } /^StartLimit(IntervalSec|Burst)=/ { print s ":" $0 }' "$f")"
    [ "$sect" = "$(printf '[Unit]:StartLimitIntervalSec=600\n[Unit]:StartLimitBurst=5')" ] || { echo "$sect"; return 1; }
}

@test "the workers: no start limit, and every timer run puts a failed queue watch back" {
    for u in agent-web agent-guard; do
        f="$RENDER/etc/systemd/user/$u-worker.service"
        grep -qx 'StartLimitIntervalSec=0' "$f"
        grep -qx "ExecStartPre=-/usr/bin/systemctl --user reset-failed $u-worker.path" "$f"
        grep -qx "ExecStartPre=-/usr/bin/systemctl --user --no-block start $u-worker.path" "$f"
    done
}

@test "a failed queue watch: --check reports it, --confirm resets and starts it, a running one is left alone" {
    run "$P" --confirm; [ "$status" -eq 0 ]
    # the managers run; agent-web's path unit failed, everything else of theirs is active
    cat > "$T/bin/systemctl" <<'S'
#!/bin/bash
if [ "$1" = --user ]; then
    [ "$4" = is-active ] && { [ "$3" = agent-web@ ] && [ "$6" = agent-web-worker.path ] && exit 3; exit 0; }
    case "$4" in list-units|show) exit 0 ;; esac   # read-only queries
    echo "systemctl $*" >> "$LOG"; exit 0
fi
case "$1" in is-enabled) [ -n "${NFT_LOADED:-}" ]; exit ;; is-active) case "$3" in user@*) exit 0 ;; esac; [ -n "${NFT_LOADED:-}" ]; exit ;; esac
echo "systemctl $*" >> "$LOG"
S
    : > "$LOG"
    run "$P" --check
    [ "$status" -eq 1 ] || { echo "$output"; return 1; }
    [[ "$output" == *"would: reset and start agent-web's agent-web-worker.path"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"ok   agent-guard: agent-guard-worker.path active"* ]]
    run grep -c -- '--user' "$LOG"; [ "$output" = 0 ]
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx 'systemctl --user -M agent-web@ reset-failed agent-web-worker.path' "$LOG"
    grep -qx 'systemctl --user -M agent-web@ start agent-web-worker.path' "$LOG"
    run grep -c "agent-guard@" "$LOG"; [ "$output" = 0 ] || { cat "$LOG"; return 1; }
}

@test "agent _complete: only well-formed session names and queue ids, states cleaned, filtered per verb" {
    op_stubs; web_queue
    REMOTE_OUT=$'agent-session@proj.main.service loaded active running a\nagent-session@ev;\$(x).y.service loaded active running b\nagent-session@o\e]52;c;eA==\ak.z.service loaded active running e\nagent-session@p2.review.service loaded inactive dead c\nagent-session@nodot.service loaded active running d' \
        run "$O" _complete sessions
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # checked raw: the names with an OSC in them, or ; and $(, are dropped, not cleaned into others
    [ "$output" = "$(printf 'proj.main\tactive/running\np2.review\tinactive/dead')" ] || { printf '%s' "$output" | od -c | head; return 1; }
    req 20261021T120001Z-aaaaa1 'held one';     : > "$Q/held/20261021T120001Z-aaaaa1.json"
    req 20261021T120002Z-aaaaa2 'answered one'; : > "$Q/answers/20261021T120002Z-aaaaa2.md"
    req 20261021T120003Z-aaaaa3 'quarantined';  mkdir "$Q/quarantine/20261021T120003Z-aaaaa3"
    mkdir -p "$Q/log/agent-guard"   # (the guard logs the quarantine, as guard-worker does)
    echo '{"ts":"x","user":"agent-guard","id":"20261021T120003Z-aaaaa3","stage":"release","result":"quarantined","exit":3}' >> "$Q/log/agent-guard/stages.jsonl"
    req 20261021T120004Z-aaaaa4 'gave up'
    echo '{"ts":"x","user":"agent-web","id":"20261021T120004Z-aaaaa4","stage":"check","result":"failed, gave up","exit":2}' >> "$Q/log/agent-web/stages.jsonl"
    printf '{}' > "$Q/requests/not-an-id.json"
    run "$O" _complete ids approve
    [ "$output" = "$(printf '20261021T120001Z-aaaaa1\theld')" ] || { echo "approve: $output"; return 1; }
    run "$O" _complete ids release
    [ "$output" = "$(printf '20261021T120003Z-aaaaa3\tquarantined')" ] || { echo "release: $output"; return 1; }
    run "$O" _complete ids retry
    [ "$output" = "$(printf '20261021T120004Z-aaaaa4\tfailed (check: failed, gave up)')" ] || { echo "retry: $output"; return 1; }
    run "$O" _complete ids show
    [ "$(printf '%s\n' "$output" | wc -l)" = 4 ]
    [ "$(printf '%s\n' "$output" | head -1 | cut -f1)" = 20261021T120004Z-aaaaa4 ]   # newest first
    [[ "$output" != *not-an-id* ]]
    run "$O" _complete nonsense
    [ "$status" -ne 0 ]
    # a flood of newer queued requests doesn't push the held one out of approve's 50
    for i in $(seq 10 69); do req "20991231T0000${i}Z-ffffff" flood; done
    run "$O" _complete ids approve
    [ "$output" = "$(printf '20261021T120001Z-aaaaa1\theld')" ] || { echo "approve after a flood: $output"; return 1; }
    run "$O" _complete ids show
    [ "$(printf '%s\n' "$output" | wc -l)" = 50 ]
    # a flood the size that once buried them (thousands of requests): retry and release still find
    # theirs, quickly (they come from the logs and quarantine/, not from requests/)
    for i in $(seq 1000 2999); do : > "$Q/requests/20991231T00${i}Z-ffffff.json"; done
    SECONDS=0
    run "$O" _complete ids retry
    [ "$output" = "$(printf '20261021T120004Z-aaaaa4\tfailed (check: failed, gave up)')" ] || { echo "retry after a flood: $output"; return 1; }
    [ "$SECONDS" -le 3 ] || { echo "retry took ${SECONDS}s"; return 1; }
    # release: not one whose release the guard gave up on (web release refuses it)
    mkdir -p "$Q/log/agent-guard"
    echo '{"ts":"x","user":"agent-guard","id":"20261021T120003Z-aaaaa3","stage":"release","result":"release failed, gave up","exit":2}' >> "$Q/log/agent-guard/stages.jsonl"
    run "$O" _complete ids release
    [ -z "$output" ] || { echo "release: $output"; return 1; }
    # an id's last stage line counts even when it doesn't fit the pattern (as web ls reads it)
    echo '{"ts":"x","user":"agent-web","id":"20261021T120004Z-aaaaa4","stage":"research","result":"Started"}' >> "$Q/log/agent-web/stages.jsonl"
    run "$O" _complete ids retry
    # (aaaaa4 no longer; aaaaa3, whose release failed above, is retryable now)
    [ "$output" = "$(printf '20261021T120003Z-aaaaa3\tquarantined, release failed (release: release failed, gave u')" ] || { echo "retry after an odd line: $output"; return 1; }
    [[ "$("$O" web ls --all)" == *"20261021T120004Z-aaaaa4  queued"* ]]
}

@test "agent _complete ids: a worker's own floods (a big stage log, junk in held/) neither bury the real ids nor stall a Tab" {
    op_stubs; web_queue
    req 20261021T120001Z-aaaaa1 held; : > "$Q/held/20261021T120001Z-aaaaa1.json"
    req 20261021T120004Z-aaaaa4 failed
    python3 - "$Q" <<'P'
import sys
q = sys.argv[1]
with open(q + "/log/agent-web/stages.jsonl", "w") as f:
    for i in range(100000):
        f.write('{"ts":"x","user":"agent-web","id":"20990101T%06dZ-ffffff","stage":"check","result":"failed, gave up","exit":2}\n' % i)
    # fields apart, and two ids on one line: read as last_stage reads them
    f.write('{"id":"20261021T120004Z-aaaaa4","user":"agent-web","stage":"check","result":"failed, gave up"}\n')
for i in range(20000):
    open(q + "/held/20990101T%06dZ-eeeeee.json" % i, "w").close()
# the guard's log: millions of tiny lines (no id on them: they must cost nothing)
import os
os.makedirs(q + "/log/agent-guard", exist_ok=True)
with open(q + "/log/agent-guard/stages.jsonl", "wb") as f:
    f.write(b"a\n" * 5000000)
P
    for v in approve retry show; do
        SECONDS=0; out="$("$O" _complete ids "$v")"
        [ "$SECONDS" -le 2 ] || { echo "$v took ${SECONDS}s"; return 1; }
        eval "out_$v=\$out"
    done
    [ "$out_approve" = "$(printf '20261021T120001Z-aaaaa1\theld')" ] || { echo "approve: $out_approve"; return 1; }
    [ "$out_retry" = "$(printf '20261021T120004Z-aaaaa4\tfailed (check: failed, gave up)')" ] || { echo "retry: $out_retry"; return 1; }
    # web ls, its rows (20000 of them here) formatted in one pass: seconds, not a process per row
    SECONDS=0; out="$("$O" web ls --all)"
    [ "$SECONDS" -le 20 ] || { echo "web ls --all took ${SECONDS}s"; return 1; }
    [[ "$out" == *"20261021T120004Z-aaaaa4  failed (check: failed, gave up)"* ]] || { echo "${out:0:500}"; return 1; }
    SECONDS=0; out="$("$O" ls)"; [ "$SECONDS" -le 20 ] || { echo "ls took ${SECONDS}s"; return 1; }
    for v in release; do SECONDS=0; "$O" _complete ids "$v" >/dev/null; [ "$SECONDS" -le 2 ] || { echo "$v took ${SECONDS}s"; return 1; }; done
}

@test "agent web ls: a stage line is read whole, in any locale (a byte before it can't leak into the state)" {
    op_stubs; web_queue
    req 20261021T120005Z-aaaaa5 q
    printf 'x gave up \xff{"id":"20261021T120005Z-aaaaa5","stage":"check","result":"ok"}\n' >> "$Q/log/agent-web/stages.jsonl"
    for l in C C.UTF-8; do
        out="$(LANG=$l LC_ALL=$l "$O" web ls --all)"
        [[ "$out" == *"20261021T120005Z-aaaaa5  researching (check: ok)"* ]] || { echo "$l: $out"; return 1; }
    done
    run "$O" _complete ids retry
    [ -z "$output" ]
}

# A stand-in operator command for the completion scripts: `agent _complete <what> [verb]` answers
# with fixed names.
# completion_copies: the completion scripts with their two fixed paths pointed at the test's
# (the root copies have no knob for them)
completion_copies() {
    for sh in zsh bash; do
        # (and the test's own uid trusted as an owner, beside root: the stand-in and $T are the test's)
        sed -e "s#/etc/claude-airlock/agents/agents.env#$T/c.env#" -e "s#/usr/local/lib/airlock-agents/operator#$T/clib/operator#" \
            -e "s#^\(typeset -g \)\{0,1\}_airlock_agents_owners=0\$#&\\ $UID#" -e "s#_airlock_agents_owners=0\\ #_airlock_agents_owners='0 #" -e "/_airlock_agents_owners='0 /s#\$#'#" \
            "$REPO/agents/share/completion.$sh" > "$T/completion.$sh"
    done
}
completion_stub() {
    printf 'AGENTS_COMMAND=agent\n' > "$T/c.env"
    completion_copies
    export AIRLOCK_AGENTS_BINDIR="$T/clib"; mkdir -p "$AIRLOCK_AGENTS_BINDIR"; chmod 0755 "$AIRLOCK_AGENTS_BINDIR"
    cat > "$AIRLOCK_AGENTS_BINDIR/operator" <<'S'
#!/bin/bash
[ "$1" = _complete ] || exit 1
case "$2 ${3:-}" in
    "sessions ") printf 'proj.main\tactive/running\np2.review\tinactive/dead\n' ;;
    "web-sessions ") printf 'main\trunning\n' ;;
    "ids approve") printf '20261021T120001Z-aaaaa1\theld\n' ;;
    "ids show") printf '20261021T120001Z-aaaaa1\theld\n20261021T120002Z-aaaaa2\tanswered\n' ;;
    "ids retry") printf 'x$(touch %s)\tbad\nok-name\tfine\n*\tglob\n~root\ttilde\nc:d\tcolon\n' "$PWNED" ;;
esac
S
    export PWNED="$T/pwned"
    sed -i "s#\"\$PWNED\"#$PWNED#" "$AIRLOCK_AGENTS_BINDIR/operator"    # (the call gets a fresh environment)
    chmod 0755 "$AIRLOCK_AGENTS_BINDIR/operator"
    # the same name planted where an agent could write it: never run by a Tab
    mkdir -p "$T/agentdir"; printf '#!/bin/sh\ntouch %s\n' "$T/planted-ran" > "$T/agentdir/agent"; chmod +x "$T/agentdir/agent"
}

@test "zsh completion: registered for the site's command; sessions, web verbs and filtered ids offered" {
    command -v zsh >/dev/null || skip "no zsh"
    completion_stub
    cat > "$T/z.zsh" <<'Z'
compdef() { print -r -- "compdef $*" }
_describe() { local a=${@[-1]}; print -rl -- "${(@P)a}" }
_message() { print -r -- "message: $*" }
_values() { print -r -- "values: ${@[2,-1]}" }
source $T/completion.zsh
t() { words=("$@"); CURRENT=$#; _airlock_agents }
print '== top'; t agent ''
print '== attach'; t agent attach ''
print '== approve'; t agent web approve ''
print '== show'; t agent web show ''
print '== web'; t agent web ''
print '== login'; t agent web login ''
print '== retry'; t agent web retry ''
print '== typed path'; (cd $T/agentdir && t ./agent attach ''); true
Z
    run env AIRLOCK_AGENTS_ENV="$T/c.env" AIRLOCK_AGENTS_BINDIR="$AIRLOCK_AGENTS_BINDIR" PWNED="$PWNED" T="$T" REPO="$REPO" zsh -f "$T/z.zsh"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx 'compdef _airlock_agents agent' <<< "$output"
    grep -qx 'attach:join a session' <<< "$output"
    sed -n '/== attach/,/== approve/p' <<< "$output" | grep -qx 'proj.main:active/running'
    sed -n '/== attach/,/== approve/p' <<< "$output" | grep -qx 'p2.review:inactive/dead'
    [ "$(sed -n '/== approve/,/== show/p' <<< "$output" | grep -c 'T')" = 1 ]
    sed -n '/== approve/,/== show/p' <<< "$output" | grep -qx '20261021T120001Z-aaaaa1:held'
    sed -n '/== show/,/== web/p' <<< "$output" | grep -qx '20261021T120002Z-aaaaa2:answered'
    sed -n '/== web/,/== login/p' <<< "$output" | grep -qx 'main:running'
    grep -qx 'values: research gate chat' <<< "$output"
    # hostile names from the command are dropped, never run
    [ "$(sed -n '/== retry/,/== typed path/p' <<< "$output" | grep -v '^==')" = 'ok-name:fine' ] || { echo "$output"; return 1; }
    [ ! -e "$T/pwned" ]
    # a typed path never runs that file, nor offers names
    [ ! -e "$T/planted-ran" ]
    [ -z "$(sed -n '/== typed path/,$p' <<< "$output" | grep -v '^==')" ]
}

@test "completion runs only a command owned by root or the operator and writable by no one else" {
    command -v zsh >/dev/null || skip "no zsh"
    completion_stub
    chmod 0775 "$AIRLOCK_AGENTS_BINDIR/operator"
    run env T="$T" bash -c '
        source "$T/completion.bash"
        COMP_WORDS=(agent attach ""); COMP_CWORD=2; _airlock_agents; echo "[${COMPREPLY[*]}]"'
    [ "$output" = "[]" ] || { echo "$output"; return 1; }
    chmod 0755 "$AIRLOCK_AGENTS_BINDIR/operator"
    run env T="$T" bash -c '
        source "$T/completion.bash"
        COMP_WORDS=(agent attach ""); COMP_CWORD=2; _airlock_agents; echo "[${COMPREPLY[*]}]"'
    [ "$output" = "[proj.main p2.review]" ] || { echo "$output"; return 1; }
    # its directory writable by others, or the script a link (to any root-owned program): not run
    chmod 0775 "$AIRLOCK_AGENTS_BINDIR"
    run env T="$T" bash -c 'source "$T/completion.bash"; COMP_WORDS=(agent attach ""); COMP_CWORD=2; _airlock_agents; echo "[${COMPREPLY[*]}]"'
    [ "$output" = "[]" ] || { echo "dir: $output"; return 1; }
    chmod 0755 "$AIRLOCK_AGENTS_BINDIR"
    mv "$AIRLOCK_AGENTS_BINDIR/operator" "$T/real-op"; ln -s /bin/bash "$AIRLOCK_AGENTS_BINDIR/operator"
    mkdir -p "$T/cwd"; printf 'touch %s\n' "$T/via-link" > "$T/cwd/_complete"
    run env T="$T" bash -c 'cd "$T/cwd"; source "$T/completion.bash"; COMP_WORDS=(agent attach ""); COMP_CWORD=2; _airlock_agents; echo "[${COMPREPLY[*]}]"'
    [ "$output" = "[]" ]; [ ! -e "$T/via-link" ]
    # the script Tab runs gets a fresh environment: nothing the operator's shell exports reaches it
    rm "$AIRLOCK_AGENTS_BINDIR/operator"
    printf '#!/bin/bash\nenv > %s/stub-env\nprintf "proj.main\\tactive/running\\n"\n' "$T" > "$AIRLOCK_AGENTS_BINDIR/operator"
    chmod 0755 "$AIRLOCK_AGENTS_BINDIR/operator"
    run env T="$T" AIRLOCK_AGENTS_ENV=/x BASH_ENV=/x SHELLOPTS=braceexpand bash -c '
        f() { :; }; export -f f
        source "$T/completion.bash"; COMP_WORDS=(agent attach ""); COMP_CWORD=2; _airlock_agents; echo "[${COMPREPLY[*]}]"'
    [ "$output" = "[proj.main]" ] || { echo "$output"; return 1; }
    run grep -cE '^(AIRLOCK_AGENTS_ENV=|BASH_ENV=|SHELLOPTS=|BASH_FUNC_|T=)' "$T/stub-env"
    [ "$output" = 0 ] || { cat "$T/stub-env"; return 1; }
    grep -qx 'PATH=/usr/bin:/bin' "$T/stub-env"
}

@test "zsh completion: registered under the user's BASH_REMATCH and KSH_ARRAYS too" {
    command -v zsh >/dev/null || skip "no zsh"
    completion_stub
    run env T="$T" zsh -f -c 'setopt bash_rematch ksh_arrays; compdef() { print -r -- "compdef $*" }; source $T/completion.zsh'
    [ "$output" = "compdef _airlock_agents agent" ] || { echo "$output"; return 1; }
}

@test "zsh completion: a command name in agents.env that isn't a plain name is not registered" {
    command -v zsh >/dev/null || skip "no zsh"
    printf 'AGENTS_COMMAND=agent;rm -rf x\nAGENTS_COMMAND=$(touch %s)\n' "$T/pwned" > "$T/c.env"; completion_copies
    run env T="$T" REPO="$REPO" zsh -f -c 'compdef() { print -r -- "compdef $*" }; source $T/completion.zsh'
    [ "$status" -eq 0 ]; [ -z "$output" ] || { echo "$output"; return 1; }
    [ ! -e "$T/pwned" ]
}

@test "bash completion: registered for the site's command; sessions, web verbs and filtered ids offered" {
    completion_stub
    run env AIRLOCK_AGENTS_ENV="$T/c.env" AIRLOCK_AGENTS_BINDIR="$AIRLOCK_AGENTS_BINDIR" PWNED="$PWNED" T="$T" REPO="$REPO" bash -c '
        source "$T/completion.bash"
        complete -p agent
        t() { COMP_WORDS=("$@"); COMP_CWORD=$(($# - 1)); _airlock_agents; echo "${COMPREPLY[*]}"; }
        t agent at; t agent attach ""; t agent web approve ""; t agent web show 2026; t agent web ""; t agent web login g
        t agent web retry ""
        cd "$T/agentdir"; t ./agent attach ""
        IFS=:; COMP_WORDS=(agent ""); COMP_CWORD=1; _airlock_agents; echo "${#COMPREPLY[@]}"'
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "${lines[0]}" = "complete -F _airlock_agents agent" ]
    [ "${lines[1]}" = attach ]
    [ "${lines[2]}" = "proj.main p2.review" ]
    [ "${lines[3]}" = 20261021T120001Z-aaaaa1 ]
    [ "${lines[4]}" = "20261021T120001Z-aaaaa1 20261021T120002Z-aaaaa2" ]
    [[ "${lines[5]}" == *"main"*"approve"* ]]
    [ "${lines[6]}" = gate ]
    [ "${lines[7]}" = ok-name ] || { echo "retry: ${lines[7]}"; return 1; }
    [ ! -e "$T/pwned" ]
    [ ! -e "$T/planted-ran" ]; [ "${#lines[@]}" -ge 9 ]
    [ "${lines[8]}" -ge 12 ]          # a user IFS doesn't collapse the verb list
}

@test "bash completion: a command name in agents.env that isn't a plain name is not registered; the last one counts" {
    printf 'AGENTS_COMMAND=agent;rm -rf x\nAGENTS_COMMAND=$(touch %s)\n' "$T/pwned" > "$T/c.env"; completion_copies
    run env T="$T" REPO="$REPO" bash -c 'source "$T/completion.bash"; complete -p 2>/dev/null | grep _airlock_agents'
    [ -z "$output" ]; [ ! -e "$T/pwned" ]
    printf 'AGENTS_COMMAND=first\nAGENTS_COMMAND=second\n' > "$T/c.env"
    run env T="$T" REPO="$REPO" bash -c 'source "$T/completion.bash"; complete -p | grep _airlock_agents'
    [ "$output" = "complete -F _airlock_agents second" ]
    rm "$T/c.env"; mkfifo "$T/c.env"
    run timeout 5 env T="$T" REPO="$REPO" bash -c 'source "$T/completion.bash"; echo sourced'
    [ "$output" = sourced ]
}

@test "zsh completion in a real interactive zsh (compinit, zpty): names complete; a typed path runs nothing" {
    command -v zsh >/dev/null || skip "no zsh"
    zsh -f -c 'zmodload zsh/zpty' 2>/dev/null || skip "no zsh/zpty"
    completion_stub
    cat > "$T/drive.zsh" <<'Z'
zmodload zsh/zpty
zpty z zsh -f -i
zpty -w z "PS1='> '; export AIRLOCK_AGENTS_BINDIR=$AIRLOCK_AGENTS_BINDIR AIRLOCK_AGENTS_ENV=$T/c.env; autoload -U compinit; compinit -u -D; source $T/completion.zsh; cd $T/agentdir"
sleep 1
zpty -w -n z $'agent attach p2\t'; sleep 1
zpty -w -n z $'\x15agent web approve \t'; sleep 1
zpty -w -n z $'\x15./agent attach p2\t'; sleep 1
zpty -w z $'\x15exit'; sleep 0.5
out=""; while zpty -r -t z line 2>/dev/null; do out+=$line; done
print -r -- "$out" | tr -d '\r'
Z
    run timeout 30 env T="$T" REPO="$REPO" AIRLOCK_AGENTS_BINDIR="$AIRLOCK_AGENTS_BINDIR" zsh -f "$T/drive.zsh"
    [[ "$output" == *"agent attach p2.review"* ]] || { printf '%s' "$output" | cat -v | tail -c 600; return 1; }
    [[ "$output" == *"agent web approve 20261021T120001Z-aaaaa1"* ]]
    [[ "$output" != *"./agent attach p2.review"* ]]
    [ ! -e "$T/planted-ran" ]
}


@test "agent _complete ids: ids sharing a quote, a flood of real-id lines, a dangling request link" {
    op_stubs; web_queue
    A=20261021T120001Z-aaaaa1 B=20261021T120002Z-bbbbb2
    req "$A" a; req "$B" b
    # B's last line is the shared-quote one: grep -F sees B there, and so must completion
    printf '{"id":"%s","stage":"check","result":"failed, gave up"}\n{"id":"%s"id":"%s","stage":"research","result":"running"}\n' "$B" "$A" "$B" \
        >> "$Q/log/agent-web/stages.jsonl"
    [[ "$("$O" web ls --all)" == *"$B  researching (research: running)"* ]]
    run "$O" _complete ids retry; [ -z "$output" ] || { echo "retry: $output"; return 1; }
    run "$O" _complete ids show
    [[ "$output" == *"$B"$'\t'"researching (research: running)"* ]] || { echo "show: $output"; return 1; }
    # the worker floods its log with lines naming a real request: Tab stays quick
    python3 -c 'import sys; open(sys.argv[1], "ab").write(("{\"id\":\"%s\"}\n" % sys.argv[2]).encode() * 1500000)' "$Q/log/agent-web/stages.jsonl" "$A"
    for v in retry show; do SECONDS=0; "$O" _complete ids "$v" >/dev/null; [ "$SECONDS" -le 2 ] || { echo "$v took ${SECONDS}s"; return 1; }; done
    # a dangling link in requests/ is offered by neither web ls nor completion
    ln -s /nonexistent "$Q/requests/20261021T120009Z-ddddd9.json"
    run "$O" _complete ids show; [[ "$output" != *ddddd9* ]]
}

@test "agent: its internal variables are never taken from the caller's environment" {
    op_stubs; web_queue
    req 20261021T120004Z-aaaaa4 q
    echo '{"ts":"x","user":"agent-web","id":"20261021T120004Z-aaaaa4","stage":"check","result":"failed, gave up","exit":2}' >> "$Q/log/agent-web/stages.jsonl"
    out="$(STAGE_WEB='publish: published' STATE=held "$O" web ls --all)"
    [[ "$out" == *"20261021T120004Z-aaaaa4  failed (check: failed, gave up)"* ]] || { echo "$out"; return 1; }
    out="$(OCTL_RAW=1 REMOTE_OUT=$'a\e]0;x\ab' "$O" ls)"
    [[ "$out" != *$'\e'* ]]
}

@test "completion: a misbehaving script is bounded (NUL in a name, TERM ignored, a child holding the pipe, one huge line)" {
    command -v zsh >/dev/null || skip "no zsh"
    completion_stub
    op="$AIRLOCK_AGENTS_BINDIR/operator"
    zt() { run timeout 20 env T="$T" zsh -f -c 'compdef() { :; }; _describe() { local a=${@[-1]}; print -rl -- "${(@P)a}"; }
        source $T/completion.zsh; words=(agent attach ""); CURRENT=3; _airlock_agents'; }
    bt() { run timeout 20 env T="$T" bash -c 'source "$T/completion.bash"; COMP_WORDS=(agent attach ""); COMP_CWORD=2; _airlock_agents; echo "[${COMPREPLY[*]}]"'; }
    printf '#!/bin/bash\nprintf "good\\0;touch %s\\tdesc\\nok1\\tfine\\n"\n' "$T/pwn" > "$op"; chmod 0755 "$op"
    zt; [ "$output" = "ok1:fine" ] || { echo "nul: $output"; return 1; }; [ ! -e "$T/pwn" ]
    for body in "trap '' TERM; exec sleep 30" "setsid sleep 30 & echo held" "head -c 300000000 /dev/zero | tr '\\0' a"; do
        printf '#!/bin/bash\n%s\n' "$body" > "$op"; chmod 0755 "$op"
        SECONDS=0; zt; [ "$SECONDS" -le 8 ] || { echo "zsh, $body: ${SECONDS}s"; return 1; }
        SECONDS=0; bt; [ "$SECONDS" -le 8 ] || { echo "bash, $body: ${SECONDS}s"; return 1; }
    done
    pkill -f "^sleep 30$" -U "$UID" 2>/dev/null || true
}

@test "bash completion: set -u with USER unset, a TMOUT, and an agents.env with no final newline" {
    completion_stub
    printf 'AGENTS_COMMAND=agent' > "$T/c.env"
    run env -u USER -u LOGNAME T="$T" TMOUT=1 bash -c 'set -u; source "$T/completion.bash"; COMP_WORDS=(agent attach ""); COMP_CWORD=2; _airlock_agents; echo "[${COMPREPLY[*]}]"; echo "rematch=${BASH_REMATCH[*]-}"'
    [ "${lines[0]}" = "[proj.main p2.review]" ] || { echo "$output"; return 1; }
    [ "${lines[1]}" = "rematch=" ]
}


@test "agent _complete ids: a worker's worst floods stay quick; far-future ids and stale flags can't take over" {
    op_stubs; web_queue
    mkdir -p "$Q/log/agent-guard"
    for i in $(seq 10 59); do req "20261021T1200${i}Z-aaaa${i}" q; mkdir -p "$Q/quarantine/20261021T1200${i}Z-aaaa${i}"; done
    R=20261021T120005Z-ccccc5; req "$R" real
    echo "{\"id\":\"$R\",\"stage\":\"publish\",\"result\":\"published\"}" >> "$Q/log/agent-web/stages.jsonl"
    echo "{\"id\":\"$R\",\"stage\":\"gate\",\"result\":\"failed, gave up\"}" >> "$Q/log/agent-guard/stages.jsonl"
    [[ "$("$O" web ls --all)" == *"$R  gate failed"* ]]
    # stale flags: newer ids once flagged, ok now (they must not fill retry's list)
    for i in $(seq 10 59); do printf '{"id":"20261021T1200%sZ-aaaa%s","note":"changed"}\n{"id":"20261021T1200%sZ-aaaa%s","stage":"check","result":"ok"}\n' $i $i $i $i; done >> "$Q/log/agent-web/stages.jsonl"
    run "$O" _complete ids retry
    [[ "$output" == *"$R"* ]] || { echo "retry: $output"; return 1; }
    # far-future names from the agent don't push the real ones out of show
    for n in $(seq 10 70); do req "20991231T2359${n}Z-ffffff" junk; done
    sleep 1; touch "$Q/requests/$R.json"; req 20261021T120006Z-ddddd6 newest
    run "$O" _complete ids show
    [[ "$output" == *20261021T120006Z-ddddd6* ]] || { echo "show: $output"; return 1; }
    # the floods from round 6, ~24 MB each: many distinct flagged ids, a buffer of id prefixes,
    # one endless line of gave up
    python3 - "$Q" <<'P'
import sys
q = sys.argv[1]
with open(q + "/log/agent-web/stages.jsonl", "ab") as f:
    f.write(b"".join(b'gave up"id":"20990101T%06dZ-%06x"\n' % (i, i) for i in range(600000)))
with open(q + "/log/agent-guard/stages.jsonl", "ab") as f:
    f.write(b'"id":"20261021T' * 1500000 + b"\n" + b'{"id":"20261021T120005Z-ccccc5"}' + b" gave up" * 3000000)
P
    for v in retry show release; do
        SECONDS=0; "$O" _complete ids "$v" >/dev/null; [ "$SECONDS" -le 2 ] || { echo "$v took ${SECONDS}s"; return 1; }
    done
}

@test "bash completion: a Tab leaves the user's BASH_REMATCH as it was" {
    completion_stub
    run env T="$T" bash -c '[[ xy =~ (x)(y) ]]; source "$T/completion.bash"; COMP_WORDS=(agent attach ""); COMP_CWORD=2; _airlock_agents; echo "${COMPREPLY[*]}|${BASH_REMATCH[*]}"'
    [ "$output" = "proj.main p2.review|xy x y" ] || { echo "$output"; return 1; }
}


@test "agent _complete ids: release and approve offer only what the command accepts (scrolled-out failures, decided records)" {
    op_stubs; web_queue
    mkdir -p "$Q/log/agent-guard"
    X=20261021T120001Z-aaaaa1; req "$X" x; mkdir "$Q/quarantine/$X"
    echo "{\"id\":\"$X\",\"stage\":\"release\",\"result\":\"release failed, gave up\"}" >> "$Q/log/agent-guard/stages.jsonl"
    python3 -c 'import sys; open(sys.argv[1], "ab").write(b"{\"note\":\"filler\"}\n" * 70000)' "$Q/log/agent-guard/stages.jsonl"
    run "$O" _complete ids release; [ -z "$output" ] || { echo "release: $output"; return 1; }
    run "$O" web release "$X"; [ "$status" -ne 0 ]
    # a pending quarantine and a pending held id still show among many newer decided ones
    P=20261021T120002Z-bbbbb2; req "$P" p; mkdir "$Q/quarantine/$P"
    echo "{\"id\":\"$P\",\"stage\":\"release\",\"result\":\"quarantined\"}" >> "$Q/log/agent-guard/stages.jsonl"
    H=20261021T120003Z-ccccc3; req "$H" h; : > "$Q/held/$H.json"
    sleep 1
    for i in $(seq 10 70); do
        d="20261021T1300${i}Z-dddd${i}"; req "$d" done; mkdir "$Q/quarantine/$d"; : > "$Q/answers/$d.md"
        : > "$Q/held/$d.json"; : > "$Q/decisions/$d.approve"
        echo "{\"id\":\"$d\",\"stage\":\"release\",\"result\":\"quarantined\"}" >> "$Q/log/agent-guard/stages.jsonl"
    done
    run "$O" _complete ids release; [[ "$output" == "$P"$'\t'quarantined ]] || { echo "release: $output"; return 1; }
    run "$O" _complete ids approve; [[ "$output" == "$H"$'\t'held ]] || { echo "approve: $output"; return 1; }
}


@test "polkit: the rule asks for a local, active session, except on WSL (whose terminals have none)" {
    f="$RENDER/etc/polkit-1/rules.d/50-airlock-agents.rules"
    grep -qF 'subject.user == "alice" && subject.local && subject.active &&' "$f"
    mkdir -p "$R/proc/sys/kernel"; echo 6.18.33.2-microsoft-standard-WSL2 > "$R/proc/sys/kernel/osrelease"
    "$P" --render "$T/rw" >/dev/null
    w="$T/rw/etc/polkit-1/rules.d/50-airlock-agents.rules"
    grep -qF 'subject.user == "alice" &&' "$w"
    run grep -c 'subject.local\|subject.active' "$w"; [ "$output" = 1 ]      # (the comment only)
    grep -qF '["agent", "agent-web", "agent-guard"].indexOf(action.lookup("user")) >= 0' "$w"
    # /run/WSL alone also says WSL (a custom kernel's release string may not)
    rm "$R/proc/sys/kernel/osrelease"; mkdir -p "$R/run/WSL"
    "$P" --render "$T/rw2" >/dev/null
    run grep -cF 'subject.local && subject.active &&' "$T/rw2/etc/polkit-1/rules.d/50-airlock-agents.rules"; [ "$output" = 0 ]
    run grep -c ' $' "$f" "$w"; [[ "$output" != *:[1-9]* ]]                 # no trailing spaces
}


@test "before systemd 255 the managers get no RestrictAddressFamilies (it would imply NoNewPrivileges and stop newuidmap)" {
    for v in 254 252; do
        AIRLOCK_AGENTS_SYSTEMD_VERSION=$v "$P" --render "$T/r$v" >/dev/null
        run grep -cE '^(RestrictAddressFamilies|SystemCallArchitectures|SystemCallFilter)=' "$T/r$v/etc/systemd/system/user@1100.service.d/10-airlock-agents.conf"
        [ "$output" = 0 ] || { echo "$v: $output"; return 1; }
    done
    AIRLOCK_AGENTS_SYSTEMD_VERSION=255 "$P" --render "$T/r255" >/dev/null
    grep -qx 'SystemCallArchitectures=native' "$T/r255/etc/systemd/system/user@1100.service.d/10-airlock-agents.conf"
    # the version hook is a test root's only: a real run asks systemctl (here a stub saying 252)
    printf '#!/bin/sh\necho "systemd 252 (252.1)"\n' > "$T/bin/systemctl"; chmod +x "$T/bin/systemctl"
    env -u AIRLOCK_AGENTS_ROOT AIRLOCK_AGENTS_SYSTEMD_VERSION=999 "$P" --render "$T/rreal" "$E/agents.conf" >/dev/null
    run grep -c '^RestrictAddressFamilies=' "$T/rreal/etc/systemd/system/user@1100.service.d/10-airlock-agents.conf"; [ "$output" = 0 ]
    f="$T/r252/etc/systemd/system/user@1100.service.d/10-airlock-agents.conf"
    grep -q 'No RestrictAddressFamilies, SystemCallArchitectures or SystemCallFilter: before systemd 255' "$f"
    grep -qx 'TemporaryFileSystem=/mnt:ro' "$f"
    grep -qx 'RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK' "$RENDER/etc/systemd/system/user@1100.service.d/10-airlock-agents.conf"
}

# ---- the audit store (audit on) ---------------------------------------------------------------

# audit_site [extra lines...]: the test site with audit on (and the given lines)
audit_site() { site_file 1G 1G 1G; printf '%s\n' "audit on" "$@" >> "$E/agents.conf"; }
audit_render() { rm -rf "$T/ar"; "$P" --render "$T/ar" >/dev/null; }

@test "audit off (the default): no audit file is rendered" {
    ! find "$RENDER" -path '*airlock-audit*' | grep -q . || return 1
    ! grep -q '^AGENTS_AUDIT=on' "$AIRLOCK_AGENTS_ENV" || return 1
}

@test "audit on renders the account, data dirs, units and the collector's config" {
    audit_site; audit_render
    for f in etc/sysusers.d/airlock-audit.conf etc/tmpfiles.d/airlock-audit.conf etc/airlock-audit/vector.yaml \
             etc/airlock-audit/vmauth.yaml etc/systemd/system/airlock-audit-vl.service \
             etc/systemd/system/airlock-audit-vmauth.service etc/systemd/system/airlock-audit-vl-proxy.socket \
             etc/systemd/system/airlock-audit-vl-proxy.service etc/systemd/system/airlock-audit-vector.service \
             etc/systemd/system/airlock-audit-journal.service; do
        [ -f "$T/ar/$f" ] || { echo "missing $f"; return 1; }
    done
    u="$T/ar/etc/systemd/system"
    # the store: its own namespace, no host port; 90 days, 2 GB by default
    grep -qx 'PrivateNetwork=yes' "$u/airlock-audit-vl.service" || return 1
    grep -q -- '-retentionPeriod=90d -retention.maxDiskSpaceUsageBytes=5368709120 -httpListenAddr=127.0.0.1:9428' "$u/airlock-audit-vl.service" || return 1
    grep -qx 'CapabilityBoundingSet=' "$u/airlock-audit-vl.service" || return 1
    # its one addition to @system-service (the filter killed it on the first host run without)
    grep -qx 'SystemCallFilter=@system-service' "$u/airlock-audit-vl.service" && grep -qx 'SystemCallFilter=mincore' "$u/airlock-audit-vl.service" || return 1
    [ "$(grep -c '^SystemCallFilter=' "$u/airlock-audit-vmauth.service")" = 1 ] || return 1
    # the one way in: a 0600 socket with ACL entries for airlock-envoy and the operator alone
    grep -qx 'ListenStream=/run/airlock-audit/vl.sock' "$u/airlock-audit-vl-proxy.socket" || return 1
    grep -qx 'SocketMode=0600' "$u/airlock-audit-vl-proxy.socket" || return 1
    grep -qx 'ExecStartPost=/usr/bin/setfacl -m u:airlock-envoy:rw,u:alice:rw /run/airlock-audit/vl.sock' "$u/airlock-audit-vl-proxy.socket" || return 1
    # the door, the relay and the collector join the store's namespace; the relay leads to the
    # door (vmauth), never to the store itself
    for f in airlock-audit-vmauth.service airlock-audit-vl-proxy.service airlock-audit-vector.service; do
        grep -qx 'JoinsNamespaceOf=airlock-audit-vl.service' "$u/$f" || { echo "$f"; return 1; }
    done
    grep -qx 'ExecStart=/usr/lib/systemd/systemd-socket-proxyd 127.0.0.1:8427' "$u/airlock-audit-vl-proxy.service" || return 1
    grep -q -- '-auth.config=/etc/airlock-audit/vmauth.yaml -httpListenAddr=127.0.0.1:8427' "$u/airlock-audit-vmauth.service" || return 1
    # the door passes queries only: one route, /select/, to the store
    [ "$(grep -c 'src_paths' "$T/ar/etc/airlock-audit/vmauth.yaml")" = 1 ] || return 1
    grep -qx '  - src_paths: \["/select/\.\*"\]' "$T/ar/etc/airlock-audit/vmauth.yaml" || return 1
    grep -qx '    url_prefix: "http://127.0.0.1:9428"' "$T/ar/etc/airlock-audit/vmauth.yaml" || return 1
    # only the reader (a DynamicUser, no network) holds systemd-journal; it writes to Vector's
    # 0600 socket through systemd; Vector reads that socket, never the journal or a file
    j="$u/airlock-audit-journal.service"
    grep -qx 'DynamicUser=yes' "$j" && grep -qx 'SupplementaryGroups=systemd-journal' "$j" && grep -qx 'PrivateNetwork=yes' "$j" || return 1
    grep -qx 'CapabilityBoundingSet=' "$j" && grep -qx 'NoNewPrivileges=yes' "$j" && grep -qx 'RestrictAddressFamilies=AF_UNIX' "$j" || return 1
    grep -qx 'StandardOutput=file:/run/airlock-audit-in/journal' "$j" && grep -qx 'StandardError=journal' "$j" || return 1
    grep -q 'journalctl --follow --boot=all --all --output=json --no-pager --cursor-file=' "$j" || return 1
    ! grep -q '^BindsTo=' "$j" || return 1
    # the pipe: made at boot (tmpfiles), so the reader's output never lands in a regular file
    grep -qx 'p /run/airlock-audit-in/journal 0600 airlock-audit airlock-audit -' "$T/ar/etc/tmpfiles.d/airlock-audit.conf" || return 1
    grep -qx 'd /run/airlock-audit-in 0700 airlock-audit airlock-audit -' "$T/ar/etc/tmpfiles.d/airlock-audit.conf" || return 1
    grep -qx 'Restart=always' "$u/airlock-audit-vector.service" || return 1
    grep -qx 'EnvironmentFile=-/run/airlock-audit-vmauth/keys' "$u/airlock-audit-vmauth.service" || return 1
    ! grep -q '_COMM=sudo' "$j" && grep -q ' + _TRANSPORT=kernel' "$j" || return 1
    ! grep -q 'systemd-journal' "$u/airlock-audit-vector.service" || return 1
    grep -qx '    command: \["/usr/bin/cat", "/run/airlock-audit-in/journal"\]' "$T/ar/etc/airlock-audit/vector.yaml" || return 1
    ! grep -q 'type: journald' "$T/ar/etc/airlock-audit/vector.yaml" || return 1
    # ...and only the collector: the account itself isn't in the group (the store, the door and
    # the relay never read the journal)
    ! grep -q '^m ' "$T/ar/etc/sysusers.d/airlock-audit.conf" || return 1
    for f in airlock-audit-vl.service airlock-audit-vmauth.service airlock-audit-vl-proxy.service; do
        ! grep -q 'systemd-journal' "$u/$f" || { echo "$f"; return 1; }
    done
    # nothing dropped for volume
    # the longest command line Linux takes, as journalctl's JSON writes odd bytes, still fits a line
    [ "$(sed -n 's/^        max_length: //p' "$T/ar/etc/airlock-audit/vector.yaml")" -ge $((2097152 * 5)) ] || return 1
    ! grep -q 'type: throttle' "$T/ar/etc/airlock-audit/vector.yaml" || return 1
    # vmauth's own endpoints take a throwaway key made at each start, never stored
    grep -qx 'RuntimeDirectory=airlock-audit-vmauth' "$u/airlock-audit-vmauth.service" || return 1
    grep -qx 'EnvironmentFile=-/run/airlock-audit-vmauth/keys' "$u/airlock-audit-vmauth.service" || return 1
    grep -q '^ExecStart=/usr/local/bin/vmauth -envflag.enable -envflag.prefix=VM_ ' "$u/airlock-audit-vmauth.service" || return 1
    for k in metrics flags pprof reload; do grep -q "VM_${k}AuthKey=" "$u/airlock-audit-vmauth.service" || { echo "$k"; return 1; }; done
    ! grep -q 'type: file' "$T/ar/etc/airlock-audit/vector.yaml" || return 1
    ! grep -q 'airlock-envoy/' "$T/ar/etc/airlock-audit/vector.yaml" || return 1
    # every audit unit: no capabilities, no new privileges, its own network namespace
    for f in airlock-audit-vl.service airlock-audit-vmauth.service airlock-audit-vl-proxy.service airlock-audit-vector.service; do
        [ "$(grep -cx 'NoNewPrivileges=yes' "$u/$f")" = 1 ] && [ "$(grep -cx 'CapabilityBoundingSet=' "$u/$f")" = 1 ] \
            && grep -qx 'PrivateNetwork=yes' "$u/$f" && ! grep -q '^AmbientCapabilities' "$u/$f" || { echo "$f"; return 1; }
    done
    grep -q '^AGENTS_AUDIT=on' <("$P" --env) || return 1
}

@test "audit options: ui-uid-check on by default, off when set; any other value refused" {
    audit_site
    run "$P" --env
    [ "$status" -eq 0 ] && [[ "$output" == *"AGENTS_AUDIT_UI_UID_CHECK=on"* ]] || { echo "$output"; return 1; }
    audit_site; sed -i 's/^audit on$/audit on ui-uid-check off/' "$E/agents.conf"
    run "$P" --env
    [ "$status" -eq 0 ] && [[ "$output" == *"AGENTS_AUDIT_UI_UID_CHECK=off"* ]] || { echo "$output"; return 1; }
    for bad in "audit on ui-uid-check no" "audit on ui-uid-check"; do
        site_file 1G 1G 1G; echo "$bad" >> "$E/agents.conf"
        run "$P" --env
        [ "$status" -ne 0 ] || { echo "accepted: $bad"; return 1; }
    done
}

@test "audit options: retention and max-disk; bad values, unknown options and stray lines refused" {
    audit_site; sed -i 's/^audit on$/audit on retention 180d max-disk 5G/' "$E/agents.conf"; audit_render
    grep -q -- '-retentionPeriod=180d -retention.maxDiskSpaceUsageBytes=5368709120 ' "$T/ar/etc/systemd/system/airlock-audit-vl.service" || return 1
    j="$T/ar/etc/systemd/system/airlock-audit-journal.service"
    grep -q -- 'journalctl --since=-180d --no-pager --output=export' "$j" || return 1
    # journalctl refuses --since beside --cursor-file: the follow has the cursor file alone
    follow="$(grep '^ExecStart=' "$j" | sed 's/.*; exec //')"
    [[ "$follow" == *"--follow"*"--cursor-file="* ]] && [[ "$follow" != *"--since"* ]] || return 1
    for bad in "audit on retention 90" "audit on max-disk 2T" "audit on keep 1" "audit maybe"; do
        site_file 1G 1G 1G; echo "$bad" >> "$E/agents.conf"
        run "$P" --env
        [ "$status" -ne 0 ] || { echo "accepted: $bad"; return 1; }
    done
    site_file 1G 1G 1G; echo "audit-nft-prefix host-agents-drop:" >> "$E/agents.conf"
    run "$P" --env
    [ "$status" -ne 0 ]; [[ "$output" == *"audit-nft-prefix without audit on"* ]]
    audit_site 'audit-nft-prefix bad"prefix'
    run "$P" --env
    [ "$status" -ne 0 ]; [[ "$output" == *"bad nft log prefix"* ]]
}

@test "audit nft prefixes: the toolkit table's by default; with external nftables the site must name its own" {
    audit_site; audit_render
    for u in agent agent-web agent-guard; do grep -qF "starts_with(msg, \"airlock-agents-$u-drop:\")" "$T/ar/etc/airlock-audit/vector.yaml"; done
    audit_site "external nftables"
    run "$P" --env
    [ "$status" -ne 0 ]; [[ "$output" == *"name your rules' log prefixes"* ]]
    audit_site "external nftables" "audit-nft-prefix site-agents-drop: site-agentweb-drop:"; audit_render
    grep -qF 'starts_with(msg, "site-agents-drop:") || starts_with(msg, "site-agentweb-drop:")' "$T/ar/etc/airlock-audit/vector.yaml"
    # shorter than 16 characters: a process name could forge it at the start of a kernel line
    audit_site "external nftables" "audit-nft-prefix web-drop:"
    run "$P" --env
    [ "$status" -ne 0 ]; [[ "$output" == *"bad nft log prefix 'web-drop:' (16 to 42 characters"* ]]
    # 15 characters without the colon is still too short; 16 with or without one is fine
    audit_site "external nftables" "audit-nft-prefix abcdefghijklmno"
    run "$P" --env
    [ "$status" -ne 0 ]
    audit_site "external nftables" "audit-nft-prefix abcdefghijklmnop"
    run "$P" --env
    [ "$status" -eq 0 ]
    ! grep -q 'airlock-agents-agent-drop' "$T/ar/etc/airlock-audit/vector.yaml" || return 1
}

@test "the collector's filter keeps the agents' lines and drops the rest (vector validate + vector test)" {
    command -v vector >/dev/null || skip "no vector here"
    audit_site; audit_render
    sed -e "s#^data_dir: .*#data_dir: $T/vdata#" "$T/ar/etc/airlock-audit/vector.yaml" > "$T/v.yaml"; mkdir -p "$T/vdata"
    run vector validate --no-environment "$T/v.yaml"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # vector test builds the pipeline again for every case (about 0.6 s each, one core), so the
    # cases run in 8 slices at once: each case in exactly one slice, every slice must pass.
    mkdir -p "$T/vt"; for i in 0 1 2 3 4 5 6 7; do printf 'tests:\n' > "$T/vt/$i.yaml"; done
    awk -v d="$T/vt" '/^  - name:/ { f = d "/" (n++ % 8) ".yaml" } f && !/^ *#/ { print >> f }' \
        "$REPO/test/fixtures/audit-vector-tests.yaml"
    printf '%s\0' "$T"/vt/*.yaml | xargs -0 -P 8 -I{} sh -c 'vector test "$1" "$2" > "$2.out" 2>&1; echo $? > "$2.rc"' _ "$T/v.yaml" {}
    output="$(cat "$T"/vt/*.out)"
    [ "$(cat "$T"/vt/*.rc | sort -u)" = 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *failed* ]] || return 1
    cases="$(grep -c '^  - name:' "$REPO/test/fixtures/audit-vector-tests.yaml")"
    [ "$cases" -ge 164 ] && [ "$(grep -c '\.\.\. passed' <<< "$output")" -eq "$cases" ] || return 1
    # Stream fields: only the pipeline's own fixed sets, never a field a box chooses (a host, a
    # path): each new value would be a new stream.
    [ "$(grep -c '_stream_fields:' "$T/v.yaml")" -eq 1 ] || return 1
    grep -qx '      _stream_fields: log_type,host,audit.agent,audit.kind,audit.severity,level' "$T/v.yaml" || return 1
}

@test "apply with audit on: the account, the data dirs, then waits for VictoriaLogs; with it, enables the store" {
    audit_site
    run "$P"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"would: install /etc/systemd/system/airlock-audit-vl.service"* ]] || return 1
    [[ "$output" == *"would: create the account airlock-audit (systemd-sysusers)"* ]] || return 1
    [[ "$output" == *"would: /var/lib/airlock-audit and the pipe /run/airlock-audit-in/journal: airlock-audit's, 0700/0600"* ]] || return 1
    [[ "$output" == *"note: the audit store waits for VictoriaLogs and vmauth: sudo update-victorialogs"* ]] || return 1
    mkdir -p "$R/usr/local/bin"; printf '\x7fELF' > "$R/usr/local/bin/victoria-logs"; chmod 0755 "$R/usr/local/bin/victoria-logs"
    run "$P"
    [[ "$output" == *"note: the audit store waits for VictoriaLogs and vmauth"* ]] || return 1
    printf '\x7fELF' > "$R/usr/local/bin/vmauth"; chmod 0755 "$R/usr/local/bin/vmauth"
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx 'systemd-sysusers /etc/sysusers.d/airlock-audit.conf' "$LOG" || return 1
    grep -qx 'systemd-tmpfiles --create /etc/tmpfiles.d/airlock-audit.conf' "$LOG" || return 1
    # enabled; the relay and its socket stopped before the store restarts, the socket started last
    grep -qx 'systemctl enable airlock-audit-vl.service airlock-audit-vmauth.service airlock-audit-vl-proxy.socket airlock-audit-vector.service airlock-audit-journal.service' "$LOG" || return 1
    [ "$(grep -n -x 'systemctl restart airlock-audit-vmauth.service airlock-audit-vector.service' "$LOG" | cut -d: -f1)" -lt "$(grep -n -x 'systemctl restart airlock-audit-journal.service' "$LOG" | cut -d: -f1)" ] || return 1
    [ "$(grep -n -x 'systemctl stop airlock-audit-vl-proxy.socket airlock-audit-vl-proxy.service' "$LOG" | cut -d: -f1)" -lt "$(grep -n -x 'systemctl restart airlock-audit-vl.service' "$LOG" | cut -d: -f1)" ] || return 1
    [ "$(grep -n -x 'systemctl restart airlock-audit-vl.service' "$LOG" | cut -d: -f1)" -lt "$(grep -n -x 'systemctl start airlock-audit-vl-proxy.socket' "$LOG" | cut -d: -f1)" ] || return 1
    [ ! -e "$E/.pending" ] || ! grep -qx audit "$E/.pending"
    # a VictoriaLogs others can write pauses the apply
    chmod 0777 "$R/usr/local/bin/vmauth"
    run "$P"
    [[ "$output" == *"/usr/local/bin/vmauth must be a regular file owned by root and writable by root alone"* ]] || return 1
}

@test "apply with an auditor: provisioned like the other agent users, its reports dir made, a link there refused" {
    audit_site "auditor  agent-audit  uid 1103 subuid 1400000 home 1G"
    "$P" --user-conf agent-audit > "$E/agent-audit.conf"
    mkdir -p "$R/home/agent-audit"
    run "$P"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"would: install /etc/tmpfiles.d/airlock-agents-reports.conf"* ]] || return 1
    [[ "$output" == *"would: useradd agent-audit (uid 1103, home /home/agent-audit, no other groups)"* ]] || return 1
    [[ "$output" == *"would: /srv/agent-audit root's 0755, reports/ alice's 0700"* ]] || return 1
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx 'systemd-tmpfiles --create /etc/tmpfiles.d/airlock-agents-reports.conf' "$LOG" || return 1
    [ "$(stat -c %a "$R/srv/agent-audit/reports")" = 700 ]
    run "$P"
    [[ "$output" == *"ok   /srv/agent-audit root's 0755, reports/ alice's 0700"* ]] || { echo "$output"; return 1; }
    # the inbox's airlock/ (the bundle <command> update installs) is readable by the auditor too
    grep -qE '^a /srv/agent-inbox/airlock .*u:1103:r-x.*d:u:1103:r--' "$R/etc/tmpfiles.d/airlock-agents-inbox.conf" || { grep airlock "$R/etc/tmpfiles.d/airlock-agents-inbox.conf"; return 1; }
    # a link in its place is refused, never followed
    rm -rf "$R/srv/agent-audit/reports"; ln -s /tmp "$R/srv/agent-audit/reports"
    run "$P"
    [ "$status" -ne 0 ]; [[ "$output" == *"/srv/agent-audit/reports is not a plain directory"* ]]
}

@test "with an auditor, the inbox ACL tmpfiles writes is the one provision checks: a provisioned host is ok" {
    audit_site "auditor  agent-audit  uid 1103 subuid 1400000 home 1G"
    "$P" --user-conf agent-audit > "$E/agent-audit.conf"
    RENDER="$T/ar2"; "$P" --render "$RENDER" >/dev/null
    fake_queue_state
    run "$P" --check
    [[ "$output" == *"ok   /srv/agent-inbox root 0755, pastes/ and airlock/ alice:agent 2750, box/pastes agent's own, airlock/ readable by agent-web and agent-guard and agent-audit"* ]] || { echo "$output" | grep inbox; return 1; }
}

@test "an auditor's Envoy listeners: Anthropic and the store's socket only, interception of Anthropic allowed; anything else pauses" {
    audit_site "auditor  agent-audit  uid 1103 subuid 1400000 home 1G"
    "$P" --user-conf agent-audit > "$E/agent-audit.conf"
    mkdir -p "$R/home/agent-audit"
    export AIRLOCK_AGENTS_ENVOY_LIST="$T/envoy.list"
    good='anthropic api.anthropic.com:443
anthropic platform.claude.com:443
agent-audit-store api.anthropic.com:443
agent-audit-store http://audit.internal rules victoria-logs socket /run/airlock-audit/vl.sock
agent-audit-store client agent-audit
log-journal on'
    printf '%s\n' "$good" > "$AIRLOCK_AGENTS_ENVOY_LIST"
    run "$P"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"no airlock-envoy listener of agent-audit's reaches the audit store"* ]] || return 1
    # its Anthropic tunnel intercepted (prepare or on): nothing new reached, no pause
    for icept in "agent-audit-store intercept anthropic prepare paths log content enforce" \
                 "agent-audit-store intercept anthropic on paths enforce content enforce"; do
        printf '%s\n%s\n' "$good" "$icept" > "$AIRLOCK_AGENTS_ENVOY_LIST"
        run "$P"
        [ "$status" -eq 0 ] || { echo "paused on: $icept"; echo "$output"; return 1; }
    done
    for extra in "agent-audit-store http://logs.example.org rules victoria-logs" \
                 "agent-audit-store http://git.example.org rules forgejo credential forgejo" \
                 "agent-audit-store http://audit2.internal rules victoria-logs socket /run/other/vl.sock" \
                 "agent-audit-store example.org:443" "agent-audit-store web" \
                 "agent-audit-store intercept other on"; do
        printf '%s\n%s\n' "$good" "$extra" > "$AIRLOCK_AGENTS_ENVOY_LIST"
        run "$P"
        [ "$status" -ne 0 ] || { echo "accepted: $extra"; return 1; }
        [[ "$output" == *"listener agent-audit-store is agent-audit's"* ]] || { echo "$extra: $output"; return 1; }
    done
    # no listener reaching the store: a note, not a pause
    printf 'anthropic api.anthropic.com:443\nagent-audit-store api.anthropic.com:443\nagent-audit-store client agent-audit\n' > "$AIRLOCK_AGENTS_ENVOY_LIST"
    run "$P"
    [ "$status" -eq 0 ]; [[ "$output" == *"no airlock-envoy listener of agent-audit's reaches the audit store"* ]]
}

@test "audit off after on: the units stop before their files go; the data stays" {
    audit_site
    mkdir -p "$R/usr/local/bin" "$R/var/lib/airlock-audit/vl"
    for b in victoria-logs vmauth; do printf '\x7fELF' > "$R/usr/local/bin/$b"; chmod 0755 "$R/usr/local/bin/$b"; done
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    site_file 1G 1G 1G
    : > "$LOG"
    run "$P" --confirm
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx 'systemctl disable --now airlock-audit-journal.service airlock-audit-vector.service airlock-audit-vl-proxy.socket airlock-audit-vl-proxy.service airlock-audit-vmauth.service airlock-audit-vl.service' "$LOG" || return 1
    [ ! -e "$R/etc/systemd/system/airlock-audit-vl.service" ] || return 1
    [ ! -e "$R/etc/airlock-audit/vector.yaml" ] || return 1
    [ -d "$R/var/lib/airlock-audit/vl" ] || return 1
    # the disable comes first: its log line precedes the reload that follows the removal
    [ "$(grep -n 'disable --now airlock-audit' "$LOG" | cut -d: -f1)" -lt "$(grep -n 'daemon-reload' "$LOG" | tail -1 | cut -d: -f1)" ] || return 1
}

@test "audit: a restart cut short stays pending, and the next run does it even with every unit up" {
    audit_site
    mkdir -p "$R/usr/local/bin"; for b in victoria-logs vmauth; do printf '\x7fELF' > "$R/usr/local/bin/$b"; chmod 0755 "$R/usr/local/bin/$b"; done
    # systemctl fails the store's restart once
    cat > "$T/bin/systemctl" <<'S'
#!/bin/bash
case "$1" in is-enabled|is-active) [ -n "${NFT_LOADED:-}" ]; exit ;; esac
echo "systemctl $*" >> "$LOG"
[ "$*" != "restart airlock-audit-vl.service" ] || [ -z "${FAIL_RESTART:-}" ]
S
    chmod +x "$T/bin/systemctl"
    FAIL_RESTART=1 run "$P" --confirm
    [ "$status" -ne 0 ]
    grep -qx audit "$E/.pending" || return 1
    : > "$LOG"
    # every unit reports enabled and active now, and no file changes: only the pending mark says
    NFT_LOADED=1 run "$P" --confirm
    grep -qx 'systemctl restart airlock-audit-vl.service' "$LOG" || { echo "$output"; return 1; }
    ! grep -qx audit "$E/.pending" 2>/dev/null || return 1
    : > "$LOG"
    NFT_LOADED=1 run "$P" --confirm
    ! grep -q 'restart airlock-audit' "$LOG" || return 1
    [[ "$output" == *"ok   the audit store, its door and its collector enabled and running"* ]] || return 1
}

@test "audit: a Vector older than 0.57 pauses the apply (it would read \${1} as a variable)" {
    audit_site
    mkdir -p "$R/usr/bin"
    printf '#!/bin/sh\necho "vector 0.56.0 (x86_64-unknown-linux-gnu abc 2025-01-01)"\n' > "$R/usr/bin/vector"; chmod +x "$R/usr/bin/vector"
    run "$P"
    [[ "$output" == *"audit on needs Vector 0.57 or later (this is 0.56.0)"* ]] || return 1
    printf '#!/bin/sh\necho "vector 0.57.0 (x86_64-unknown-linux-gnu abc 2025-01-01)"\n' > "$R/usr/bin/vector"
    run "$P"
    [[ "$output" != *"needs Vector"* ]] || return 1
}

@test "audit: the reader's start command, run as systemd would, seeds only from a real cursor and never follows with --since" {
    audit_site; audit_render
    line="$(sed -n 's/^ExecStart=//p' "$T/ar/etc/systemd/system/airlock-audit-journal.service")"
    # systemd's own escapes: $$ -> $, %% -> %, %S -> the state root; then sh -c's single quotes
    js="$T/js"; mkdir -p "$js/airlock-audit-journal" "$T/jbin"
    cmd="$(printf '%s' "$line" | sed -e 's/\$\$/$/g' -e 's/%%/%/g' -e "s#%S#$js#g" -e "s#/usr/bin/journalctl#$T/jbin/journalctl#g")"
    cmd="${cmd#/bin/sh -c \'}"; cmd="${cmd%\'}"
    # the stub refuses --since beside --cursor-file, as journalctl does; SEED is its export output
    cat > "$T/jbin/journalctl" <<'S'
#!/bin/sh
s=0; c=0; for a; do case $a in --since=*) s=1 ;; --cursor-file=*) c=1 ;; esac; done
[ $((s + c)) -lt 2 ] || { echo "Please specify only one of --since=, --cursor-file=" >&2; exit 1; }
if [ $s = 1 ]; then printf '%b' "$SEED"; exit 0; fi
echo "FOLLOW $*"
S
    chmod +x "$T/jbin/journalctl"
    cur="$js/airlock-audit-journal/cursor"
    SEED='__CURSOR=s=1;i=2\n__REALTIME_TIMESTAMP=1\n' run sh -c "$cmd"
    [ "$status" -eq 0 ] && [[ "$output" == "FOLLOW --follow --boot=all --all --output=json --no-pager --cursor-file=$cur "* ]] || { echo "$output"; return 1; }
    [ "$(cat "$cur")" = 's=1;i=2' ] || return 1
    # a cursor already there: no seed (a seed would read the window again)
    SEED='__CURSOR=s=other\n' run sh -c "$cmd"
    [ "$(cat "$cur")" = 's=1;i=2' ] || return 1
    # an empty window or a stray line: nothing seeded, said on stderr, the follow still runs
    for seed in '' '-- No entries --\n' '__CURSOR=\n'; do
        rm -f "$cur"
        SEED="$seed" run sh -c "$cmd"
        [ ! -e "$cur" ] && [[ "$output" == *"no cursor seeded"* ]] && [[ "$output" == *"FOLLOW --follow"* ]] || { echo "seed [$seed]: $output"; return 1; }
    done
}

@test "audit: Vector only wants the store (a store restart doesn't restart Vector and drop what it holds)" {
    audit_site; audit_render
    v="$T/ar/etc/systemd/system/airlock-audit-vector.service"
    grep -qx 'Wants=airlock-audit-vl.service' "$v" && grep -qx 'After=airlock-audit-vl.service' "$v" || return 1
    ! grep -q '^Requires=' "$v" && ! grep -q '^BindsTo=' "$v" || return 1
}
