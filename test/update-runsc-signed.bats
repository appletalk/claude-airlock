#!/usr/bin/env bats
# bin/update-runsc, the default path: the release through upstream's signed apt repository
# (InRelease -> Packages -> runsc.deb), and how it sits beside --unsigned. curl serves files
# from a directory keyed by URL; gpg and dpkg-deb are stand-ins (below); file paths go under
# AIRLOCK_RUNSC_ROOT. The stand-in gpg only shows that the script asks the right questions and
# acts on the answers: real signatures are checked on a host (docs/gvisor.md).

FPR=6F1DF85E3A71C24918E727D56FC6D554E32BD943
OTHER=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA

setup() {
    REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    T="$BATS_TEST_TMPDIR"
    export AIRLOCK_RUNSC_ROOT="$T/root" CALLS="$T/calls" WEB="$T/web" RAN="$T/ran"
    R="$AIRLOCK_RUNSC_ROOT"
    G="$WEB/storage.googleapis.com/gvisor/releases"
    mkdir -p "$R/usr/local/bin" "$WEB" "$T/bin" "$R/proc/1"
    ln -s /usr/bin/bash "$R/proc/1/exe"
    U="$REPO/bin/update-runsc"
    S="$R/var/lib/claude-airlock/update-runsc.state"
    K="$R/var/lib/claude-airlock/gvisor-archive-key.asc"
    L="$R/var/log/update-runsc.log"
    : > "$CALLS"
    # curl ... -o FILE URL: the file kept for that URL, or a failure (as -f would)
    cat > "$T/bin/curl" <<'STUB'
#!/bin/bash
echo "curl $*" >> "$CALLS"
while [ $# -gt 1 ]; do [ "$1" = -o ] && out=$2; shift; done
f="$WEB/${1#https://}"
[ -z "${NETFAIL:-}" ] || [[ "$1" != *"$NETFAIL"* ]] || exit 28     # a transfer that fails, not a 404
[ -f "$f" ] || exit 22
cp "$f" "$out"
STUB
    # gpg: a key file is lines "KEY <fingerprint>"; a signed file is a first line
    # "SIGNED <fingerprint> [how]" and then the signed text. how: BADSIG, EXPKEYSIG, REVKEYSIG;
    # NOVALID (good, but no VALIDSIG line), FOREIGN (the pinned key signs as a subkey of another
    # primary), RCFAIL (clean status, exit 1), TWOSIG (two good signatures).
    cat > "$T/bin/gpg" <<'STUB'
#!/bin/bash
echo "gpg $*" >> "$CALLS"
[ ! -e /proc/self/fd/9 ] || echo "gpg: fd 9 inherited" >> "$CALLS"
[ "$(stat -c %a "$GNUPGHOME")" = 700 ] || { echo "gpg: GNUPGHOME is $(stat -c %a "$GNUPGHOME")" >> "$CALLS"; exit 2; }
[[ " $* " == *" --no-autostart "* ]] || { echo "gpg: may start an agent" >> "$CALLS"; exit 2; }
out=""; args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do [ "${args[i]}" = --output ] && out=${args[i+1]}; done
last="${args[-1]}"
st() { echo "[GNUPG:] $*" >&3; }
case " $* " in
    *" --import "*) grep '^KEY ' "$last" >> "$GNUPGHOME/keys" || exit 2 ;;
    *" --fingerprint "*)
        while read -r _ f; do printf 'pub:u:4096:1:XX:1:::u:::scESC::::::23::0:\nfpr:::::::::%s:\nuid:u::::1::X::k::::::::::0:\nsub:u:4096:1:YY:1::::::e::::::23:\nfpr:::::::::%s:\n' "$f" BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB; done < "$GNUPGHOME/keys" ;;
    *" --status-fd 3 "*" --decrypt "*)
        read -r w f how < "$last"
        [ "$w" = SIGNED ] || { st NODATA 1; exit 2; }
        grep -qx "KEY $f" "$GNUPGHOME/keys" || { st ERRSIG X 1 10 01 0 9 "$f"; st NO_PUBKEY X; exit 2; }
        v="VALIDSIG $f 2026-12-16 1 0 4 0 1 10 01 $f"
        case "$how" in
            BADSIG) st BADSIG X k; exit 1 ;;
            EXPKEYSIG|REVKEYSIG) st "$how" X k; st "$v" ;;
            NOVALID) st GOODSIG X k ;;
            FOREIGN) st GOODSIG X k; st "VALIDSIG $f 2026-12-16 1 0 4 0 1 10 01 CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC" ;;
            TWOSIG) st GOODSIG X k; st "$v"; st GOODSIG X k; st "$v" ;;
            *) st GOODSIG X k; st "$v" ;;
        esac
        tail -n +2 "$last" > "$out"
        [ "$how" != RCFAIL ] || exit 1 ;;
    *) exit 2 ;;
