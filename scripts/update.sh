#!/usr/bin/env nix-shell
#!nix-shell -i bash -p curl jq gnutar gzip
# Bump pkgs/elastic-agent/sources.json to a given (or the latest 9.x) release.
# Usage: scripts/update.sh [version]
set -euo pipefail

cd "$(dirname "$0")/.."
sources=pkgs/elastic-agent/sources.json

version=${1:-$(curl -fsSL "https://api.github.com/repos/elastic/elastic-agent/releases?per_page=50" |
  jq -r '[.[] | select(.prerelease | not) | .tag_name | ltrimstr("v") | select(startswith("9."))]
         | sort_by(split(".") | map(tonumber)) | last')}

url="https://artifacts.elastic.co/downloads/beats/elastic-agent/elastic-agent-${version}-linux-x86_64.tar.gz"
sha512=$(curl -fsSL "${url}.sha512" | cut -d' ' -f1)
hash=$(nix hash convert --hash-algo sha512 --to sri "$sha512")

# The versioned data directory name; only the first few tar entries are read.
buildHash=$(curl -fsSL "$url" | tar -tzf - 2>/dev/null |
  sed -n 's|^[^/]*/data/elastic-agent-\([0-9a-f]*\)/.*|\1|p' | head -n1 || true)
[ -n "$buildHash" ] || { echo "could not determine build hash" >&2; exit 1; }

jq -n --arg version "$version" --arg buildHash "$buildHash" --arg url "$url" --arg hash "$hash" \
  '{version: $version, buildHash: $buildHash, url: $url, hash: $hash}' >"$sources"

echo "elastic-agent -> $version ($buildHash)"
