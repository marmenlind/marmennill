#!/bin/sh
set -eu

fail() { printf 'marmennill: %s\n' "$*" >&2; exit 1; }

version=${MARMENNILL_VERSION:-}
base=${MARMENNILL_RELEASE_BASE_URL:-https://github.com/marmenlind/marmennill/releases}
dir=${MARMENNILL_INSTALL_DIR:-"$HOME/.local/bin"}
archive=

while [ "$#" -gt 0 ]; do
  case $1 in
    --version) version=${2:?--version requires a release tag}; shift 2 ;;
    --from-archive) archive=${2:?--from-archive requires a tar.gz file}; shift 2 ;;
    -h|--help)
      echo 'Usage: install.sh [--version v0.21.0] [--from-archive path.tar.gz]'
      exit 0 ;;
    *) fail "Unknown option $1. Try --help." ;;
  esac
done

platform="$(uname -s)/$(uname -m)"
case $platform in
  Linux/x86_64|Linux/amd64) asset=marmennill-x86_64-unknown-linux-musl.tar.gz ;;
  Darwin/arm64|Darwin/aarch64) asset=marmennill-arm64-apple-darwin.tar.gz ;;
  *) fail "No binary for $platform. Build from source using shards install and shards build marmennill --release in https://github.com/marmenlind/marmennill" ;;
esac

mkdir -p "$dir"
dir=$(CDPATH='' cd "$dir" && pwd)
[ ! -d "$dir/marmennill" ] || fail "$dir/marmennill is a directory"
temp=$(mktemp -d "$dir/.marmennill.XXXXXXXX")
trap 'rm -rf "$temp"' 0
trap 'exit 1' HUP INT TERM

if [ -z "$archive" ]; then
  command -v curl >/dev/null 2>&1 || fail 'Install curl or use --from-archive.'
  if [ -z "$version" ] || [ "$version" = latest ]; then
    latest=$(curl -fsSL --retry 2 -o /dev/null -w '%{url_effective}' "${base%/}/latest")
    version=${latest##*/}
  fi
  version=${version#v}
  case $version in
    ''|[!0-9]*|*[!0-9A-Za-z.+-]*) fail "Invalid release version $version" ;;
  esac
  archive=$temp/release.tar.gz
  echo "Downloading Marmennill v$version for $platform"
  curl -fsSL --retry 2 "${base%/}/download/v$version/$asset" -o "$archive"
fi

# Stream one member into a new file, ignoring paths and permissions in the tarball.
tar -tzf "$archive" > "$temp/list"
member=$(grep -E '^(\./)?(bin/)?marmennill$' "$temp/list" || true)
[ -n "$member" ] && [ "$(printf '%s\n' "$member" | wc -l)" -eq 1 ] ||
  fail 'Expected one marmennill executable in the archive.'
tar -xOzf "$archive" "$member" > "$temp/marmennill"
chmod 755 "$temp/marmennill"
installed=$("$temp/marmennill" --version) || fail 'The new executable failed its version check.'
mv -f "$temp/marmennill" "$dir/marmennill"
echo "Installed Marmennill $installed in $dir"

case ":${PATH:-}:" in
  *":$dir:"*) ;;
  *) printf 'Add this to your shell profile and restart your editor\n  export PATH="%s:%s"\n' "$dir" "\$PATH" ;;
esac
printf '%s\n' '1. Open a Crystal project in your terminal.' \
  '2. Run marmennill --doctor .' \
  '3. Open a .cr file with your editor configured for marmennill --stdio.'