esac
STUB
    # dpkg-deb --fsys-tarfile DEB: the package's data archive (the stand-in package is that tar)
    cat > "$T/bin/dpkg-deb" <<'STUB'
#!/bin/bash
echo "dpkg-deb $*" >> "$CALLS"
[ "$1" = --fsys-tarfile ] && cat "$2"
STUB
    cat > "$T/bin/setpriv" <<'STUB'
#!/bin/bash
while [[ "${1:-}" == --* ]]; do shift; done
exec "$@"
STUB
    printf '#!/bin/bash\necho "${FAKE_ARCH:-x86_64}"\n' > "$T/bin/uname"
    chmod +x "$T/bin/"*
    export PATH="$T/bin:$PATH"
    mkdir -p "$WEB/gvisor.dev"
    echo "KEY $FPR" > "$WEB/gvisor.dev/archive.key"
}

# publish <version> [date] [file in the package's /usr/bin...]: the apt suite $SUITE_NAME
# (default: release) serves this release, signed by $SIGNER (default: the pinned key); the
# bucket's tarball checksums say latest is it.
publish() {
    local v="$1" d="${2:-Wed, 16 Dec 2026 22:17:57 +0000}" w="$T/pkg" a="${DEBARCH:-amd64}" f
    shift; [ $# -eq 0 ] || shift
    rm -rf "$w"; mkdir -p "$w/usr/bin/gvisor-bin" "$w/etc/containerd" "$w/usr/share/doc"
    printf '#!/bin/sh\necho ran >> "%s"\necho "runsc version release-%s"\necho spec: 1.2\n' "$RAN" "${BINVER:-$v}" > "$w/usr/bin/runsc"
    chmod 0755 "$w/usr/bin/runsc"
    echo "shim $v" > "$w/usr/bin/containerd-shim-runsc-v1"
    echo "helper $v" > "$w/usr/bin/gvisor-bin/gvisor_sentry"
    echo conf > "$w/etc/containerd/runsc.toml"; echo doc > "$w/usr/share/doc/copyright"
    for f in "$@"; do mkdir -p "$w/usr/bin/$(dirname "$f")"; echo x > "$w/usr/bin/$f"; done
    local pool="$G/pool/$v/binary-$a" idx="$G/dists/${SUITE_NAME:-release}/main/binary-$a"
    mkdir -p "$pool" "$idx"
    tar -cf "$pool/runsc.deb" -C "$w" .
    {
        printf 'Package: other\nVersion: 1\nFilename: pool/1/binary-%s/other.deb\nSHA256: %s\nSize: 1\n\n' "$a" "$(printf '0%.0s' {1..64})"
        printf 'Package: runsc\nVersion: %s\nArchitecture: %s\nFilename: %s\n' "$v" "$a" "${FILENAME:-pool/$v/binary-$a/runsc.deb}"
        printf 'Size: %s\nSHA256: %s\nSHA512: %s\n' "$(stat -c %s "$pool/runsc.deb")" "$(sha256sum < "$pool/runsc.deb" | cut -d' ' -f1)" "$(sha512sum < "$pool/runsc.deb" | cut -d' ' -f1)"
    } > "$idx/Packages"
    sign "$d"
    mkdir -p "$G/release/latest/x86_64" "$G/release/$v/x86_64"
    echo "$(printf '%s' "$v" | sha512sum | cut -d' ' -f1)  gvisor.tar.zstd" > "$G/release/$v/x86_64/gvisor.tar.zstd.sha512"
    cp "$G/release/$v/x86_64/gvisor.tar.zstd.sha512" "$G/release/latest/x86_64/gvisor.tar.zstd.sha512"
}
# sign [date]: InRelease over the package index as it is now
sign() {
    local a="${DEBARCH:-amd64}" sn="${SUITE_NAME:-release}"
    local p="$G/dists/$sn/main/binary-$a/Packages"
    {
        echo "SIGNED ${SIGNER:-$FPR}${SIGHOW:+ $SIGHOW}"
        printf 'Origin: Example\nSuite: %s\nDate: %s\nArchitectures: amd64 arm64\nComponents: main\n' "${SUITE:-$sn}" "${1:-Wed, 16 Dec 2026 22:17:57 +0000}"
        printf 'MD5Sum:\n %s %s main/binary-%s/Packages\n' "$(md5sum < "$p" | cut -d' ' -f1)" "$(stat -c %s "$p")" "$a"
        printf 'SHA256:\n %s %s main/binary-other/Packages\n' "$(printf '1%.0s' {1..64})" 5
        printf ' %s %s main/binary-%s/Packages\n' "$(sha256sum < "$p" | cut -d' ' -f1)" "$(stat -c %s "$p")" "$a"
        printf 'SHA512:\n %s %s main/binary-%s/Packages\n' "$(printf '2%.0s' {1..128})" 5 "$a"
    } > "$G/dists/$sn/InRelease"
}
# tarball <release>: what the bucket's latest tarball is now (for --unsigned)
tarball() {
    local w="$T/tb" rel="$G/release/latest/x86_64" v="$1"
    rm -rf "$w"; mkdir -p "$w/gvisor-bin" "$rel"
    printf '#!/bin/sh\necho "runsc version %s"\n' "$v" > "$w/runsc"; chmod 0755 "$w/runsc"
    echo "shim $v tarball" > "$w/containerd-shim-runsc-v1"; echo "helper $v tarball" > "$w/gvisor-bin/gvisor_sentry"
    tar --zstd -cf "$rel/gvisor.tar.zstd" -C "$w" runsc containerd-shim-runsc-v1 gvisor-bin
    (cd "$rel" && sha512sum gvisor.tar.zstd > gvisor.tar.zstd.sha512)
}
fetched() { grep -q "^curl .*$1\$" "$CALLS"; }
nothing_installed() { [ ! -e "$R/usr/local/bin/runsc" ] && [ ! -e "$S" ]; }

@test "a first install: verified through the signed index, only the package's /usr/bin, the record and the log say signed" {
    publish 20261214.0
    run "$U"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"installed runsc release-20261214.0 (was none) (signed)"* ]] || { echo "$output"; return 1; }
    for f in runsc containerd-shim-runsc-v1 gvisor-bin/gvisor_sentry; do
        [ "$(stat -c %a "$R/usr/local/bin/$f")" = 755 ] || { echo "$f"; return 1; }
        grep -qx "file $(sha256sum < "$R/usr/local/bin/$f" | cut -d' ' -f1) $f" "$S"
    done
    [ "$(find "$R/usr/local/bin" -type f | wc -l)" = 3 ]
    [ ! -e "$R/etc/containerd" ]
    grep -qx "deb $(sha256sum < "$G/pool/20261214.0/binary-amd64/runsc.deb" | cut -d' ' -f1)" "$S"
    grep -qx 'source signed' "$S"
    grep -qx "indexdate $(date -u -d 'Wed, 16 Dec 2026 22:17:57 +0000' +%s)" "$S"
    grep -qx 'release release-20261214.0' "$S"
    grep -q '  none -> release-20261214.0 (signed)$' "$L"
    # the key: fetched once, kept; the questions asked of gpg, in a private home, without the lock
    [ "$(cat "$K")" = "KEY $FPR" ]
    [ "$(grep -c -- '--decrypt' "$CALLS")" = 1 ] && ! grep -q -- '--verify' "$CALLS"
    ! grep -q 'fd 9 inherited\|GNUPGHOME is\|may start an agent' "$CALLS" || { cat "$CALLS"; return 1; }
    grep -q -- "--proto =https --proto-redir =https" "$CALLS"
    ! grep '^curl' "$CALLS" | grep -qv -- '--max-filesize' || { cat "$CALLS"; return 1; }
    ! grep '^curl' "$CALLS" | grep -qv -- '--connect-timeout 15' || { cat "$CALLS"; return 1; }
    ! fetched 'gvisor.tar.zstd' || return 1
    [ -z "$(find "$R/var/lib/claude-airlock" -maxdepth 1 -name 'tmp.*')" ]
}

