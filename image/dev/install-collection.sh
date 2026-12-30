#!/usr/bin/env bash
# install-collection.sh NAME VERSION COMMIT REPO [declares=VERSION]
#
# Installs one Ansible collection into the image from its own git repository: fetches exactly
# COMMIT, builds the collection from it and installs that, offline and without dependencies.
# The commit id is the pin (git checks the content against it), so neither Galaxy nor a moved
# tag decides what gets in. Build time only (Dockerfile, ansible groups).
#
# The source must say it is NAME at VERSION. `declares=` is for a release whose galaxy.yml was
# left at another version: the collection is then installed as VERSION.
set -euo pipefail

die() { echo "install-collection: $*" >&2; exit 1; }

[ $# -ge 4 ] && [ $# -le 5 ] || die "usage: NAME VERSION COMMIT REPO [declares=VERSION]"
name=$1 version=$2 commit=$3 repo=$4 declares=$2
if [ $# -eq 5 ]; then
  case "$5" in declares=?*) declares="${5#declares=}" ;; *) die "$name: unknown option '$5'" ;; esac
fi
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "$name: '$commit' is not a full commit id"
dest="${COLLECTIONS_DIR:-/usr/share/ansible/collections}"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export ANSIBLE_HOME="$work/home"
# Only the target counts: a copy elsewhere on the default path would turn the install into
# "Nothing to do", exit 0.
export ANSIBLE_COLLECTIONS_PATH="$dest"
src="$work/src"
git init -q "$src"
git -C "$src" fetch -q --depth 1 "$repo" "$commit"
git -C "$src" -c advice.detachedHead=false checkout -q --detach FETCH_HEAD
[ "$(git -C "$src" rev-parse HEAD)" = "$commit" ] || die "$name: got another commit than $commit"

field() { sed -nE "s/^$1:[[:space:]]*[\"']?([^\"'[:space:]]+).*/\1/p" "$src/galaxy.yml" | head -n 1; }
[ "$(field namespace).$(field name)" = "$name" ] || die "$commit is $(field namespace).$(field name), not $name"
[ "$(field version)" = "$declares" ] || die "$name: $commit says version $(field version), not $declares"
sed -i -E "s/^version:.*/version: \"$version\"/" "$src/galaxy.yml"

ansible-galaxy collection build --output-path "$work/out" "$src" </dev/null
ansible-galaxy collection install --no-deps --offline --force -p "$dest" \
  "$work/out/${name/./-}-$version.tar.gz" </dev/null
python3 -I - "$dest/ansible_collections/${name/.//}/MANIFEST.json" "$name" "$version" <<'PY' \
  || die "$name $version is not in $dest after the install"
import json, sys
c = json.load(open(sys.argv[1]))["collection_info"]
sys.exit([f"{c['namespace']}.{c['name']}", c["version"]] != sys.argv[2:])
PY
