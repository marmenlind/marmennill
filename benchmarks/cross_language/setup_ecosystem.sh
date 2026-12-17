#!/usr/bin/env bash
# Linux x86-64. Run from a trusted checkout. All installs precede timing.
set -euo pipefail
cd "$(dirname "$0")/../.."
repo_root=$PWD
export GIT_TERMINAL_PROMPT=0
./bin/marmennill --version
crystal --version
shards --version
T=/tmp/xlang-tools
C=/tmp/xlang-corpora
umask 077
mkdir -p "$T" "$C"
export RUSTUP_HOME=$T/rustup CARGO_HOME=$T/cargo GOPATH=$T/gopath GOCACHE=$T/gocache
export GOTOOLCHAIN=local ZIG_GLOBAL_CACHE_DIR=$T/zig-cache npm_config_cache=$T/npm-cache
export PATH=$T/node/node_modules/.bin:$T/go/bin:$GOPATH/bin:$CARGO_HOME/bin:$T/zig:$T:$PATH
cd "$T"

download() {
    if [[ ! -f $1 ]]; then
        curl --retry 3 -fsSL "$2" -o "$1.part"
        mv "$1.part" "$1"
    fi
    echo "$3  $1" | sha256sum -c -
}

download go.tar.gz https://go.dev/dl/go1.27.5.linux-amd64.tar.gz \
    174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91
tar -xzf go.tar.gz
export XDG_CONFIG_HOME=$T/config
go telemetry off
# @latest at collection, pinned for replay.
go install golang.org/x/tools/gopls@v0.25.0
gopls version

download rustup-init https://static.rust-lang.org/rustup/archive/1.29.3/x86_64-unknown-linux-gnu/rustup-init \
    b1c8cb14e30889e7e2999e6b69e62d9e9b9ffc0f4df8180564d306d9680e6c55
chmod +x rustup-init
./rustup-init -y --no-modify-path --default-toolchain 1.100.1 --profile minimal --component rust-src
download ra.gz https://github.com/rust-lang/rust-analyzer/releases/download/2026-12-14/rust-analyzer-x86_64-unknown-linux-gnu.gz \
    44c2436c03cc11c5d937bcb6724f7af28ee82912bc8dfd40d93d552b4f683584
gzip -dc ra.gz >rust-analyzer
chmod +x rust-analyzer
./rust-analyzer --version

download zig.tar.xz https://ziglang.org/download/0.14.0/zig-linux-x86_64-0.14.0.tar.xz \
    473ec26806133cf4d1918caf1a410f8403a13d979726a9045b421b685031a982
download zls.tar.xz https://github.com/zigtools/zls/releases/download/0.14.0/zls-x86_64-linux.tar.xz \
    661f8d402ba3dc9b04b6e9bc3026495be7b838d2f18d148db2bd98bd699c1360
python3 -m tarfile -e zig.tar.xz
ln -sfn zig-linux-x86_64-0.14.0 zig
python3 -m tarfile -e zls.tar.xz
./zls --version

npm install --prefix "$T/node" --no-fund --no-audit --save-exact node@22.22.2
# TS 6 ships the JS tsserver used by this adapter and Hono's lockfile.
npm install --prefix "$T/node" --no-fund --no-audit --save-exact \
    typescript@6.0.3 typescript-language-server@6.1.0 pyright@1.1.414
npm install --prefix "$T/pnpm" --no-fund --no-audit --save-exact pnpm@12.6.0
node --version
typescript-language-server --version
pyright --version

python3 -m venv --without-pip venv
wheel=pip-26.3.1-py3-none-any.whl
download "$wheel" "https://files.pythonhosted.org/packages/81/58/267b69da183283de67d6f1567dca30b7725f556a5a96451a096e426097e4/$wheel" \
    5a08f47025d7d2502ca1434017098ba9ad26ab253cbfde8065aa4accc0d22afb

cd "$C"
checkout() {
    local dir=${1##*/}
    if [[ $dir == marmennill && ! -e $dir ]] && git -C "$repo_root" cat-file -e "$2^{commit}" 2>/dev/null; then
        git -C "$repo_root" worktree add --detach "$PWD/$dir" "$2"
        if [[ -d $repo_root/lib ]] && cmp -s "$repo_root/shard.lock" "$dir/shard.lock"; then
            cp -R "$repo_root/lib" "$dir/lib"
        fi
    elif [[ ! -e $dir ]]; then
        git init -q "$dir"
        git -C "$dir" remote add origin "https://github.com/$1.git"
        git -C "$dir" fetch --depth 1 origin "$2"
        git -C "$dir" checkout -q --detach FETCH_HEAD
    fi
    [[ $(git -C "$dir" rev-parse HEAD) == "$2" && -z $(git -C "$dir" status --porcelain) ]] || {
        echo "Expected a clean $dir at $2. Move the checkout aside before retrying." >&2
        exit 1
    }
}
checkout cloudamqp/lavinmq 21a0b1169a38f01b23eabb3743a8984d217475b1
checkout marmenlind/marmennill 44b539426cb5745591663a13b2b3f6b5cc8ceb93
if [[ ! -f marmennill/lib/.shards.info ]] || ! (cd marmennill && shards check --production --frozen); then
    (cd marmennill && shards install --production --frozen)
fi
checkout nsqio/nsq 85cf10c09c6c3c86160d6f0eb156f62d0efc1648
checkout coredns/coredns 33e3c3a6dc9dfcd22d8f556e614c2f7afe271b7e
checkout bytebeamio/rumqtt e886a788935d1b78a666b45124b9036cd6d14002
checkout zigtools/zls 7485feeeda45d1ad09422ae83af73307ab9e6c9e
checkout honojs/hono aa9467bcdbb4fc82e2b94c12d6d7cf2692c432d6
checkout aio-libs/aiohttp 9d1c5ca7d5c4d3b33cdaa044e655a92d7b598993

(cd lavinmq && shards install --production --frozen)
(cd coredns && go mod download && GOPROXY=off go list -deps -test ./... >/dev/null)
(cd rumqtt && cargo fetch --locked)
# Only for parsing the rust-src workspace's unstable Cargo profile keys.
RUSTC_BOOTSTRAP=1 cargo fetch --locked --manifest-path "$(rustc --print sysroot)/lib/rustlib/src/rust/library/Cargo.toml"
(cd zls && zig build --fetch && zig build --system "$T/zig-cache/p" -j2)
(cd hono && "$T/pnpm/node_modules/.bin/pnpm" install --store-dir "$T/store" --frozen-lockfile)
PYTHONPATH="$T/$wheel" "$T/venv/bin/python" -m pip install --disable-pip-version-check \
    --no-cache-dir --only-binary=:all: -r aiohttp/requirements/runtime-deps.txt
(cd aiohttp && "$T/venv/bin/python" -B -c 'import aiohttp')