@test "up to date: the index and two checksums are fetched, no package, the kept key is used, runsc never run" {
    publish 20261214.0
    "$U" >/dev/null
    : > "$CALLS"; rm -f "$RAN"
    run "$U"
    [ "$status" -eq 0 ]
    [[ "$output" == *"up to date: release-20261214.0 is the latest signed release"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"note:"* ]] || { echo "$output"; return 1; }
    ! fetched runsc.deb || return 1
    ! fetched archive.key || return 1
    [ ! -e "$RAN" ]
    run "$U" --check
    [ "$status" -eq 0 ]
}

@test "--check: exit 10 with a signed update or nothing installed; installs nothing, keeps no key, fetches no package" {
    publish 20261214.0
    run "$U" --check
    [ "$status" -eq 10 ]; [[ "$output" == *"runsc is not installed"* ]]
    nothing_installed; [ ! -e "$K" ]; [ ! -e "$R/var/lib/claude-airlock" ]
    "$U" >/dev/null
    publish 20261221.0 "Thu, 17 Dec 2026 10:00:00 +0000"
    : > "$CALLS"
    run "$U" --check
    [ "$status" -eq 10 ]
    [[ "$output" == *"update available: release-20261221.0, signed (installed: release-20261214.0)"* ]] || { echo "$output"; return 1; }
    ! fetched runsc.deb || return 1
    grep -qx 'release release-20261214.0' "$S"
    run "$U"
    [ "$status" -eq 0 ]; [[ "$output" == *"installed runsc release-20261221.0 (was release-20261214.0) (signed)"* ]]
}

