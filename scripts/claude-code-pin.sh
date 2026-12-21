#!/usr/bin/env bash
#
# Print the Claude Code build a Claude Desktop app.asar pins, as compact JSON:
#
#   {"version": "2.1.330", "manifest": {"version": ..., "platforms": {...}},
#    "baseUrl": "https://downloads.claude.ai/claude-code-releases", ...}
#
# Desktop embeds the release manifest of the Claude Code it ships with as a
# string literal in its main-process bundle, JSON.parse('{"version":...}'),
# and Code mode downloads and verifies exactly that build. The function around
# it is minified and renamed on every release, so this matches the shape of
# the object instead, and insists on finding exactly one.
#
# Used by scripts/update-claude-code.sh, and by the flake check that holds
# claude-code/sources.json to the app it is packaged next to.
#
set -euo pipefail

die() { printf '\033[0;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

[ $# -eq 1 ] || die "usage: $0 path/to/app.asar"
readonly ASAR="$1"
[ -f "$ASAR" ] || die "no such file: $ASAR"

for tool in asar grep jq sort; do
  command -v "$tool" >/dev/null 2>&1 || die "missing required tool: $tool"
done

workdir="$(mktemp -d)"
# shellcheck disable=SC2064
trap "rm -rf '$workdir'" EXIT

# Extracting needs app.asar.unpacked beside the archive, which both the .deb
# and the store path have.
asar extract "$ASAR" "$workdir/app"

# Desktop embeds more than one release manifest in this shape: besides Claude
# Code's there is, for example, the SSH remote helper's, served from
# claude-ssh-releases and versioned by commit hash. So match every
# JSON.parse('{"version":..,"manifest":{..}}') literal, whatever its version
# looks like, and select by what makes it Claude Code's: the release tree its
# baseUrl is in. That is a tree and not one address: a Desktop can pin a
# release candidate, served from claude-code-releases/rc/<commit>. Path
# segments may not start with a dot, so nothing climbs back out of the tree.
# A manifest that names no baseUrl is the older single-manifest shape and
# means the root; anything elsewhere is not Claude Code. Exactly one distinct
# manifest must remain, so a new ambiguity fails loudly instead of being
# guessed at. Release manifests contain no single quotes.
#
# The baseUrl is always present in the output, without a trailing slash: the
# build is at <baseUrl>/<version>/, which is where Desktop itself gets it.
readonly CODE_BASE_URL="https://downloads.claude.ai/claude-code-releases"
readonly PATTERN="JSON\\.parse\\('\\{\"version\":\"[^\"]*\",\"manifest\":\\{[^']*'\\)"

mapfile -t literals < <(grep -rhoE "$PATTERN" "$workdir/app/.vite" 2>/dev/null | sort -u)

[ ${#literals[@]} -gt 0 ] ||
  die "no embedded release manifest found in $ASAR; the bundle's shape has changed"

found=()
for literal in "${literals[@]}"; do
  candidate="${literal#"JSON.parse('"}"
  candidate="${candidate%"')"}"
  if candidate="$(jq -ce --arg root "$CODE_BASE_URL" '
    .baseUrl = ((.baseUrl // $root) | rtrimstr("/"))
    | select(.baseUrl | startswith($root))
    | select(.baseUrl[($root | length):] | test("^(/[A-Za-z0-9_-][A-Za-z0-9._-]*)*$"))
  ' <<<"$candidate" 2>/dev/null)"; then
    found+=("$candidate")
  fi
done

[ ${#found[@]} -gt 0 ] ||
  die "${#literals[@]} embedded release manifest(s) in $ASAR, none under $CODE_BASE_URL"
[ ${#found[@]} -eq 1 ] ||
  die "${#found[@]} different embedded Claude Code manifests found in $ASAR, expected one"

json="${found[0]}"

jq -ce '
  if (.version | type) == "string"
     and .manifest.version == .version
     and (.manifest.platforms | type) == "object"
  then .
  else error("embedded manifest is malformed or disagrees with its own version")
  end' <<<"$json" ||
  die "embedded Claude Code manifest in $ASAR did not parse"
