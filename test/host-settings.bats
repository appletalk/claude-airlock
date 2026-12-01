#!/usr/bin/env bats
# config/host-managed-settings.json, the managed settings docs/setup.md has the operator install
# for the host's own Claude: valid JSON that keeps it off Remote Control, refuses other sessions'
# messages, makes its own to another machine wait for approval, denies artifacts and cloud
# triggers, and keeps the account's claude.ai connectors out.

@test "host managed settings: no Remote Control, no inbound messages, outbound to other machines approved, artifacts and triggers denied, no connectors" {
    f="$BATS_TEST_DIRNAME/../config/host-managed-settings.json"
    python3 -I - "$f" <<'P'
import json, sys
s = json.load(open(sys.argv[1]))
assert s["disableRemoteControl"] is True, s
assert s["crossSessionInbound"] == "refuse", s
assert s["isolatePeerMachines"] is True, s
assert s["env"] == {"ENABLE_CLAUDEAI_MCP_SERVERS": "false"}, s
assert sorted(s["permissions"]["deny"]) == ["Artifact", "ArtifactCheck", "ArtifactComments", "ArtifactData", "Edit(~/.claude/.credentials.json)", "Read(~/.claude/.credentials.json)", "RemoteTrigger"], s
P
}

@test "docs/setup.md installs exactly that file" {
    grep -qF 'sudo install -D -m 0644 config/host-managed-settings.json /etc/claude-code/managed-settings.json' \
        "$BATS_TEST_DIRNAME/../docs/setup.md"
}