@test "a signature that is bad, by another key, or by an expired or revoked key installs nothing" {
    for how in BADSIG EXPKEYSIG REVKEYSIG NOVALID FOREIGN RCFAIL TWOSIG; do
        SIGHOW=$how publish 20261214.0
        run "$U"
        [ "$status" -ne 0 ] || { echo "$how accepted"; return 1; }
        [[ "$output" == *"not validly signed by $FPR"* ]] || { echo "$how: $output"; return 1; }
        nothing_installed; [ ! -e "$K" ]
    done
    SIGNER=$OTHER publish 20261214.0
    : > "$CALLS"
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"not validly signed"* ]]
    nothing_installed
    ! fetched Packages || return 1
}

@test "an unsigned InRelease installs nothing" {
    publish 20261214.0
    sed -i 1d "$G/dists/release/InRelease"
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"not validly signed"* ]]
    nothing_installed
}

@test "the key must be the pinned one alone: another key, or the pinned one with a second beside it, is refused" {
    publish 20261214.0
    echo "KEY $OTHER" > "$WEB/gvisor.dev/archive.key"
    SIGNER=$OTHER sign
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"is not $FPR alone"* ]] || { echo "$output"; return 1; }
    nothing_installed; [ ! -e "$K" ]
    printf 'KEY %s\nKEY %s\n' "$FPR" "$OTHER" > "$WEB/gvisor.dev/archive.key"
    : > "$CALLS"
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"is not $FPR alone"* ]]
    nothing_installed
    ! fetched InRelease || return 1
}

@test "a kept key that was swapped is refused, and names the file" {
    publish 20261214.0
    "$U" >/dev/null
    echo "KEY $OTHER" > "$K"
    publish 20261221.0 "Thu, 17 Dec 2026 10:00:00 +0000"
    SIGNER=$OTHER sign "Thu, 17 Dec 2026 10:00:00 +0000"
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"$K) is not $FPR alone"* ]] || { echo "$output"; return 1; }
    grep -qx 'release release-20261214.0' "$S"
}

@test "a package index or a package that does not match what was signed installs nothing" {
    publish 20261214.0
    echo >> "$G/dists/release/main/binary-amd64/Packages"
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"package index (release) does not match the signed index"* ]] || { echo "$output"; return 1; }
    nothing_installed
    publish 20261214.0
    echo x >> "$G/pool/20261214.0/binary-amd64/runsc.deb"
    : > "$CALLS"
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"package does not match the signed index"* ]] || { echo "$output"; return 1; }
    nothing_installed
    ! grep -q '^dpkg-deb' "$CALLS" || return 1
}

@test "the signed index must name the package where it belongs: another path or a junk version is refused" {
    FILENAME='pool/../../other/runsc.deb' publish 20261214.0
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"unexpected file"* ]] || { echo "$output"; return 1; }
    publish '2026;x'
    : > "$CALLS"
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"no usable runsc version"* ]] || { echo "$output"; return 1; }
    nothing_installed
    ! fetched runsc.deb || return 1
}

@test "the unpacked runsc must be the release the signed index named" {
    BINVER=20261109.0 publish 20261214.0
    run "$U"
    [ "$status" -ne 0 ]
    [[ "$output" == *"says it is release-20261109.0, the signed index named release-20261214.0"* ]] || { echo "$output"; return 1; }
    nothing_installed
}

