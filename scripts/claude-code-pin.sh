#!/usr/bin/env bash
#
# Print the Claude Code build a Claude Desktop app.asar pins, as compact JSON:
#
#   {"version": "2.1.330", "manifest": {"version": ..., "platforms": {...}}, ...}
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
# looks like, and select by what makes it Claude Code's: the release server it
# names. A manifest that names no baseUrl is the older single-manifest shape
# and is kept; anything that names another server is not Claude Code. Exactly
# one distinct manifest must remain, so a new ambiguity fails loudly instead
# of being guessed at. Release manifests contain no single quotes.
readonly CODE_BASE_URL="https://downloads.claude.ai/claude-code-releases"
readonly PATTERN="JSON\\.parse\\('\\{\"version\":\"[^\"]*\",\"manifest\":\\{[^']*'\\)"

mapfile -t literals < <(grep -rhoE "$PATTERN" "$workdir/app/.vite" 2>/dev/null | sort -u)

[ ${#literals[@]} -gt 0 ] ||
  die "no embedded release manifest found in $ASAR; the bundle's shape has changed"

found=()
for literal in "${literals[@]}"; do
  candidate="${literal#"JSON.parse('"}"
  candidate="${candidate%"')"}"
  if jq -e --arg url "$CODE_BASE_URL" '(.baseUrl // $url) == $url' <<<"$candidate" >/dev/null 2>&1; then
    found+=("$candidate")
  fi
done

[ ${#found[@]} -gt 0 ] ||
  die "${#literals[@]} embedded release manifest(s) in $ASAR, none from $CODE_BASE_URL"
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