@test "a package with anything else in its /usr/bin is refused" {
    publish 20261214.0 "" evil
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"the package holds evil"* ]] || { echo "$output"; return 1; }
    nothing_installed
}

@test "replay: an index older than the last one seen, or an older release, is refused and changes nothing" {
    publish 20261214.0
    "$U" >/dev/null
    before="$(sha256sum < "$S")"
    : > "$CALLS"
    publish 20261221.0 "Tue, 15 Dec 2026 10:00:00 +0000"
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"older than the last one seen"* ]] || { echo "$output"; return 1; }
    publish 20261207.0 "Thu, 17 Dec 2026 10:00:00 +0000"
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"offers release-20261207.0, older than the recorded release-20261214.0"* ]] || { echo "$output"; return 1; }
    run "$U" --check
    [ "$status" -ne 0 ] && [ "$status" -ne 10 ]
    [ "$(sha256sum < "$S")" = "$before" ]
    ! fetched runsc.deb || { cat "$CALLS"; return 1; }
}

@test "a point release: noted, as unverified, when the bucket's latest is not the signed release; --unsigned takes it" {
    publish 20261214.0
    "$U" >/dev/null
    tarball release-20261214.2
    run "$U"
    [ "$status" -eq 0 ]
    [[ "$output" == *"up to date"*"note (unverified"*"the bucket's latest tarball is not the signed release 20261214.0"*"--unsigned"* ]] || { echo "$output"; return 1; }
    # the bucket's word only: it never makes a check report something waiting
    run "$U" --check
    [ "$status" -eq 0 ]; [[ "$output" == *"note (unverified"* ]]
    run "$U" --unsigned
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"installed runsc release-20261214.2 (was release-20261214.0) (unsigned: checksum only)"* ]] || { echo "$output"; return 1; }
    grep -qx 'source unsigned' "$S"
    ! grep -q '^deb ' "$S" || return 1
    # the newest signed index seen is kept: an unsigned install does not reopen the door to a replay
    grep -qx "indexdate $(date -u -d 'Wed, 16 Dec 2026 22:17:57 +0000' +%s)" "$S"
    grep -q '  release-20261214.0 -> release-20261214.2 (unsigned: checksum only)$' "$L"
    # the signed release is now the older one: nothing to do, no downgrade
    run "$U"
    [ "$status" -eq 0 ]
    [[ "$output" == *"(not verified by signature) is newer than the latest signed release, release-20261214.0"* ]] || { echo "$output"; return 1; }
    run "$U" --check
    [ "$status" -eq 0 ]
    grep -qx 'release release-20261214.2' "$S"
}

@test "an unsigned install of the signed release is replaced by the verified one" {
    publish 20261214.0
    tarball release-20261214.0
    "$U" --unsigned >/dev/null 2>&1
    grep -qx 'source unsigned' "$S"
    run "$U" --check
    [ "$status" -eq 10 ]; [[ "$output" == *"was not verified by signature"* ]] || { echo "$output"; return 1; }
    run "$U"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx 'source signed' "$S"
    [ "$(cat "$R/usr/local/bin/containerd-shim-runsc-v1")" = "shim 20261214.0" ]
}

@test "a newer signed release replaces an unsigned point release" {
    publish 20261214.0
    tarball release-20261214.2
    "$U" --unsigned >/dev/null 2>&1
    publish 20261221.0 "Thu, 17 Dec 2026 10:00:00 +0000"
    run "$U"
    [ "$status" -eq 0 ]; [[ "$output" == *"installed runsc release-20261221.0 (was release-20261214.2) (signed)"* ]] || { echo "$output"; return 1; }
}

@test "running gVisor boxes stop a signed update before the package is fetched" {
    publish 20261214.0
    "$U" >/dev/null
    publish 20261221.0 "Thu, 17 Dec 2026 10:00:00 +0000"
    mkdir -p "$R/proc/77"; ln -s "$R/usr/local/bin/gvisor-bin/gvisor_sentry" "$R/proc/77/exe"
    : > "$CALLS"
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"gVisor box process(es) running"* ]]
    ! fetched runsc.deb || return 1
    grep -qx 'release release-20261214.0' "$S"
}

@test "an architecture upstream does not sign for says so and points at --unsigned" {
    publish 20261214.0
    FAKE_ARCH=riscv64 run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"no signed release for riscv64"*"--unsigned"* ]] || { echo "$output"; return 1; }
    nothing_installed
}

@test "arm64: the index and package of that architecture" {
    DEBARCH=arm64 publish 20261214.0
    FAKE_ARCH=aarch64 run "$U"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    fetched 'dists/release/main/binary-arm64/Packages' && fetched 'pool/20261214.0/binary-arm64/runsc.deb'
}

@test "the signing key or the index unreachable is a stop that says which" {
    publish 20261214.0
    rm "$WEB/gvisor.dev/archive.key"
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"could not fetch the signing key"* ]]
    echo "KEY $FPR" > "$WEB/gvisor.dev/archive.key"
    rm "$G/dists/release/InRelease"
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"could not fetch InRelease"* ]]
    nothing_installed
}

@test "replay with the installed files changed: a record is still a record, signed or not" {
    # signed record, files no longer matching: the older release is refused all the same
    publish 20261214.0
    "$U" >/dev/null
    echo x >> "$R/usr/local/bin/containerd-shim-runsc-v1"
    publish 20261207.0 "Thu, 17 Dec 2026 10:00:00 +0000"
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"older than the recorded release-20261214.0"* ]] || { echo "$output"; return 1; }
    # a record with no index date (from before signatures, or --unsigned onto nothing)
    rm -rf "$R/usr/local/bin" "$R/var"; mkdir -p "$R/usr/local/bin"
    tarball release-20261214.0
    "$U" --unsigned >/dev/null 2>&1
    ! grep -q '^indexdate' "$S" || return 1
    echo x >> "$R/usr/local/bin/containerd-shim-runsc-v1"
    run "$U"
    [ "$status" -ne 0 ]
    [[ "$output" == *"no longer match the record"*"release-20261214.0 (not verified by signature) is newer than the latest signed release, release-20261207.0"* ]] || { echo "$output"; return 1; }
    grep -qx 'release release-20261214.0' "$S"
    [ "$(cat "$R/usr/local/bin/runsc" | grep -c 20261207)" = 0 ]
}

@test "an unsigned copy whose name is not a release, or dated after today, does not hold back the signed release" {
    publish 20261214.0
    for name in zzz release-99999999.0; do
        rm -rf "$R/usr/local/bin" "$R/var"; mkdir -p "$R/usr/local/bin"
        tarball "$name"
        "$U" --unsigned >/dev/null 2>&1
        grep -qx "release $name" "$S"
        run "$U" --check
        [ "$status" -eq 10 ] || { echo "$name: $output"; return 1; }
        run "$U"
        [ "$status" -eq 0 ] || { echo "$name: $output"; return 1; }
        [[ "$output" == *"does not read as a release: the signed release-20261214.0 replaces it"* ]] || { echo "$output"; return 1; }
        grep -qx 'release release-20261214.0' "$S" && grep -qx 'source signed' "$S"
    done
}

@test "the signed text must be the release suite's index, dated, and not from the future" {
    SUITE=nightly publish 20261214.0
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"not the release suite's"* ]] || { echo "$output"; return 1; }
    publish 20261214.0
    sed -i '/^Date:/d' "$G/dists/release/InRelease"
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"no usable date"* ]] || { echo "$output"; return 1; }
    publish 20261214.0 tomorrow
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"no usable date"* ]] || { echo "$output"; return 1; }
    publish 20261214.0 "$(date -u -d '+3 days' '+%a, %d %b %Y %H:%M:%S +0000')"
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"dated in the future"* ]] || { echo "$output"; return 1; }
    nothing_installed
}

@test "two runsc entries in the package index are refused, whatever their order" {
    publish 20261214.0
    p="$G/dists/release/main/binary-amd64/Packages"
    printf '\nPackage: runsc\nVersion: 20261207.0\nFilename: pool/20261207.0/binary-amd64/runsc.deb\nSize: 1\nSHA256: %s\n' "$(printf '0%.0s' {1..64})" >> "$p"
    sign
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"more than one runsc"* ]] || { echo "$output"; return 1; }
    nothing_installed
}

@test "a package whose /usr or /usr/bin is a link is refused" {
    publish 20261214.0
    w="$T/pkg2"; mkdir -p "$w/real/gvisor-bin" "$w/usr"
    cp "$T/pkg/usr/bin/runsc" "$T/pkg/usr/bin/containerd-shim-runsc-v1" "$w/real/"; ln -s ../real "$w/usr/bin"
    tar -cf "$G/pool/20261214.0/binary-amd64/runsc.deb" -C "$w" .
    p="$G/dists/release/main/binary-amd64/Packages"
    sed -i "s/^Size: .*/Size: $(stat -c %s "$G/pool/20261214.0/binary-amd64/runsc.deb")/; s/^SHA256: [0-9a-f]*$/SHA256: $(sha256sum < "$G/pool/20261214.0/binary-amd64/runsc.deb" | cut -d' ' -f1)/" "$p"
    sign
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"the package has no /usr/bin"* ]] || { echo "$output"; return 1; }
    nothing_installed
}

@test "a kept key that is a link is not read: the key is fetched again and the link replaced" {
    publish 20261214.0
    mkdir -p "$(dirname "$K")"
    echo "KEY $OTHER" > "$T/elsewhere"; ln -s "$T/elsewhere" "$K"
    run "$U"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -L "$K" ] && [ "$(cat "$K")" = "KEY $FPR" ] && [ "$(cat "$T/elsewhere")" = "KEY $OTHER" ]
}

@test "a point release is taken signed, through the suite of the release's date" {
    publish 20261214.0
    SUITE_NAME=20261214 publish 20261214.4 "Thu, 17 Dec 2026 09:00:00 +0000"
    run "$U" --check
    [ "$status" -eq 10 ]
    run "$U"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"installed runsc release-20261214.4 (was none) (signed)"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"note (unverified"* ]] || { echo "$output"; return 1; }
    fetched 'pool/20261214.4/binary-amd64/runsc.deb'
    ! fetched 'pool/20261214.0/binary-amd64/runsc.deb' || return 1
    grep -qx 'release release-20261214.4' "$S" && grep -qx 'source signed' "$S"
    run "$U"
    [ "$status" -eq 0 ]; [[ "$output" == *"up to date"*"release-20261214.4 is the latest signed release"* ]] || { echo "$output"; return 1; }
    # the date suite gone again (withheld): the release suite's older build is not taken over the recorded one
    rm -r "$G/dists/20261214"
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"older than the recorded release-20261214.4"* ]] || { echo "$output"; return 1; }
}

@test "the date suite must verify like the release suite, and name a build of its date, not an older one" {
    publish 20261214.0
    SUITE_NAME=20261214 SIGHOW=BADSIG publish 20261214.4
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"dists/20261214 is not validly signed"* ]] || { echo "$output"; return 1; }
    SUITE_NAME=20261214 SUITE=release publish 20261214.4
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"is not the 20261214 suite's"* ]] || { echo "$output"; return 1; }
    SUITE_NAME=20261214 publish 20261221.0
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"not a build of that date"* ]] || { echo "$output"; return 1; }
    nothing_installed
    # both signed, the date suite behind the release suite: the newer of the two is taken
    publish 20261214.3
    SUITE_NAME=20261214 publish 20261214.1
    run "$U"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"older than the release suite's 20261214.3: going by the release suite"*"installed runsc release-20261214.3"* ]] || { echo "$output"; return 1; }
}

@test "a date suite that is not there is said; one that fails to arrive is a stop, not 'up to date'" {
    publish 20261214.0
    run "$U"
    [ "$status" -eq 0 ]; [[ "$output" == *"no 20261214 suite in the signed repository"* ]] || { echo "$output"; return 1; }
    SUITE_NAME=20261214 publish 20261214.4 "Thu, 17 Dec 2026 09:00:00 +0000"
    NETFAIL=dists/20261214/InRelease run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"could not fetch InRelease from"*"dists/20261214"* ]] || { echo "$output"; return 1; }
    NETFAIL=dists/20261214/InRelease run "$U" --check
    [ "$status" -ne 0 ] && [ "$status" -ne 10 ]
    grep -q 'runsc version release-20261214.0' "$R/usr/local/bin/runsc"
}

@test "a package of the right size with other content is refused" {
    publish 20261214.0
    d="$G/pool/20261214.0/binary-amd64/runsc.deb"
    printf 'X' | dd of="$d" bs=1 seek=600 conv=notrunc 2>/dev/null
    [ "$(stat -c %s "$d")" = "$(awk '$1 == "Size:" { v = $2 } END { print v }' "$G/dists/release/main/binary-amd64/Packages")" ]
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"package does not match the signed index"* ]] || { echo "$output"; return 1; }
    nothing_installed
}

@test "all of it or none: a package without the shim or the helpers is refused; a helper no longer shipped is removed" {
    publish 20261214.0
    "$U" >/dev/null
    echo old > "$R/usr/local/bin/gvisor-bin/oldhelper"
    w="$T/pkg3"; mkdir -p "$w/usr/bin"
    printf '#!/bin/sh\necho "runsc version release-20261215.0"\n' > "$w/usr/bin/runsc"; chmod 0755 "$w/usr/bin/runsc"
    mkdir -p "$G/pool/20261215.0/binary-amd64"
    d="$G/pool/20261215.0/binary-amd64/runsc.deb"
    tar -cf "$d" -C "$w" .
    printf 'Package: runsc\nVersion: 20261215.0\nFilename: pool/20261215.0/binary-amd64/runsc.deb\nSize: %s\nSHA256: %s\n' "$(stat -c %s "$d")" "$(sha256sum < "$d" | cut -d' ' -f1)" > "$G/dists/release/main/binary-amd64/Packages"
    sign "Thu, 17 Dec 2026 10:00:00 +0000"
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"lacks runsc, its shim or the gvisor-bin/ helpers"* ]] || { echo "$output"; return 1; }
    grep -qx 'release release-20261214.0' "$S"
    grep -q 'shim 20261214.0' "$R/usr/local/bin/containerd-shim-runsc-v1"
    publish 20261215.0 "Thu, 17 Dec 2026 11:00:00 +0000"
    run "$U"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"removed gvisor-bin/oldhelper"* ]] || { echo "$output"; return 1; }
    [ ! -e "$R/usr/local/bin/gvisor-bin/oldhelper" ] && [ -e "$R/usr/local/bin/gvisor-bin/gvisor_sentry" ]
}

@test "--unsigned: never back to an older release; the same files leave a signed record alone" {
    publish 20261214.0
    "$U" >/dev/null
    before="$(sha256sum < "$S")"
    # the bucket's tarball holding exactly the installed files
    w="$T/same"; mkdir -p "$w"; cp -a "$R/usr/local/bin/." "$w/"
    rel="$G/release/latest/x86_64"
    tar --zstd -cf "$rel/gvisor.tar.zstd" -C "$w" runsc containerd-shim-runsc-v1 gvisor-bin
    (cd "$rel" && sha512sum gvisor.tar.zstd > gvisor.tar.zstd.sha512)
    run "$U" --unsigned
    [ "$status" -eq 0 ]; [[ "$output" == *"from the signed package: nothing installed, nothing recorded"* ]] || { echo "$output"; return 1; }
    [ "$(sha256sum < "$S")" = "$before" ]
    tarball release-20250101.0
    run "$U" --unsigned
    [ "$status" -ne 0 ]; [[ "$output" == *"is release-20250101.0, older than the recorded release-20261214.0"* ]] || { echo "$output"; return 1; }
    [ "$(sha256sum < "$S")" = "$before" ]
}

@test "a failed verification shows what gpg said" {
    SIGHOW=EXPKEYSIG publish 20261214.0
    run "$U"
    [ "$status" -ne 0 ]
    [[ "$output" == *"gpg said (exit 0):"*"[GNUPG:] EXPKEYSIG"* ]] || { echo "$output"; return 1; }
}

@test "a helper left by an unsigned download does not stay under a signed record" {
    publish 20261214.0
    # the bucket's tarball: the package's files, and one more helper
    w="$T/evil"; mkdir -p "$w"; cp -a "$T/pkg/usr/bin/." "$w/"; echo evil > "$w/gvisor-bin/evil"
    rel="$G/release/latest/x86_64"; mkdir -p "$rel"
    tar --zstd -cf "$rel/gvisor.tar.zstd" -C "$w" runsc containerd-shim-runsc-v1 gvisor-bin
    (cd "$rel" && sha512sum gvisor.tar.zstd > gvisor.tar.zstd.sha512)
    "$U" --unsigned >/dev/null 2>&1
    [ -e "$R/usr/local/bin/gvisor-bin/evil" ]
    run "$U"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"removed gvisor-bin/evil"* ]] || { echo "$output"; return 1; }
    [ ! -e "$R/usr/local/bin/gvisor-bin/evil" ]
    grep -qx 'source signed' "$S"
}

@test "an unusable index date in the record is a stop" {
    publish 20261214.0
    "$U" >/dev/null
    sed -i 's/^indexdate .*/indexdate 99999999999999999999/' "$S"
    run "$U"
    [ "$status" -ne 0 ]; [[ "$output" == *"index date is unusable"* ]] || { echo "$output"; return 1; }
}
