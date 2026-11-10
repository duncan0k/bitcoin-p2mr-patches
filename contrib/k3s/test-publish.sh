#!/usr/bin/env bash
#
# Publication checks using bash, coreutils, git, GNU tar and flock (util-linux). No cluster, build,
# container runtime or Python is used. Run with: bash contrib/k3s/test-publish.sh
set -euo pipefail
WORK="${WORK:-/work}"
PUBLISH_ROOT="${PUBLISH_ROOT:-$WORK}"
printf 'publish root: %s\n' "$PUBLISH_ROOT"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=build-support.sh
. "$HERE/build-support.sh"

scratch="$(mktemp -d)"
scratch="$(realpath -m -- "$scratch")"
trap 'rm -rf -- "$scratch"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
ok() { printf 'ok: %s\n' "$*"; }
same_file() {
    local left right
    left="$(sha256sum < "$1")" || return 1
    right="$(sha256sum < "$2")" || return 1
    [ "$left" = "$right" ]
}
refuses() {
    local rc=0
    "$@" > "$scratch/refusal.log" 2>&1 || rc=$?
    [ "$rc" != 0 ] || fail "accepted: $*"
}
# A zombie still answers `kill -0`. Where PID 1 does not reap, as in a test pod
# whose PID 1 is `sleep infinity`, a killed orphan stays a zombie, so a check for
# a leftover process reads the process state as well as probing the PID.
process_running() {
    local state
    kill -0 "$1" 2> /dev/null || return 1
    [ -d /proc/self ] || return 0
    state="$(command awk '$1 == "State:" { print $2; exit }' "/proc/$1/status" 2> /dev/null)" || state=""
    [ -n "$state" ] && [ "$state" != Z ]
}
# Replace transport only: the commands sent to the helper pod run unchanged.
in_shell() { "$@"; }
in_shell_stdin() { "$@"; }
command -v flock > /dev/null || fail "flock from util-linux is required"
command -v timeout > /dev/null || fail "timeout from coreutils is required"
command -v setsid > /dev/null || fail "setsid from util-linux is required"

WORK=/work
for root in /work /work/pub/a /work/pub/0 /work/pub/m5pre-1 /work/pub/src /work/pub/m3-src; do
    validate_publish_root "$root" || fail "valid root: $root"
done
for root in "" / /tmp/m5pre work/pub/m5pre /work-other/pub/m5pre /work/m5pre \
            /work/src/trial /work/m3-src/trial /work/out /work/pub /work/pub/ \
            /work/pub/-trial /work/pub/M5 /work/pub/m5_pre /work/pub/m5.pre \
            /work/pub/a/b /work/pub/../m5pre /work/pub/m5pre/.. /work/pub/./m5pre \
            /work//pub/m5pre /work/pub/m5pre/ /work/pub/. /work/pub/.. \
            '/work/pub/__CPU__' '/work/pub/a&b' '/work/pub/a|b' '/work/pub/a"b' \
            '/work/pub/a\b' '/work/pub/a$b' '/work/pub/a`b' "/work/pub/with space" \
            $'/work/pub/a\nb'; do
    refuses validate_publish_root "$root"
done
(
    WORK=/work/trial
    validate_publish_root /work/trial
    validate_publish_root /work/trial/pub/m5pre
    refuses validate_publish_root /work
    refuses validate_publish_root /work/pub/m5pre
    refuses validate_publish_root /work/trial/m5pre
)
for work in / /work/ /work/../trial /work/./trial /work//trial /work/__CPU__ \
            /work/trial+1 "/work/with space" /work/__trial__ relative; do
    WORK="$work" validate_publish_root "$work" || fail "existing WORK spelling: $work"
done
ok "alternate root names are restricted; WORK keeps its existing spellings"

(
    unset WORK PUBLISH_ROOT CONTEXT_ROOT BUILT_BIN
    resolve_publish_context
    [ "$PUBLISH_ROOT" = /work ] && [ "$CONTEXT_PATH" = /work/imgctx ] \
        && [ "$IMG_PATH" = /work/img ] && [ "$POD_PREFIX" = kaniko ] \
        && [ "$BUILT_BIN" = /work/out/bin ] || fail "default context layout"
)
(
    WORK=/work/trial
    unset PUBLISH_ROOT CONTEXT_ROOT BUILT_BIN
    resolve_publish_context
    [ "$PUBLISH_ROOT" = "$WORK" ] && [ "$CONTEXT_PATH" = /work/trial/imgctx ] \
        && [ "$IMG_PATH" = /work/trial/img ] || fail "default does not follow WORK"
)
(
    WORK=/work PUBLISH_ROOT=/work/pub/m5pre
    unset CONTEXT_ROOT BUILT_BIN
    resolve_publish_context
    [ "$CONTEXT_PATH" = /work/pub/m5pre/imgctx ] && [ "$IMG_SUBPATH" = pub/m5pre/img ] \
        || fail "private context layout"
    [[ "$POD_PREFIX" = kaniko-???????????? ]] || fail "private pod name"
)
(
    WORK=/work PUBLISH_ROOT=/work/pub/m5pre
    CONTEXT_ROOT=pub/m5pre/imgctx BUILT_BIN=/work/pub/m5pre/out/bin
    resolve_publish_context
    [ "$CONTEXT_PATH" = /work/pub/m5pre/imgctx ] && [ "$IMG_SUBPATH" = pub/m5pre/img ] \
        || fail "matching environment changed the derived paths"
)
for context in m3-imgctx imgctx pub out ../imgctx ""; do
    (
        WORK=/work PUBLISH_ROOT=/work/pub/m5pre CONTEXT_ROOT="$context"
        unset BUILT_BIN
        refuses resolve_publish_context
        [[ "$(cat "$scratch/refusal.log")" = *"CONTEXT_ROOT is no longer an input; PUBLISH_ROOT=/work/pub/m5pre"* ]] \
            || fail "context refusal did not name PUBLISH_ROOT"
    )
done
for bin in /work/out/bin /work/pub/other/out/bin /tmp/bin ""; do
    (
        WORK=/work PUBLISH_ROOT=/work/pub/m5pre BUILT_BIN="$bin"
        unset CONTEXT_ROOT
        refuses resolve_publish_context
        [[ "$(cat "$scratch/refusal.log")" = *"BUILT_BIN is no longer an input; PUBLISH_ROOT=/work/pub/m5pre"* ]] \
            || fail "binary refusal did not name PUBLISH_ROOT"
    )
done
ok "derived context and binary paths refuse conflicting environment values, including pub and out"

render_image_paths 'img/.context-node-fixture' img < "$HERE/kaniko.yaml" > "$scratch/rendered-image"
grep -Fxq '          subPath: "img/.context-node-fixture"' "$scratch/rendered-image" || fail "default context subPath"
grep -Fxq '          subPath: "img"' "$scratch/rendered-image" || fail "default image subPath"
render_image_paths 'pub/with space+__IMAGE__&|"\quote/img/.context-node-fixture' 'pub/__CONTEXT_SUBPATH__/img' \
    < "$HERE/kaniko.yaml" > "$scratch/rendered-image"
grep -Fxq '          subPath: "pub/with space+__IMAGE__&|\"\\quote/img/.context-node-fixture"' "$scratch/rendered-image" \
    || fail "WORK spelling did not survive context rendering"
grep -Fxq '          subPath: "pub/__CONTEXT_SUBPATH__/img"' "$scratch/rendered-image" \
    || fail "image path was substituted again"
ok "image paths preserve WORK spelling and template tokens as quoted YAML values"

# The real field reader must pass the path as an argument, including quotes.
field_reader=""
in_field=0
while IFS= read -r line; do
    if [ "$line" = 'provenance_field() {' ]; then in_field=1; fi
    [ "$in_field" = 1 ] || continue
    field_reader+="$line"$'\n'
    if [ "$line" = '}' ]; then break; fi
done < "$HERE/build-image.sh"
[ -n "$field_reader" ] || fail "no image provenance reader"
eval "$field_reader"
quoted_context="$scratch/path with'quote"
mkdir -p "$quoted_context"
printf 'head                : recorded-head  \n' > "$quoted_context/PROVENANCE.txt"
[ "$(provenance_field "$quoted_context" head)" = recorded-head ] || fail "provenance path was interpreted as shell text"
ok "image provenance reads preserve quoted paths as arguments"

# Host scripts all call the same guard, before choosing their root.
for script in run-build.sh build-image.sh stage-miner.sh; do
    grep -Fxq 'require_host_work || die "invalid WORK"' "$HERE/$script" || fail "no WORK guard in $script"
done
for work in /work/trial /work/ /tmp/work relative ""; do
    (
        WORK="$work"
        refuses require_host_work
        [[ "$(cat "$scratch/refusal.log")" = *"use PUBLISH_ROOT to choose a publish root"* ]] \
            || fail "WORK refusal did not name PUBLISH_ROOT"
    )
done
for script in build.sh run-build.sh; do
    entry=""
    in_entry=0
    start='WORK="${WORK:-/work}"'
    if [ "$script" = run-build.sh ]; then start='require_host_work || die "invalid WORK"'; fi
    while IFS= read -r line; do
        [[ "$line" != "$start" ]] || in_entry=1
        [ "$in_entry" = 1 ] || continue
        [[ "$line" != RUN_ID=* ]] || break
        entry+="$line"$'\n'
    done < "$HERE/$script"
    [ -n "$entry" ] || fail "no root defaults in $script"
    (
        unset WORK PUBLISH_ROOT
        expected=/work
        if [ "$script" = build.sh ]; then WORK=/work/trial; expected="$WORK"; fi
        die() { fail "$*"; }
        eval "$entry" > "$scratch/entry.log"
        [ "$PUBLISH_ROOT" = "$expected" ] || fail "$script used the wrong default root"
        IFS= read -r first_line < "$scratch/entry.log"
        [ "$first_line" = "publish root: $expected" ] || fail "$script did not print its root first"
    )
done
(
    WORK=/work
    require_host_work
)
ok "host scripts refuse differing WORK values; direct builds keep their WORK default"
export WORK="$scratch/work"
default="$WORK"
root="$WORK/pub/m5pre"
stage="$WORK/out/runs/fixture/bin"
prov="$scratch/provenance.txt"
src="$WORK/src"
ctx="$root/imgctx/miner"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$src/contrib/signet" "$src/test/functional/test_framework/sub" "$src/src" "$stage"
printf 'committed compile input\n' > "$src/src/input.cpp"
printf 'miner fixture\n' > "$src/contrib/signet/miner"
printf 'framework fixture\n' > "$src/test/functional/test_framework/__init__.py"
printf 'nested fixture\n' > "$src/test/functional/test_framework/sub/support.py"
printf '__pycache__/\n' > "$src/.gitignore"
git -C "$src" init -q
git -C "$src" add .
git -C "$src" -c user.name='Build test' -c user.email='build-test@example.invalid' commit -qm first
git -C "$src" checkout -qb p2mr+trial
head="$(git -C "$src" rev-parse HEAD)"
build_src="$WORK/build-src"
export_build_source "$src" "$head" "$build_src"
mkdir -p "$src/test/functional/test_framework/__pycache__"
printf 'ignored bytecode\n' > "$src/test/functional/test_framework/__pycache__/fixture.pyc"
for b in bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet signet-slh-sign; do
    printf 'new %s\n' "$b" > "$stage/$b"
    chmod 755 "$stage/$b"
done
# A stale marker in a helper fixture must never be copied before new files.
printf 'old staged provenance\n' > "$stage/PROVENANCE.txt"
{
    printf 'result              : pass\nseries verified     : yes\n'
    printf 'run id              : fixture\npublish root        : %s\nhead                : %s\n' "$root" "$head"
    printf 'binaries            :\n'
    for b in bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet signet-slh-sign; do
        h="$(sha256sum < "$stage/$b")"
        printf '  %s *%s\n' "${h%% *}" "$b"
    done
} > "$prov"

producer="$scratch/producer"
mkdir -p "$producer/demo"
for file in Dockerfile.miner miner-entrypoint.sh check-signer.sh demo/ark0.py demo/miner_loop.sh; do
    printf 'fixture %s\n' "$file" > "$producer/$file"
done
# Direct helper tests send the same payload as the host transport. The signer
# bytes on stdout are fixture text; stage-miner.sh --self-test covers real signer checks.
stage_fixture() (
    local archive="" expected
    trap '[ -z "$archive" ] || rm -f -- "$archive"' EXIT
    archive="$(mktemp "$scratch/stage-archive.XXXXXX")" || return 1
    tar -C "$producer" -cf "$archive" Dockerfile.miner miner-entrypoint.sh check-signer.sh demo/ark0.py demo/miner_loop.sh || return 1
    expected="$(sha256sum < "$archive")" || return 1
    stage_miner_files "$@" "${expected%% *}" < "$archive" > /dev/null
)

# Include marker bytes, modes and all names when checking that a context did
# not change. Empty and absent directories have distinct inventories.
tree_state() (
    local dir="$1" file
    if [ ! -e "$dir" ]; then printf 'absent\n'; return; fi
    cd "$dir" || return 1
    find . -printf '%y %m %P\n' | LC_ALL=C sort || return 1
    while IFS= read -r -d '' file; do
        sha256sum -b -- "$file" || return 1
    done < <(find . -type f -print0 | LC_ALL=C sort -z)
)

assert_no_miner_transaction() (
    local file
    shopt -s nullglob dotglob
    for file in "$root/imgctx"/.miner-stage.*; do fail "miner transaction survived: $file"; done
    command flock -n -x "$root/.publish.lock" true || fail "miner staging left the root locked"
)

seed_target() {
    local target="$1"
    mkdir -p "$target/out/bin" "$target/out/miner" "$target/imgctx/node/bin" "$target/imgctx/miner"
    printf 'old daemon\n' > "$target/out/bin/bitcoind"
    printf 'old context daemon\n' > "$target/imgctx/node/bin/bitcoind"
    printf 'obsolete\n' > "$target/out/bin/obsolete"
    printf 'obsolete\n' > "$target/imgctx/node/bin/obsolete"
    printf 'obsolete miner\n' > "$target/out/miner/obsolete"
    printf 'result              : pass\nold provenance\n' > "$target/out/bin/PROVENANCE.txt"
    cp "$target/out/bin/PROVENANCE.txt" "$target/imgctx/node/PROVENANCE.txt"
    cp "$target/out/bin/PROVENANCE.txt" "$target/out/miner/PROVENANCE.txt"
    printf 'staged context\n' > "$target/imgctx/miner/sentinel"
}
default_hashes() {
    sha256sum "$default/out/bin/"* "$default/imgctx/node/bin/"* \
        "$default/imgctx/node/PROVENANCE.txt" "$default/imgctx/node/Dockerfile.node" "$default/out/miner/"* "$default/imgctx/miner/"*
}
seed_target "$default"
seed_target "$root"
printf 'FROM fixture\nCOPY bin/ /usr/local/bin/\n' > "$default/imgctx/node/Dockerfile.node"
before="$(default_hashes)"

(
    cp() {
        [ ! -e "$root/out/bin/PROVENANCE.txt" ] && [ ! -e "$root/imgctx/node/PROVENANCE.txt" ] \
            && [ ! -e "$root/out/miner/PROVENANCE.txt" ] || fail "provenance survived until a copy"
        command cp "$@"
    }
    mv() {
        local b
        for b in bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet signet-slh-sign; do
            same_file "$stage/$b" "$root/out/bin/$b" || fail "out/bin differs before provenance"
        done
        for b in bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet; do
            same_file "$stage/$b" "$root/imgctx/node/bin/$b" || fail "node/bin differs before provenance"
        done
        [ ! -e "$root/out/bin/obsolete" ] && [ ! -e "$root/imgctx/node/bin/obsolete" ] \
            && [ ! -e "$root/out/miner/obsolete" ] || fail "obsolete files survived"
        [ ! -e "$root/imgctx/node/bin/signet-slh-sign" ] || fail "signer in node image"
        same_file "$src/contrib/signet/miner" "$root/out/miner/contrib/signet/miner" || fail "miner snapshot differs"
        same_file "$default/imgctx/node/Dockerfile.node" "$root/imgctx/node/Dockerfile.node" || fail "Dockerfile differs"
        command mv "$@"
    }
    publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
)
for file in "$stage/PROVENANCE.txt" "$root/out/miner/PROVENANCE.txt" "$root/imgctx/node/PROVENANCE.txt"; do
    same_file "$root/out/bin/PROVENANCE.txt" "$file" || fail "published provenance differs"
done
verify_published_files "$root/out/miner" "$root/out/miner/PROVENANCE.txt" miner/ || fail "published miner hashes"
verify_published_files "$root/imgctx/node" "$root/imgctx/node/PROVENANCE.txt" context/ || fail "published node hashes"
[ ! -e "$root/out/miner/test/functional/test_framework/__pycache__" ] || fail "published bytecode"
[ "$before" = "$(default_hashes)" ] || fail "default destinations changed"
ok "publication order, committed miner files, all hashes and default preservation"

seed_target "$root"
rc=0
"$BASH" -c '
    set -euo pipefail
    . "$1"
    root="$2"
    trap "exit 143" TERM
    cp() {
        [ ! -e "$root/out/bin/PROVENANCE.txt" ] && [ ! -e "$root/imgctx/node/PROVENANCE.txt" ] \
            && [ ! -e "$root/out/miner/PROVENANCE.txt" ] || exit 1
        command cp "$@" || return 1
        kill -TERM "$BASHPID"
    }
    publish_binaries "$root" "$3" "$4" "$5" "$6" "$7"
' bash "$HERE/build-support.sh" "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src" \
    > "$scratch/interruption.log" 2>&1 || rc=$?
[ "$rc" = 143 ] || fail "publication was not interrupted (exit $rc)"
[ ! -e "$root/out/bin/PROVENANCE.txt" ] && [ ! -e "$root/imgctx/node/PROVENANCE.txt" ] \
    && [ ! -e "$root/out/miner/PROVENANCE.txt" ] || fail "interruption left accepted provenance"
[ "$before" = "$(default_hashes)" ] || fail "interrupted publication changed the default"
ok "interruption invalidates all publication markers"

seed_target "$root"
(
    cp() { return 7; }
    refuses publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
)
[ ! -e "$root/imgctx/node/PROVENANCE.txt" ] || fail "failed copy left context provenance"
seed_target "$root"
(
    install() {
        local dest
        for dest; do :; done
        if [ "$dest" = "$root/imgctx/node/.PROVENANCE.txt.tmp" ]; then
            printf 'result              : pass\n' > "$dest"
            return 7
        fi
        command install "$@"
    }
    refuses publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
)
[ ! -e "$root/imgctx/node/PROVENANCE.txt" ] || fail "partial marker was accepted"
ok "failed copies and partial markers cannot expose a passing context"

printf 'dirty miner\n' >> "$src/contrib/signet/miner"
refuses publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
[[ "$(cat "$scratch/refusal.log")" = *"have changes against HEAD"* ]] || fail "wrong dirty source reason"
git -C "$src" checkout -- contrib/signet/miner
printf 'untracked framework\n' > "$src/test/functional/test_framework/extra.py"
refuses publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
rm "$src/test/functional/test_framework/extra.py"
publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
ok "dirty and untracked miner inputs refuse publication"

# Use the driver's actual recording assignment and provenance writer. No
# compile runs here: binaries and the passing summary are fixtures.
record_head=""
provenance_writer=""
in_writer=0
while IFS= read -r line; do
    [[ "$line" != BUILD_HEAD=* ]] || record_head="$line"
    if [ "$line" = 'write_provenance() {' ]; then in_writer=1; fi
    [ "$in_writer" = 1 ] || continue
    provenance_writer+="$line"$'\n'
    if [ "$line" = '}' ]; then break; fi
done < "$HERE/build.sh"
[ -n "$record_head" ] && [ -n "$provenance_writer" ] || fail "no driver identity code"
SRC="$src"
eval "$record_head"
[ "$BUILD_HEAD" = "$head" ] || fail "driver did not record the ready tree"
# A compiler input changed after the record must not enter the export, and
# old configure results and unrelated files must not survive the next export.
mkdir -p "$build_src/build"
printf 'stale configure\n' > "$build_src/build/CMakeCache.txt"
printf 'untracked export file\n' > "$build_src/leftover"
printf 'uncommitted compile input\n' > "$src/src/input.cpp"
export_build_source "$src" "$BUILD_HEAD" "$build_src"
[ "$(cat "$build_src/src/input.cpp")" = "committed compile input" ] || fail "export used a changed working file"
[ "$(cat "$src/src/input.cpp")" = "uncommitted compile input" ] || fail "export rewrote the shared checkout"
[ ! -e "$build_src/build" ] && [ ! -e "$build_src/leftover" ] && [ ! -e "$build_src/.git" ] \
    || fail "export retained previous build state"
git -C "$src" checkout -- src/input.cpp
ok "a recorded commit export ignores later tracked edits and starts without configure state"

# The build lock lives in the build shell, before any checkout, export or cache
# access, and remains held until that shell exits.
mkfifo "$scratch/build-ready" "$scratch/build-release" "$scratch/build-attempt"
exec {build_ready}<> "$scratch/build-ready"
exec {build_release}<> "$scratch/build-release"
exec {build_attempt}<> "$scratch/build-attempt"
(
    acquire_build_lock
    printf 'ready\n' >&"$build_ready"
    IFS= read -r -t 10 reply <&"$build_release" || fail "build lock owner was not released"
) > "$scratch/first-build.log" 2>&1 &
build_a=$!
IFS= read -r -t 10 event <&"$build_ready" || fail "first build did not hold WORK"
(
    flock() {
        [ "$1" = -x ] && [ "$2" = -w ] && [ "$3" = 60 ] || fail "build lock is not exclusive and bounded"
        command flock "$1" -w 0.1 "$4"
    }
    refuses acquire_build_lock
    [[ "$(cat "$scratch/refusal.log")" = *"could not acquire build lock within 60 seconds for WORK=$WORK"* ]] \
        || fail "build lock timeout was not clear"
)
(
    flock() {
        printf 'attempt\n' >&"$build_attempt"
        command flock "$@"
    }
    acquire_build_lock
    printf 'acquired\n' > "$scratch/second-build-acquired"
) > "$scratch/second-build.log" 2>&1 &
build_b=$!
IFS= read -r -t 10 event <&"$build_attempt" || fail "second build did not attempt WORK"
[ ! -e "$scratch/second-build-acquired" ] || fail "two builds shared WORK"
printf 'continue\n' >&"$build_release"
wait "$build_a" || fail "first build lock owner failed"
wait "$build_b" || fail "second build lock owner failed"
[ -f "$scratch/second-build-acquired" ] || fail "second build never acquired WORK"
exec {build_ready}>&-
exec {build_release}>&-
exec {build_attempt}>&-
ok "a second build waits for the whole WORK lock or fails at its bound"
eval "$provenance_writer"
LOGDIR="$scratch/recorded-head"
mkdir -p "$LOGDIR"
CORE_TAG="$head" CORE_REPO=fixture CORE_COMMIT="$head"
RUN_ID=recorded PATCH_SETS=fixture PATCH_SETS_VERIFIED=fixture SERIES_VERIFIED=yes PUBLISH_ROOT="$root"
TREE_COMMITS=0 STAGE="$stage" SUMMARY="$LOGDIR/summary.txt"
printf 'fixture                     ok\n' > "$SUMMARY"

# Even a clean switch to a different commit, with identical miner paths,
# must leave the driver's provenance bound to its precompile identity.
marker_before="$(sha256sum < "$root/imgctx/node/PROVENANCE.txt")"
git -C "$src" -c user.name='Build test' -c user.email='build-test@example.invalid' \
    commit --allow-empty -qm 'another head'
recorded_prov="$(write_provenance)"
grep -q "^head *: $head\$" "$recorded_prov" || fail "provenance reread the later HEAD"
refuses publish_binaries "$root" "$stage" "$recorded_prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
[[ "$(cat "$scratch/refusal.log")" = *"source HEAD differs from the recorded build head"* ]] \
    || fail "moved HEAD was not identified"
[ "$marker_before" = "$(sha256sum < "$root/imgctx/node/PROVENANCE.txt")" ] \
    || fail "moved HEAD changed an existing publication"
git -C "$src" checkout -q --detach "$head"
ok "a clean HEAD move after recording refuses before invalidating the publication"

# Exercise the driver's real setup under its build lock. The second attempt
# omits the first wallet and signer outputs and must stop before installing
# or recording anything, leaving the first run and its logs byte-for-byte intact.
run_setup=""
in_setup=0
while IFS= read -r line; do
    if [ "$line" = 'acquire_build_lock || exit 1' ]; then in_setup=1; fi
    [ "$in_setup" = 1 ] || continue
    run_setup+="$line"$'\n'
    if [ "$line" = 'mkdir -p "$LOGDIR" "$STAGE" "$WORK/test-cache"' ]; then break; fi
done < "$HERE/build.sh"
[[ "$run_setup" = *'prepare_build_run "$RUN_ID" || exit 1'* ]] || fail "driver does not reserve its run before outputs"
(
    WORK="$scratch/reused-run-work" PUBLISH_ROOT="$scratch/reused-run-work" RUN_ID=reused
    eval "$run_setup"
    printf 'first wallet\n' > "$STAGE/bitcoin-wallet"
    printf 'first signer\n' > "$STAGE/signet-slh-sign"
    printf 'first daemon\n' > "$STAGE/bitcoind"
    printf 'first run                 ok\n' > "$SUMMARY"
    SRC="$src"
    write_provenance > /dev/null
)
run_before="$(tree_state "$scratch/reused-run-work/out/runs/reused")"
logs_before="$(tree_state "$scratch/reused-run-work/logs/reused")"
rc=0
(
    WORK="$scratch/reused-run-work" PUBLISH_ROOT="$scratch/reused-run-work" RUN_ID=reused
    eval "$run_setup"
    printf 'second daemon\n' > "$STAGE/bitcoind"
    write_provenance > /dev/null
    printf 'unexpected second run\n' > "$scratch/reused-run-provenance"
) > "$scratch/reused-run.log" 2>&1 || rc=$?
[ "$rc" != 0 ] && grep -q 'RUN_ID=reused' "$scratch/reused-run.log" || fail "used RUN_ID was not refused by name"
[ ! -e "$scratch/reused-run-provenance" ] || fail "a second run recorded earlier files"
[ "$run_before" = "$(tree_state "$scratch/reused-run-work/out/runs/reused")" ] \
    && [ "$logs_before" = "$(tree_state "$scratch/reused-run-work/logs/reused")" ] || fail "reused RUN_ID changed the earlier run"
(
    WORK="$scratch/reused-run-work" PUBLISH_ROOT="$scratch/reused-run-work" RUN_ID=fresh
    eval "$run_setup"
    printf 'fresh daemon\n' > "$STAGE/bitcoind"
    printf 'fresh run                 ok\n' > "$SUMMARY"
    SRC="$src"
    fresh_prov="$(write_provenance)"
    if grep -Eq '\*(bitcoin-wallet|signet-slh-sign)$' "$fresh_prov"; then fail "fresh provenance includes an earlier optional target"; fi
    [ ! -e "$STAGE/bitcoin-wallet" ] && [ ! -e "$STAGE/signet-slh-sign" ] || fail "fresh run inherited optional binaries"
)
ok "a used RUN_ID refuses before writes; a fresh run records only its own produced targets"

# A second fixture has the same source commit but different binary bytes and
# run identity, so a mixed publication cannot pass merely by hashing itself.
second_stage="$WORK/out/runs/second/bin"
second_prov="$scratch/second-provenance.txt"
mkdir -p "$second_stage"
{
    printf 'result              : pass\nseries verified     : yes\n'
    printf 'run id              : second\npublish root        : %s\nhead                : %s\n' "$root" "$head"
    printf 'binaries            :\n'
    for b in bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet signet-slh-sign; do
        printf 'second %s\n' "$b" > "$second_stage/$b"
        chmod 755 "$second_stage/$b"
        h="$(sha256sum < "$second_stage/$b")"
        printf '  %s *%s\n' "${h%% *}" "$b"
    done
} > "$second_prov"

check_fixture_identity() {
    local bin="$1" marker="$2" expected b
    shift 2
    if grep -q '^run id *: *second$' "$marker"; then
        expected="$second_stage"
    elif grep -q '^run id *: *fixture$' "$marker"; then
        expected="$stage"
    else
        fail "unknown fixture identity"
    fi
    for b; do same_file "$expected/$b" "$bin/$b" || fail "mixed binary identity: $bin/$b"; done
}

# FIFOs make the interleaving explicit: the first publisher stops inside its
# first copy, after invalidation. The other publisher and both readers report
# their lock attempts before it is allowed to continue. All waits are bounded.
mkfifo "$scratch/publish-ready" "$scratch/publish-release" "$scratch/lock-attempts"
exec {publish_ready}<> "$scratch/publish-ready"
exec {publish_release}<> "$scratch/publish-release"
exec {lock_attempts}<> "$scratch/lock-attempts"
(
    paused=0
    cp() {
        if [ "$paused" = 0 ]; then
            paused=1
            printf 'ready\n' >&"$publish_ready"
            IFS= read -r -t 10 reply <&"$publish_release" || fail "publisher was not released"
        fi
        command cp "$@"
    }
    publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
) > "$scratch/first-publisher.log" 2>&1 &
publisher_a=$!
IFS= read -r -t 10 event <&"$publish_ready" || fail "first publisher did not hold the lock"
[ ! -e "$root/imgctx/node/PROVENANCE.txt" ] || fail "first publisher did not invalidate the context"

# A real contended flock, with only its test wait shortened. Check the
# production timeout argument as well as the clear failure it produces.
(
    flock() {
        if [ "$root" = "$WORK" ]; then command flock "$@"; return; fi
        [ "$1" = -x ] && [ "$2" = -w ] && [ "$3" = 60 ] || fail "publisher lock is not bounded and exclusive"
        command flock "$1" -w 0.1 "$4"
    }
    refuses publish_binaries "$root" "$second_stage" "$second_prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
    [[ "$(cat "$scratch/refusal.log")" = *"within 60 seconds for PUBLISH_ROOT=$root"* ]] \
        || fail "lock timeout was not clear"
)
(
    flock() {
        if [ "$root" = "$WORK" ]; then command flock "$@"; return; fi
        [ "$1" = -x ] || fail "second publisher did not request an exclusive lock"
        printf 'publisher\n' >&"$lock_attempts"
        command flock "$@"
    }
    publish_binaries "$root" "$second_stage" "$second_prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
) > "$scratch/second-publisher.log" 2>&1 &
publisher_b=$!
during_image="$scratch/during-publish-image"
mkdir -p "$during_image"
(
    flock() {
        [ "$1" = -s ] || fail "image reader did not request a shared lock"
        printf 'image\n' >&"$lock_attempts"
        command flock "$@"
    }
    copy_image_context "$root" "$root/imgctx/node" "$during_image" node
) > "$scratch/during-image.log" 2>&1 &
image_reader=$!
(
    flock() {
        [ "$1" = -x ] || fail "miner staging did not request an exclusive lock"
        printf 'miner\n' >&"$lock_attempts"
        command flock "$@"
    }
    stage_fixture "$root/out/miner" "$root/out/bin" "$ctx" "$root" published
) > "$scratch/during-miner.log" 2>&1 &
miner_reader=$!
attempts=""
for attempt in 1 2 3; do
    IFS= read -r -t 10 event <&"$lock_attempts" || fail "contender did not attempt its lock"
    attempts+=" $event"
done
for event in publisher image miner; do
    [[ "$attempts " = *" $event "* ]] || fail "missing lock attempt: $event"
done
[ ! -e "$during_image/PROVENANCE.txt" ] || fail "reader copied the invalidated publication"
printf 'continue\n' >&"$publish_release"
wait "$publisher_a" || fail "first publisher failed"
wait "$publisher_b" || fail "second publisher failed"
wait "$image_reader" || fail "image reader failed"
wait "$miner_reader" || fail "miner reader failed"
exec {publish_ready}>&-
exec {publish_release}>&-
exec {lock_attempts}>&-

grep -q '^run id *: *second$' "$root/out/bin/PROVENANCE.txt" || fail "second publisher did not finish"
for marker in "$root/out/miner/PROVENANCE.txt" "$root/imgctx/node/PROVENANCE.txt"; do
    same_file "$root/out/bin/PROVENANCE.txt" "$marker" || fail "concurrent publication markers differ"
done
check_fixture_identity "$root/out/bin" "$root/out/bin/PROVENANCE.txt" \
    bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet signet-slh-sign
check_fixture_identity "$root/imgctx/node/bin" "$root/imgctx/node/PROVENANCE.txt" \
    bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet
check_fixture_identity "$during_image/bin" "$during_image/PROVENANCE.txt" \
    bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet
check_fixture_identity "$ctx/bin" "$ctx/PROVENANCE.txt" bitcoin-cli bitcoin-util signet-slh-sign
verify_published_files "$root/out/miner" "$root/out/miner/PROVENANCE.txt" miner/ || fail "concurrent miner snapshot"
verify_published_files "$root/imgctx/node" "$root/imgctx/node/PROVENANCE.txt" context/ || fail "concurrent node context"
verify_published_files "$during_image" "$during_image/PROVENANCE.txt" context/ || fail "reader copied mixed files"
[ "$before" = "$(default_hashes)" ] || fail "concurrent publication changed the default"
ok "publishers serialize or fail at the bound; image and miner readers wait and take one complete build"
publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"

# Pause staging at extraction, after its checks and private context copy. A
# second staging, publication and image copy must all wait for the same lock.
staging_before="$(tree_state "$ctx")"
second_producer="$scratch/second-producer"
mkdir -p "$second_producer/demo"
for file in Dockerfile.miner miner-entrypoint.sh check-signer.sh demo/ark0.py demo/miner_loop.sh; do
    printf 'second producer %s\n' "$file" > "$second_producer/$file"
done
mkfifo "$scratch/stage-ready" "$scratch/stage-release" "$scratch/stage-attempts"
exec {stage_ready}<> "$scratch/stage-ready"
exec {stage_release}<> "$scratch/stage-release"
exec {stage_attempts}<> "$scratch/stage-attempts"
(
    tar() {
        if [ "${1:-}" = -C ] && [ "${2:-}" = "$ctx" ] && [ "${3:-}" = -xf ]; then
            printf 'ready\n' >&"$stage_ready"
            IFS= read -r -t 10 reply <&"$stage_release" || fail "staging was not released"
        fi
        command tar "$@"
    }
    stage_fixture "$root/out/miner" "$root/out/bin" "$ctx" "$root" published
) > "$scratch/first-staging.log" 2>&1 &
staging_a=$!
IFS= read -r -t 10 event <&"$stage_ready" || fail "first staging did not reach the locked upload"
[ "$staging_before" = "$(tree_state "$ctx")" ] || fail "staging changed the public context before upload"
(
    flock() {
        [ "$1" = -x ] && [ "$2" = -w ] && [ "$3" = 60 ] || fail "staging lock is not exclusive and bounded"
        command flock "$1" -w 0.1 "$4"
    }
    refuses stage_fixture "$root/out/miner" "$root/out/bin" "$ctx" "$root" published
    [[ "$(cat "$scratch/refusal.log")" = *"within 60 seconds for PUBLISH_ROOT=$root"* ]] \
        || fail "staging timeout was not clear"
)
(
    flock() {
        [ "$1" = -x ] || fail "second staging did not request an exclusive lock"
        printf 'staging\n' >&"$stage_attempts"
        command flock "$@"
    }
    producer="$second_producer"
    stage_fixture "$root/out/miner" "$root/out/bin" "$ctx" "$root" published
) > "$scratch/second-staging.log" 2>&1 &
staging_b=$!
(
    flock() {
        # A named publisher first snapshots the default Dockerfile.
        if [ "$root" = "$WORK/pub/m5pre" ]; then
            [ "$1" = -x ] || fail "publisher during staging did not request an exclusive lock"
            printf 'publisher\n' >&"$stage_attempts"
        fi
        command flock "$@"
    }
    publish_binaries "$root" "$second_stage" "$second_prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
) > "$scratch/publish-during-staging.log" 2>&1 &
staging_publisher=$!
staged_image="$scratch/image-during-staging"
mkdir -p "$staged_image"
(
    flock() {
        [ "$1" = -s ] || fail "miner image copy did not request a shared lock"
        printf 'image\n' >&"$stage_attempts"
        command flock "$@"
    }
    copy_image_context "$root" "$ctx" "$staged_image" miner
) > "$scratch/image-during-staging.log" 2>&1 &
staging_image=$!
attempts=""
for attempt in 1 2 3; do
    IFS= read -r -t 10 event <&"$stage_attempts" || fail "staging contender did not attempt its lock"
    attempts+=" $event"
done
for event in staging publisher image; do
    [[ "$attempts " = *" $event "* ]] || fail "missing staging lock attempt: $event"
done
[ ! -e "$staged_image/PROVENANCE.txt" ] || fail "image copy saw incomplete staging"
same_file "$stage/bitcoind" "$root/out/bin/bitcoind" || fail "publish ran during staging"
printf 'continue\n' >&"$stage_release"
wait "$staging_a" || fail "first staging failed"
wait "$staging_b" || fail "second staging failed"
wait "$staging_publisher" || fail "publisher during staging failed"
wait "$staging_image" || fail "image copy during staging failed"
exec {stage_ready}>&-
exec {stage_release}>&-
exec {stage_attempts}>&-
check_fixture_identity "$ctx/bin" "$ctx/PROVENANCE.txt" bitcoin-cli bitcoin-util signet-slh-sign
check_fixture_identity "$staged_image/bin" "$staged_image/PROVENANCE.txt" bitcoin-cli bitcoin-util signet-slh-sign
verify_published_files "$ctx" "$ctx/PROVENANCE.txt" context/ || fail "mixed final staging"
verify_published_files "$staged_image" "$staged_image/PROVENANCE.txt" context/ || fail "mixed staged image copy"
for file in Dockerfile.miner miner-entrypoint.sh check-signer.sh demo/ark0.py demo/miner_loop.sh; do
    same_file "$second_producer/$file" "$ctx/$file" || fail "mixed producer upload: $file"
done
ok "staging serializes with staging, publication and image copying through the final hash record"
publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"

# Every consumer checks the root and all selected paths on the volume.
ln -s "$default" "$WORK/pub/alias"
refuses validate_publish_root "$WORK/pub/alias"
refuses validate_publish_root_on_volume "$WORK/pub/alias"
refuses publish_binaries "$WORK/pub/alias" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
(
    WORK="$WORK/pub/alias/.."
    refuses validate_publish_root "$WORK"
)
lock_linked="$WORK/pub/lock-linked"
mkdir -p "$lock_linked"
ln -s "$root/.publish.lock" "$lock_linked/.publish.lock"
refuses publish_binaries "$lock_linked" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
linked="$WORK/pub/linked"
mkdir -p "$linked/imgctx/node"
ln -s "$default/imgctx/node/bin" "$linked/imgctx/node/bin"
refuses validate_publish_root "$linked"
refuses stage_fixture "$root/out/miner" "$root/out/bin" "$ctx" "$linked" published
refuses with_image_context "$linked" "$root/imgctx/node" "$linked/img" node true true
ln -s "$root/imgctx/node" "$scratch/context-alias"
ln -s "$root/img" "$scratch/image-alias"
refuses with_image_context "$root" "$scratch/context-alias" "$root/img" node true true
refuses with_image_context "$root" "$root/imgctx/node" "$scratch/image-alias" node true true
refuses validate_publish_root_on_volume "$root" "$scratch/context-alias"
mkdir -p "$root/img"
ln -s "$default/img/p2mr-node.tar" "$root/img/p2mr-node.tar"
refuses with_image_context "$root" "$root/imgctx/node" "$root/img" node true true
rm "$root/img/p2mr-node.tar"
[ "$before" = "$(default_hashes)" ] || fail "symlink changed a default destination"
ok "all consumers reject root, context and output aliases"

# The staging helper also refuses a context that would replace its source.
refuses stage_fixture "$root/out/miner" "$root/out/bin" "$root/out/miner" "$root" published
refuses stage_fixture "$root/out/miner/." "$root/out/bin" "$root/out/miner" "$root" published
[ -f "$root/out/miner/contrib/signet/miner" ] || fail "overlapping context destroyed the source"
ok "an overlapping miner context refuses before deleting its inputs"

# Default miner staging succeeds without a repository or a readable shared tree.
mv "$src/.git" "$scratch/saved-git"
stage_fixture "$root/out/miner" "$root/out/bin" "$ctx" "$root" published
mv "$scratch/saved-git" "$src/.git"
same_file "$root/out/miner/contrib/signet/miner" "$ctx/bitcoin/contrib/signet/miner" || fail "staged miner differs"
verify_published_files "$ctx" "$ctx/PROVENANCE.txt" context/ || fail "complete miner context hashes"
ok "complete miner staging uses the publication without git and hashes every image input"

# Exercise the real bidirectional helper transport with fixture signer bytes.
# Only the host signer checker is substituted; the remote transaction is real.
# Fix tar metadata just as the host does, so every retry sends the same bytes.
payload="$scratch/producer.tar"
tar -C "$producer" -cf "$payload" --mtime=@0 --owner=0 --group=0 --numeric-owner \
    Dockerfile.miner miner-entrypoint.sh check-signer.sh demo/ark0.py demo/miner_loop.sh
payload_hash="$(sha256sum < "$payload")"
payload_hash="${payload_hash%% *}"
# Old transactions are collected only under the exclusive root lock. A recent
# directory belongs to a helper still within its lifetime and is left alone.
(
    stale_old="$root/imgctx/.miner-stage.old"
    stale_young="$root/imgctx/.miner-stage.young"
    mkdir -p "$stale_old" "$stale_young"
    printf 'old temporary\n' > "$stale_old/sentinel"
    printf 'young temporary\n' > "$stale_young/sentinel"
    touch -d "@$(( $(date +%s) - MINER_STAGE_TIMEOUT - 1 ))" "$stale_old"
    rm() {
        if [ "${@: -1}" = "$stale_old" ]; then
            command flock -n -x "$root/.publish.lock" true && fail "stale cleanup ran outside the lock"
            printf 'locked\n' > "$scratch/stale-cleanup-locked"
        fi
        command rm "$@"
    }
    stage_fixture "$root/out/miner" "$root/out/bin" "$ctx" "$root" published
    [ ! -e "$stale_old" ] && [ -f "$scratch/stale-cleanup-locked" ] || fail "expired transaction survived"
    [ -f "$stale_young/sentinel" ] || fail "a younger transaction was removed"
    command rm -rf -- "$stale_young"
)
assert_no_miner_transaction
ok "staging removes an expired temporary under its lock and preserves a younger one"

# If the old target was moved aside before an unhandled stop, stale cleanup
# must restore it before removing the expired transaction.
(
    for recovery in absent incomplete; do
        stale_old="$root/imgctx/.miner-stage.recovery"
        mkdir -p "$stale_old"
        recovery_before="$(tree_state "$ctx")"
        mv -T -- "$ctx" "$stale_old/previous"
        if [ "$recovery" = incomplete ]; then
            mkdir -p "$ctx"
            printf 'partial rollback\n' > "$ctx/sentinel"
        fi
        touch -d "@$(( $(date +%s) - MINER_STAGE_TIMEOUT - 1 ))" "$stale_old"
        refuses stage_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published invalid < /dev/null
        [ ! -e "$stale_old" ] || fail "recovered transaction survived"
        [ "$recovery_before" = "$(tree_state "$ctx")" ] || fail "stale cleanup discarded the previous context"
    done
)
assert_no_miner_transaction
ok "stale cleanup restores an interrupted installation before removing its temporary"

# Exercise the helper independently of the host. Hang inside removal itself,
# before deleting anything, and also kill the direct transaction shell while
# that nested cleanup child still owns the lock. Its watchdog must stay armed.
for deadline_cleanup in normal hung killed; do
(
    MINER_STAGE_TIMEOUT=7
    deadline_dir="$scratch/deadline-$deadline_cleanup"
    mkdir -p "$deadline_dir"
    mkfifo "$deadline_dir/input" "$deadline_dir/output" "$deadline_dir/done" "$deadline_dir/cleanup-ready"
    exec {deadline_input}<> "$deadline_dir/input"
    exec {deadline_output}<> "$deadline_dir/output"
    exec {deadline_done}<> "$deadline_dir/done"
    exec {deadline_cleanup_ready}<> "$deadline_dir/cleanup-ready"
    if [ "$deadline_cleanup" != normal ]; then
        rm() {
            if [[ "${@: -1}" = "$root/imgctx/.miner-stage."* ]]; then
                printf '%s\n' "$BASHPID" > "$HUNG_CLEANUP_PID"
                printf '%s\n' "$$" > "$HUNG_DIRECT_PID"
                printf '%s\n' "${@: -1}" > "$HUNG_CLEANUP_PATH"
                printf 'ready\n' >&"$HUNG_CLEANUP_READY"
                trap '' HUP INT TERM
                exec sleep 300
            fi
            command rm "$@"
        }
        export -f rm
        export HUNG_CLEANUP_PID="$deadline_dir/cleanup-pid" HUNG_DIRECT_PID="$deadline_dir/direct-pid"
        export HUNG_CLEANUP_PATH="$deadline_dir/cleanup-path" HUNG_CLEANUP_READY="$deadline_cleanup_ready"
    fi
    deadline_before="$(tree_state "$ctx")"
    in_shell_stdin() {
        "$@" <&0 &
        remote=$!
        printf '%s\n' "$remote" > "$deadline_dir/remote"
        wait "$remote"
    }
    deadline_hash="$payload_hash"
    # Fail before reading input, so the nested cleanup is already hanging
    # before the direct shell is killed, rather than only after deadline TERM.
    if [ "$deadline_cleanup" = killed ]; then deadline_hash=invalid; fi
    stage_miner_files_on_volume "$root/out/miner" "$root/out/bin" "$ctx" "$root" published "$deadline_hash" \
        <&"$deadline_input" >&"$deadline_output" 2> "$deadline_dir/helper.log" &
    helper=$!
    (
        if ! IFS= read -r -t 9 reply <&"$deadline_done"; then
            printf 'timeout\n' > "$deadline_dir/timeout"
            if [ -f "$deadline_dir/direct-pid" ]; then
                direct="$(cat "$deadline_dir/direct-pid")"
                kill -KILL -- "-$direct" 2>/dev/null || : # Bound a broken transaction fixture.
            fi
            if [ -f "$deadline_dir/remote" ]; then
                remote="$(cat "$deadline_dir/remote")"
                kill -KILL "$remote" 2>/dev/null || :
            fi
            kill -KILL "$helper" 2>/dev/null || :
        fi
    ) &
    watchdog=$!
    IFS= read -r -t 5 size <&"$deadline_output" || fail "deadline helper never copied the signer"
    command flock -n -x "$root/.publish.lock" true && fail "deadline fixture never held the lock"
    started=$SECONDS
    if [ "$deadline_cleanup" = killed ]; then
        IFS= read -r -t 5 event <&"$deadline_cleanup_ready" || fail "cleanup never hung before direct-shell death"
        direct="$(cat "$HUNG_DIRECT_PID")"
        cleanup_pid="$(cat "$HUNG_CLEANUP_PID")"
        [ "$direct" != "$cleanup_pid" ] && process_running "$direct" && process_running "$cleanup_pid" \
            || fail "fixture did not separate the direct shell from its cleanup child"
        [ -d "$(cat "$HUNG_CLEANUP_PATH")" ] || fail "removal completed before hanging"
        kill -KILL "$direct"
        command flock -n -x "$root/.publish.lock" true && fail "direct-shell death released the nested child's lock"
    fi
    rc=0
    wait "$helper" || rc=$?
    printf 'done\n' >&"$deadline_done"
    wait "$watchdog" || fail "deadline watchdog failed"
    [ ! -e "$deadline_dir/timeout" ] && [ $((SECONDS - started)) -le "$((MINER_STAGE_TIMEOUT + 1))" ] \
        || fail "helper exceeded its total bound"
    [ "$rc" = 137 ] || fail "helper deadline lost its group-kill status: $rc"
    grep -Fq 'helper deadline' "$deadline_dir/helper.log" || fail "helper deadline was not reported"
    [ "$deadline_before" = "$(tree_state "$ctx")" ] || fail "deadline replaced the previous context"
    command flock -n -x "$root/.publish.lock" true || fail "helper deadline left the root locked"
    if [ "$deadline_cleanup" != normal ]; then
        [ -f "$HUNG_CLEANUP_PID" ] || fail "cleanup did not enter its hanging removal"
        cleanup_pid="$(cat "$HUNG_CLEANUP_PID")"
        if process_running "$cleanup_pid"; then fail "deadline left the cleanup process holding a descriptor"; fi
        leftover="$(cat "$HUNG_CLEANUP_PATH")"
        [ -d "$leftover/context" ] || fail "fixture removed its temporary before hanging"
        unset -f rm
        # A forced kill cannot finish a hung removal. The next staging must
        # collect the actual expired residue under the exclusive lock.
        touch -d "@$(( $(date +%s) - MINER_STAGE_TIMEOUT - 1 ))" "$leftover"
        stage_fixture "$root/out/miner" "$root/out/bin" "$ctx" "$root" published
    fi
    assert_no_miner_transaction
    exec {deadline_input}>&-
    exec {deadline_output}>&-
    exec {deadline_done}>&-
    exec {deadline_cleanup_ready}>&-
)
ok "the helper watchdog bounds $deadline_cleanup cleanup, releases the lock and permits expired-residue recovery"
done

# A watchdog that exits without readiness must never start transaction code
# or create its lock. Exercise the same function transport as every helper.
(
    watchdog_dir="$scratch/watchdog-startup"
    mkdir -p "$watchdog_dir/tmp"
    export TMPDIR="$watchdog_dir/tmp"
    helper_watchdog() { return 17; }
    started=$SECONDS
    refuses helper_command_on_volume 7 "watchdog startup" '
        exec {lock}> "$1/lock"
        flock -x "$lock" || exit 1
        printf "entered\n" > "$1/entered"
        sleep 300
    ' "$watchdog_dir" < /dev/null
    [ $((SECONDS - started)) -le 2 ] || fail "missing watchdog was not noticed promptly"
    grep -Fq 'watchdog did not become ready; transaction not started' "$scratch/refusal.log" \
        || fail "missing watchdog lacked a startup refusal"
    [ ! -e "$watchdog_dir/lock" ] && [ ! -e "$watchdog_dir/entered" ] \
        || fail "transaction acquired a lock without watchdog readiness"
    [ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ] || fail "watchdog startup failure left helper state"
)
ok "a watchdog that never becomes ready refuses before transaction code or lock acquisition"

# Observe real kernel group membership, then either kill only the watchdog
# or end the direct transaction shell while the watchdog still pins the ID.
for watchdog_case in dying pinned; do
(
    watchdog_dir="$scratch/watchdog-$watchdog_case"
    mkdir -p "$watchdog_dir/tmp"
    mkfifo "$watchdog_dir/ready" "$watchdog_dir/done"
    exec {watchdog_ready}<> "$watchdog_dir/ready"
    exec {watchdog_done}<> "$watchdog_dir/done"
    export TMPDIR="$watchdog_dir/tmp" WATCHDOG_IDS="$watchdog_dir/ids"
    eval "$(declare -f helper_watchdog | sed '1s/helper_watchdog/fixture_watchdog/')"
    export -f fixture_watchdog
    helper_watchdog() {
        printf '%s %s\n' "$BASHPID" "$1" > "$WATCHDOG_IDS"
        fixture_watchdog "$@"
    }
    helper_command_on_volume 7 "watchdog $watchdog_case" '
        exec {lock}> "$1/lock"
        flock -x "$lock" || exit 1
        printf "%s\n" "$BASHPID" > "$1/transaction"
        printf "ready\n" > "$1/ready"
        exec sleep 300
    ' "$watchdog_dir" < /dev/null > "$watchdog_dir/helper.log" 2>&1 &
    helper=$!
    IFS= read -r -t 5 event <&"$watchdog_ready" || fail "watchdog fixture never held its lock"
    read -r watchdog_pid guarded_group < "$WATCHDOG_IDS"
    transaction_pid="$(cat "$watchdog_dir/transaction")"
    [ "$(command awk '{ print $5 }' "/proc/$watchdog_pid/stat")" = "$guarded_group" ] \
        && [ "$(command awk '{ print $5 }' "/proc/$transaction_pid/stat")" = "$guarded_group" ] \
        || fail "watchdog is outside the transaction group"
    command flock -n -x "$watchdog_dir/lock" true && fail "watchdog fixture never acquired its lock"
    (
        if ! IFS= read -r -t 9 reply <&"$watchdog_done"; then
            printf 'timeout\n' > "$watchdog_dir/timeout"
            if process_running "$watchdog_pid" || process_running "$guarded_group"; then
                kill -KILL -- "-$guarded_group" 2>/dev/null || : # End this fixture's still-owned group.
            fi
            kill -KILL "$helper" 2>/dev/null || : # Reap a broken outer waiter too.
        fi
    ) &
    fixture_timer=$!
    started=$SECONDS
    if [ "$watchdog_case" = dying ]; then
        kill -KILL "$watchdog_pid"
    else
        kill -KILL "$transaction_pid"
        # Membership itself prevents PGID reuse, even once the direct
        # transaction has died. A fresh session must have a different ID.
        process_running "$watchdog_pid" || fail "transaction death ended its watchdog"
        [ "$(command awk '{ print $5 }' "/proc/$watchdog_pid/stat")" = "$guarded_group" ] \
            || fail "watchdog stopped holding the guarded group ID"
        setsid "$BASH" -c '[ "$$" != "$1" ]' bash "$guarded_group" \
            || fail "a new session reused a group ID held by the watchdog"
    fi
    rc=0
    wait "$helper" || rc=$?
    printf 'done\n' >&"$watchdog_done"
    wait "$fixture_timer" || fail "watchdog fixture timer failed"
    [ ! -e "$watchdog_dir/timeout" ] || fail "watchdog fixture outlived its bound"
    if [ "$watchdog_case" = dying ]; then
        [ "$rc" = 1 ] && [ $((SECONDS - started)) -le 2 ] \
            || fail "watchdog death left the transaction until its deadline"
        grep -Fq 'watchdog ended before the transaction group' "$watchdog_dir/helper.log" \
            || fail "watchdog death was not reported"
    else
        [ "$rc" = 137 ] && grep -Fq 'helper deadline' "$watchdog_dir/helper.log" \
            || fail "pinned watchdog did not finish its deadline"
    fi
    if process_running "$transaction_pid" || process_running "$watchdog_pid"; then
        fail "watchdog fixture left a guarded process alive"
    fi
    command flock -n -x "$watchdog_dir/lock" true || fail "watchdog fixture left the lock held"
    [ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ] || fail "watchdog fixture left helper state"
    exec {watchdog_ready}>&-
    exec {watchdog_done}>&-
)
ok "the watchdog handles $watchdog_case with group membership, bounded termination and a released lock"
done

# A broken output connection must enter the helper's cleanup as well.
(
    pipe_before="$(tree_state "$ctx")"
    cat() {
        if [ "$#" = 1 ] && [ "$1" = "$transaction/context/bin/signet-slh-sign" ]; then
            kill -PIPE "$BASHPID"
            return 141
        fi
        command cat "$@"
    }
    rc=0
    stage_fixture "$root/out/miner" "$root/out/bin" "$ctx" "$root" published || rc=$?
    [ "$rc" = 141 ] || fail "broken helper output lost its signal status: $rc"
    [ "$pipe_before" = "$(tree_state "$ctx")" ] || fail "broken helper output changed the context"
)
assert_no_miner_transaction
ok "broken helper output cleans its private transaction and releases the lock"

(
    check_streamed() { "$@" > /dev/null; }
    # The helper commits, but the exec connection loses its completion receipt.
    in_shell_stdin() { "$@" || return $?; return 7; }
    refuses collect_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published "$producer"
)
grep -Fxq "producer archive sha256: $payload_hash" "$ctx/PROVENANCE.txt" || fail "committed staging omitted the archive hash"
verify_published_files "$ctx" "$ctx/PROVENANCE.txt" context/ || fail "lost receipt left an incomplete context"
retry_before="$(tree_state "$ctx")"
retry_metadata="$(find "$ctx" -printf '%y %m %i %T@ %P\n' | LC_ALL=C sort)"
# A fresh host snapshot has new timestamps, which must not change its archive.
touch -m -d @2 "$producer/Dockerfile.miner"
(
    check_streamed() {
        "$@" > "$scratch/streamed-signer"
        same_file "$stage/signet-slh-sign" "$scratch/streamed-signer" || fail "host checked another signer"
        command flock -n -x "$root/.publish.lock" true && fail "host check ran without the staging lock"
        return 0
    }
    collect_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published "$producer"
) > "$scratch/streamed-staging.log" 2>&1
verify_published_files "$ctx" "$ctx/PROVENANCE.txt" context/ || fail "streamed staging hashes"
grep -Fq 'miner staging already done' "$scratch/streamed-staging.log" || fail "same-archive retry did not report staging already done"
[ "$retry_before" = "$(tree_state "$ctx")" ] \
    && [ "$retry_metadata" = "$(find "$ctx" -printf '%y %m %i %T@ %P\n' | LC_ALL=C sort)" ] \
    || fail "same-archive retry changed context names, modes, bytes, inodes or modification times"
# The helper also accepts the exact archive twice without the host transport.
stage_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published "$payload_hash" \
    < "$payload" > "$scratch/repeated-staging.log"
grep -Fq 'miner staging already done' "$scratch/repeated-staging.log" || fail "direct same-archive retry was not idempotent"
[ "$retry_before" = "$(tree_state "$ctx")" ] \
    && [ "$retry_metadata" = "$(find "$ctx" -printf '%y %m %i %T@ %P\n' | LC_ALL=C sort)" ] \
    || fail "direct same-archive retry rewrote the context"
assert_no_miner_transaction
ok "a lost completion receipt is resolved by retrying the same archive without rewriting the context"

# A matching receipt cannot make corrupted context bytes acceptable.
printf 'corrupt staged input\n' >> "$ctx/demo/ark0.py"
corrupt_retry_before="$(tree_state "$ctx")"
refuses stage_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published "$payload_hash" < "$payload"
[[ "$(cat "$scratch/refusal.log")" = *"sha256 differs"* ]] || fail "matching archive bypassed context verification"
[ "$corrupt_retry_before" = "$(tree_state "$ctx")" ] || fail "corrupt retry rewrote the existing context"
cp -p "$producer/demo/ark0.py" "$ctx/demo/ark0.py"
assert_no_miner_transaction
ok "an idempotent retry still refuses a context whose files differ from provenance"

# A changed archive after that retry must still install a complete replacement.
replacement_payload="$scratch/replacement-producer.tar"
tar -C "$second_producer" -cf "$replacement_payload" --mtime=@0 --owner=0 --group=0 --numeric-owner \
    Dockerfile.miner miner-entrypoint.sh check-signer.sh demo/ark0.py demo/miner_loop.sh
replacement_hash="$(sha256sum < "$replacement_payload")"
replacement_hash="${replacement_hash%% *}"
[ "$replacement_hash" != "$payload_hash" ] || fail "replacement archive did not differ"
stage_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published "$replacement_hash" \
    < "$replacement_payload" > "$scratch/replacement-staging.log"
if grep -Fq 'miner staging already done' "$scratch/replacement-staging.log"; then fail "different archive was skipped"; fi
grep -Fxq "producer archive sha256: $replacement_hash" "$ctx/PROVENANCE.txt" || fail "replacement archive hash was not recorded"
for file in Dockerfile.miner miner-entrypoint.sh check-signer.sh demo/ark0.py demo/miner_loop.sh; do
    same_file "$second_producer/$file" "$ctx/$file" || fail "replacement archive did not install $file"
done
verify_published_files "$ctx" "$ctx/PROVENANCE.txt" context/ || fail "replacement archive context hashes"
assert_no_miner_transaction
ok "a different archive after an idempotent retry replaces the context and its archive hash"

# The same producer archive must still stage a later passing publication.
publish_binaries "$root" "$second_stage" "$second_prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
stage_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published "$replacement_hash" \
    < "$replacement_payload" > "$scratch/new-publication-staging.log"
if grep -Fq 'miner staging already done' "$scratch/new-publication-staging.log"; then fail "a new publication was skipped"; fi
check_fixture_identity "$ctx/bin" "$ctx/PROVENANCE.txt" bitcoin-cli bitcoin-util signet-slh-sign
verify_published_files "$ctx" "$ctx/PROVENANCE.txt" context/ || fail "new publication staging hashes"
publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
stage_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published "$payload_hash" < "$payload" > /dev/null
ok "unchanged producer inputs still stage the binaries of a new publication"
transfer_before="$(tree_state "$ctx")"
(
    check_streamed() { "$@" > /dev/null; return 17; }
    refuses collect_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published "$producer"
)
[ "$transfer_before" = "$(tree_state "$ctx")" ] || fail "failed signer check changed the context"
assert_no_miner_transaction
(
    check_streamed() { "$@" > /dev/null; }
    # A completely valid archive followed by producer failure must never
    # start the helper, even though tar extraction would have succeeded.
    tar() { command tar "$@" || return 1; return 7; }
    in_shell_stdin() { printf 'started\n' > "$scratch/failed-producer-started"; "$@"; }
    refuses collect_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published "$producer"
)
[ ! -e "$scratch/failed-producer-started" ] || fail "a failed tar producer started the helper"
[ "$transfer_before" = "$(tree_state "$ctx")" ] || fail "failed producer changed the context"
assert_no_miner_transaction
ok "a failed signer or a valid archive from a failing producer preserves the previous context"

wrong_hash="$(printf 'wrong archive\n' | sha256sum)"
wrong_hash="${wrong_hash%% *}"
refuses stage_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published "$wrong_hash" < "$payload"
[[ "$(cat "$scratch/refusal.log")" = *"producer archive sha256 mismatch"* ]] || fail "archive hash mismatch was not identified"
[ "$transfer_before" = "$(tree_state "$ctx")" ] || fail "hash mismatch changed the context"
head -c 512 "$payload" > "$scratch/short-producer.tar"
refuses stage_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published "$payload_hash" < "$scratch/short-producer.tar"
[ "$transfer_before" = "$(tree_state "$ctx")" ] || fail "short archive changed the context"
(
    check_streamed() { "$@" > /dev/null; }
    # Model an exec connection that delivers a prefix, then fails. The
    # receiver still runs and must reject the incomplete archive itself.
    in_shell_stdin() { head -c 512 | "$@"; return 7; }
    refuses collect_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published "$producer"
)
[ "$transfer_before" = "$(tree_state "$ctx")" ] || fail "transport failure changed the context"
assert_no_miner_transaction
ok "archive hash mismatch, short input and failed transport preserve names, modes and context bytes"
(
    check_streamed() { "$@" > /dev/null; }
    cat() {
        command cat "$@" || return 1
        if [ "$#" = 1 ] && [[ "$1" = */producer.tar ]]; then return 7; fi
    }
    refuses collect_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published "$producer"
)
[ "$transfer_before" = "$(tree_state "$ctx")" ] || fail "a complete archive from a failed send changed the context"
assert_no_miner_transaction
ok "a complete archive from a failed send lacks commit confirmation and cannot replace the context"

# A transport that fails before its connected line must hit the handshake
# bound. Shorten only that test wait, as with the contended flock fixtures.
(
    printf() {
        if [ "$1" = 'connected\n' ]; then return 7; fi
        command printf "$@"
    }
    read() {
        if [ "${1:-}" = -r ] && [ "${2:-}" = -t ] && [ "${3:-}" = 60 ]; then
            builtin read -r -t 0.1 "$4"
        else
            builtin read "$@"
        fi
    }
    check_streamed() { "$@" > /dev/null; }
    refuses collect_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published "$producer"
    [[ "$(cat "$scratch/refusal.log")" = *"did not open its FIFOs within 60 seconds"* ]] || fail "FIFO handshake lacked its bound"
)
[ "$transfer_before" = "$(tree_state "$ctx")" ] || fail "failed FIFO handshake changed the context"
assert_no_miner_transaction
ok "a transport that never opens the exchange fails at the FIFO handshake bound"
# A payload that replaces an attested binary cannot simply hash itself as valid.
bad_producer="$scratch/bad-producer"
mkdir -p "$bad_producer"
cp -r "$producer/." "$bad_producer/"
mkdir -p "$bad_producer/bin"
printf 'replaced signer\n' > "$bad_producer/bin/signet-slh-sign"
tar -C "$bad_producer" -cf "$scratch/bad-producer.tar" .
bad_hash="$(sha256sum < "$scratch/bad-producer.tar")"
refuses stage_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published "${bad_hash%% *}" \
    < "$scratch/bad-producer.tar"
[ "$transfer_before" = "$(tree_state "$ctx")" ] || fail "replaced staged binary changed the context"
assert_no_miner_transaction
stage_fixture "$root/out/miner" "$root/out/bin" "$ctx" "$root" published
ok "one locked helper checks the signer, verifies the complete archive and rechecks attested inputs before commit"

# A failed directory installation must restore the previous context while
# the same root lock is still held, including its marker and modes.
install_before="$(tree_state "$ctx")"
(
    mv() {
        if [ "${1:-}" = -T ] && [ "${2:-}" = -- ] && [ "${3:-}" = "$transaction/context" ] && [ "${4:-}" = "$target" ]; then
            printf 'attempted\n' > "$scratch/miner-install-attempted"
            return 7
        fi
        command mv "$@"
    }
    # Force a replacement so the idempotent path cannot bypass this mv fake.
    producer="$second_producer"
    refuses stage_fixture "$root/out/miner" "$root/out/bin" "$ctx" "$root" published
)
[ -f "$scratch/miner-install-attempted" ] || fail "final directory rename fake was not exercised"
[ "$install_before" = "$(tree_state "$ctx")" ] || fail "failed context install did not restore the previous context"
assert_no_miner_transaction
ok "a failed final directory rename restores the complete previous context under its lock"
# Signal the collector itself, rather than its whole process group. A separate
# watchdog makes a hung FIFO or unreaped transfer a test failure within seven
# seconds; the production cleanup allows five seconds for its owned group.
for signal_phase in before during after; do
    (
        signal_tmp="$scratch/signal-$signal_phase"
        mkdir -p "$signal_tmp"
        export TMPDIR="$signal_tmp"
        mkfifo "$scratch/signal-ready-$signal_phase" "$scratch/signal-release-$signal_phase" "$scratch/signal-done-$signal_phase"
        exec {signal_ready}<> "$scratch/signal-ready-$signal_phase"
        exec {signal_release}<> "$scratch/signal-release-$signal_phase"
        exec {signal_done}<> "$scratch/signal-done-$signal_phase"
        signal_before="$(tree_state "$ctx")"
        check_streamed() { "$@" > /dev/null; }
        if [ "$signal_phase" = before ]; then
            mkfifo() {
                command mkfifo "$@" || return 1
                printf 'ready\n' >&"$signal_ready"
                IFS= read -r -t 10 reply <&"$signal_release" || return 1
            }
        fi
        if [ "$signal_phase" = during ]; then
            cat() {
                if [ "$#" = 1 ] && [[ "$1" = "$signal_tmp/"*/producer.tar ]]; then
                    command head -c 512 "$1" || return 1
                    printf 'ready\n' >&"$signal_ready"
                    IFS= read -r -t 10 reply <&"$signal_release" || return 1
                else
                    command cat "$@"
                fi
            }
        fi
        in_shell_stdin() {
            printf '%s\n' "$BASHPID" > "$scratch/signal-transport-$signal_phase"
            "$@" || return $?
            if [ "$signal_phase" = after ]; then
                printf 'ready\n' >&"$signal_ready"
                IFS= read -r -t 10 reply <&"$signal_release" || return 1
            fi
        }
        signal_upload="$scratch/signal-upload-$signal_phase"
        mkdir -p "$signal_upload"
        (
            trap 'rm -rf -- "$signal_upload"' EXIT
            collect_miner_files "$root/out/miner" "$root/out/bin" "$ctx" "$root" published "$producer"
        ) > "$scratch/signal-$signal_phase.log" 2>&1 &
        collector=$!
        IFS= read -r -t 10 event <&"$signal_ready" || fail "signal fixture did not reach $signal_phase"
        (
            if ! IFS= read -r -t 7 reply <&"$signal_done"; then
                printf 'timeout\n' > "$scratch/signal-timeout-$signal_phase"
                kill -KILL "$collector" 2>/dev/null || : # Ensure the failed fixture can be reaped.
            fi
        ) &
        watchdog=$!
        started=$SECONDS
        kill -TERM "$collector"
        rc=0
        wait "$collector" || rc=$?
        printf 'done\n' >&"$signal_done"
        wait "$watchdog" || fail "signal watchdog failed"
        [ ! -e "$scratch/signal-timeout-$signal_phase" ] && [ $((SECONDS - started)) -lt 7 ] \
            || fail "signal $signal_phase exceeded its cancellation bound"
        [ "$rc" = 143 ] || fail "signal $signal_phase lost its status: $rc"
        if [ "$signal_phase" != after ]; then
            [ "$signal_before" = "$(tree_state "$ctx")" ] || fail "signal $signal_phase changed the context"
        else
            verify_published_files "$ctx" "$ctx/PROVENANCE.txt" context/ || fail "signal after transfer left an incomplete context"
        fi
        [ -z "$(find "$signal_tmp" -mindepth 1 -print -quit)" ] || fail "signal $signal_phase left local transfer files"
        if [ -f "$scratch/signal-transport-$signal_phase" ]; then
            transport_pid="$(command cat "$scratch/signal-transport-$signal_phase")"
            if process_running "$transport_pid"; then fail "signal $signal_phase left the transport alive"; fi
        fi
        [ ! -e "$signal_upload" ] || fail "signal $signal_phase bypassed the caller upload cleanup"
        assert_no_miner_transaction
        exec {signal_ready}>&-
        exec {signal_release}>&-
        exec {signal_done}>&-
    )
    ok "signal $signal_phase the transfer exits within the bound, reaps transport and leaves no temporary files or lock"
done

# Run all four complete host entry points with fixture inputs. Their fake cluster
# stops at readiness, before any remote execution or signer check.
(
    host_scripts="$scratch/host-scripts"
    host_bin="$scratch/host-bin"
    host_repo="$scratch/host-repo"
    mkdir -p "$host_scripts/ark0/producer" "$host_bin" "$host_repo/patches"
    printf 'patch fixture\n' > "$host_repo/patches/fixture.patch"
    ( cd "$host_repo/patches" && sha256sum -b fixture.patch > ../SHA256SUMS )
    cp "$HERE/stage-miner.sh" "$HERE/run-build.sh" "$HERE/seed.sh" "$HERE/build-image.sh" "$HERE/common.sh" "$HERE/build-support.sh" "$HERE/Dockerfile.builder" "$HERE/Dockerfile.node" "$host_scripts/"
    cp "$producer/demo/ark0.py" "$producer/demo/miner_loop.sh" "$host_scripts/ark0/producer/"
    cp "$producer/Dockerfile.miner" "$producer/miner-entrypoint.sh" "$producer/check-signer.sh" "$host_scripts/"
    cat > "$host_bin/python3" <<'SCRIPT'
#!/usr/bin/env bash
exit 99
SCRIPT
    cat > "$host_bin/kubectl" <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
for arg; do
    if [ "$arg" = wait ]; then
        printf '%s\n' "$BASHPID" > "$HOST_WAIT_PID"
        printf '%s\n' "$PPID" > "$HOST_WORKER_PID"
        printf 'ready\n' > "$HOST_READY"
        exec sleep 300
    fi
done
SCRIPT
    chmod 755 "$host_bin/python3" "$host_bin/kubectl"
    for script in stage-miner.sh run-build.sh seed.sh build-image.sh; do
        args=()
        if [ "$script" = build-image.sh ]; then args=(node); fi
        host_tmp="$scratch/host-wait-$script"
        mkdir -p "$host_tmp"
        mkfifo "$scratch/host-ready-$script" "$scratch/host-done-$script"
        exec {host_ready}<> "$scratch/host-ready-$script"
        exec {host_done}<> "$scratch/host-done-$script"
        env -u CONTEXT_ROOT -u BUILT_BIN -u BUILT_TREE -u BASH_ENV \
            WORK=/work PUBLISH_ROOT=/work/pub/m5pre REPO_ROOT="$host_repo" \
            PATH="$host_bin:$PATH" TMPDIR="$host_tmp" KUBECTL="$host_bin/kubectl" BUILDER_IMAGE_REF=fixture \
            HOST_WAIT_PID="$scratch/host-wait-pid-$script" HOST_WORKER_PID="$scratch/host-worker-pid-$script" \
            HOST_READY="$scratch/host-ready-$script" \
            "$BASH" "$host_scripts/$script" "${args[@]}" > "$scratch/host-wait-$script.log" 2>&1 &
        host=$!
        IFS= read -r -t 10 event <&"$host_ready" || fail "$script did not reach kubectl wait"
        (
            if ! IFS= read -r -t 7 reply <&"$host_done"; then
                printf 'timeout\n' > "$scratch/host-timeout-$script"
                worker="$(cat "$scratch/host-worker-pid-$script")"
                sleeper="$(cat "$scratch/host-wait-pid-$script")"
                kill -KILL -- "-$worker" 2>/dev/null || : # Bound a broken host fixture.
                kill -KILL "$sleeper" 2>/dev/null || :
                kill -KILL "$host" 2>/dev/null || :
            fi
        ) &
        watchdog=$!
        started=$SECONDS
        kill -TERM "$host"
        rc=0
        wait "$host" || rc=$?
        printf 'done\n' >&"$host_done"
        wait "$watchdog" || fail "$script readiness watchdog failed"
        [ ! -e "$scratch/host-timeout-$script" ] && [ $((SECONDS - started)) -lt 7 ] \
            || fail "$script deferred its signal during kubectl wait"
        [ "$rc" = 143 ] || fail "$script lost its readiness cancellation status: $rc"
        sleeper="$(cat "$scratch/host-wait-pid-$script")"
        if process_running "$sleeper"; then fail "$script left its readiness child alive"; fi
        [ -z "$(find "$host_tmp" -mindepth 1 -print -quit)" ] || fail "$script left an upload after readiness cancellation"
        exec {host_ready}>&-
        exec {host_done}>&-
        ok "$script cancels a sleeping kubectl wait within the bound and removes its snapshot"
    done

    # DEBUG runs in the entry shell immediately before allocation, or at its
    # next command after allocation. Assert the traps exist at both boundaries.
    cat > "$scratch/host-allocation-env" <<'SCRIPT'
host_allocation_signal() {
    local command="$1"
    [ "${HOST_ALLOCATION_SENT:-0}" = 0 ] || return 0
    if [ "$HOST_ALLOCATION_PHASE" = before ]; then
        [ "$command" = 'upload="$(mktemp -d)"' ] || return 0
    else
        [ -n "${upload:-}" ] && [ -d "$upload" ] || return 0
    fi
    [ -n "$(trap -p EXIT)" ] && [ -n "$(trap -p HUP)" ] \
        && [ -n "$(trap -p INT)" ] && [ -n "$(trap -p TERM)" ] || exit 97
    HOST_ALLOCATION_SENT=1
    trap - DEBUG
    printf 'armed\n' > "$HOST_ALLOCATION_MARKER"
    kill -TERM "$BASHPID"
}
trap 'host_allocation_signal "$BASH_COMMAND"' DEBUG
SCRIPT
    for script in stage-miner.sh run-build.sh seed.sh; do
        for phase in before after; do
            host_tmp="$scratch/host-allocation-$script-$phase"
            mkdir -p "$host_tmp"
            rc=0
            timeout --kill-after=5 7 env -u CONTEXT_ROOT -u BUILT_BIN -u BUILT_TREE \
                WORK=/work PUBLISH_ROOT=/work/pub/m5pre REPO_ROOT="$host_repo" \
                PATH="$host_bin:$PATH" TMPDIR="$host_tmp" KUBECTL="$host_bin/kubectl" BUILDER_IMAGE_REF=fixture \
                BASH_ENV="$scratch/host-allocation-env" HOST_ALLOCATION_PHASE="$phase" \
                HOST_ALLOCATION_MARKER="$scratch/host-allocation-marker-$script-$phase" \
                "$BASH" "$host_scripts/$script" > "$scratch/host-allocation-$script-$phase.log" 2>&1 || rc=$?
            [ "$rc" = 143 ] && [ -f "$scratch/host-allocation-marker-$script-$phase" ] \
                || fail "$script did not arm cleanup $phase temporary allocation (exit $rc)"
            [ -z "$(find "$host_tmp" -mindepth 1 -print -quit)" ] || fail "$script left a temporary on an immediate signal"
        done
        ok "$script handles a signal before and immediately after temporary allocation without leftovers"
    done
)

# A password-requiring sudo must refuse -n immediately. Without -n this fake
# would stop at a prompt; the outer bound makes that a deterministic failure.
(
    sudo_bin="$scratch/sudo-bin"
    mkdir -p "$sudo_bin"
    cat > "$sudo_bin/sudo" <<'SCRIPT'
#!/usr/bin/env bash
if [ "${1:-}" = -n ]; then
    printf 'noninteractive\n' >> "$SUDO_ATTEMPTS"
    printf 'sudo: a password is required\n' >&2
    exit 1
fi
printf 'prompted\n' > "$SUDO_PROMPTED"
exec sleep 300
SCRIPT
    chmod 755 "$sudo_bin/sudo"
    for script in run-build.sh stage-miner.sh seed.sh build-image.sh; do
        args=()
        if [ "$script" = build-image.sh ]; then args=(node); fi
        sudo_tmp="$scratch/sudo-$script"
        mkdir -p "$sudo_tmp"
        started=$SECONDS
        rc=0
        timeout --kill-after=1 4 env -u CONTEXT_ROOT -u BUILT_BIN -u BUILT_TREE -u BASH_ENV \
            WORK=/work PUBLISH_ROOT=/work/pub/m5pre REPO_ROOT="$scratch/host-repo" \
            PATH="$sudo_bin:$scratch/host-bin:$PATH" TMPDIR="$sudo_tmp" \
            KUBECTL='sudo k3s kubectl -n p2mr-build' CTR='sudo k3s ctr -n k8s.io' BUILDER_IMAGE_REF=fixture \
            SUDO_ATTEMPTS="$scratch/sudo-attempts" SUDO_PROMPTED="$scratch/sudo-prompted" \
            "$BASH" "$scratch/host-scripts/$script" "${args[@]}" \
            > "$scratch/sudo-$script.log" 2>&1 || rc=$?
        [ "$rc" = 1 ] && [ $((SECONDS - started)) -lt 4 ] || fail "$script waited for sudo authorization"
        [ ! -e "$scratch/sudo-prompted" ] || fail "$script allowed sudo to ask for a password"
        [ -z "$(find "$sudo_tmp" -mindepth 1 -print -quit)" ] || fail "$script left a snapshot after sudo refusal"
    done
    # Exercise both command variables in the foreground as well, including
    # an absolute sudo path and an override already containing -n.
    for command_var in KUBECTL CTR; do
        for sudo_command in 'sudo k3s' 'sudo -n k3s' "$sudo_bin/sudo k3s"; do
            for namespace in "" "-n fixture"; do
                rc=0
                timeout --kill-after=1 4 env -u BASH_ENV PATH="$sudo_bin:$PATH" \
                    KUBECTL="$sudo_command kubectl${namespace:+ $namespace}" \
                    CTR="$sudo_command ctr${namespace:+ $namespace}" \
                    SUDO_ATTEMPTS="$scratch/sudo-attempts" SUDO_PROMPTED="$scratch/sudo-prompted" \
                    "$BASH" -c '. "$1"; command_var="$2"; ${!command_var} version' \
                    bash "$HERE/common.sh" "$command_var" > "$scratch/sudo-foreground.log" 2>&1 || rc=$?
                [ "$rc" = 1 ] || fail "$command_var did not fail immediately with noninteractive sudo"
            done
        done
    done
    [ "$(wc -l < "$scratch/sudo-attempts")" -eq 16 ] || fail "sudo coverage missed a command"
    [ ! -e "$scratch/sudo-prompted" ] || fail "a foreground command asked for a password"
    env -u BASH_ENV KUBECTL=kubectl CTR=ctr "$BASH" -c '
        . "$1"
        [ "$(noninteractive_sudo_command "env sudo k3s ctr -n k8s.io")" = "env sudo k3s ctr -n k8s.io" ] &&
        [ "$(noninteractive_sudo_command "sudo k3s ctr -n k8s.io")" = "sudo -n k3s ctr -n k8s.io" ]
    ' bash "$HERE/common.sh" || fail "sudo normalization scanned beyond the first word"
)
ok "all host entries and both namespace-bearing command overrides refuse password-requiring sudo immediately"

printf 'context sentinel\n' > "$ctx/sentinel"
printf 'changed published framework\n' >> "$root/out/miner/test/functional/test_framework/__init__.py"
refuses stage_fixture "$root/out/miner" "$root/out/bin" "$ctx" "$root" published
[[ "$(cat "$scratch/refusal.log")" = *"sha256 differs"* ]] || fail "wrong changed source reason"
[ -f "$ctx/sentinel" ] || fail "source refusal removed the context"
cp "$src/test/functional/test_framework/__init__.py" "$root/out/miner/test/functional/test_framework/__init__.py"
printf 'unlisted\n' > "$root/out/miner/test/functional/test_framework/extra.py"
refuses stage_fixture "$root/out/miner" "$root/out/bin" "$ctx" "$root" published
rm "$root/out/miner/test/functional/test_framework/extra.py"
older="$WORK/pub/older"
mkdir -p "$older/out/bin"
cp "$stage/"* "$older/out/bin/"
refuses stage_fixture "$older/out/miner" "$older/out/bin" "$ctx" "$older" published
[[ "$(cat "$scratch/refusal.log")" = *"publish again, or set BUILT_TREE explicitly"* ]] || fail "missing migration advice"
[ -f "$ctx/sentinel" ] || fail "old publication refusal removed the context"
ok "changed or unlisted published miner files and older roots are refused before deletion"

# An operator-owned tree keeps its explicit meaning, without a HEAD check.
named="$WORK/named-tree"
mkdir -p "$named"
cp -r "$root/out/miner/contrib" "$root/out/miner/test" "$named/"
printf 'operator edit\n' >> "$named/contrib/signet/miner"
stage_fixture "$named" "$root/out/bin" "$ctx" "$root" tree > "$scratch/tree.log" 2>&1
[[ "$(cat "$scratch/tree.log")" = *"WARNING: BUILT_TREE=$named is not checked"* ]] || fail "unchecked tree warning missing"
same_file "$named/contrib/signet/miner" "$ctx/bitcoin/contrib/signet/miner" || fail "explicit tree ignored"
ok "an explicit unchecked tree stages with one loud warning"

# Change a source after its first check but before cp: only a matching staged
# copy may proceed. A failure preserves the previous complete context.
copied_before="$(tree_state "$ctx")"
(
    cp() {
        if [ "${2:-}" = "$root/out/miner/contrib/signet/miner" ]; then
            printf 'changed during copy\n' >> "$2"
        fi
        command cp "$@"
    }
    refuses stage_fixture "$root/out/miner" "$root/out/bin" "$ctx" "$root" published
)
[ "$copied_before" = "$(tree_state "$ctx")" ] || fail "changed staged copy replaced the previous context"
cp "$src/contrib/signet/miner" "$root/out/miner/contrib/signet/miner"
ok "miner staging rechecks the copied files"

images="$root/img"
source_context="$root/imgctx/node"
assert_no_private_context() {
    local file
    shopt -s nullglob dotglob
    for file in "$images"/.context-*; do fail "private context survived: $file"; done
}
consume_private_context() {
    local private="$1"
    [ "$private" != "$source_context" ] && [ -d "$private" ] || fail "not a private context"
    [ "$(( $(date +%s) - $(stat -c %Y -- "$private") ))" -le "$HELPER_TIMEOUT" ] \
        || fail "an old source timestamp made a fresh private context look expired"
    printf '%s\n' "$private" > "$scratch/private-path"
    printf 'publication changed after verification\n' > "$source_context/bin/bitcoind"
    same_file "$stage/bitcoind" "$private/bin/bitcoind" || fail "build reads the mutable context"
    verify_published_files "$private" "$private/PROVENANCE.txt" context/ || fail "private hashes changed"
}
touch -d @0 "$source_context"
with_image_context "$root" "$source_context" "$images" node true consume_private_context
assert_no_private_context
[ ! -e "$(cat "$scratch/private-path")" ] || fail "successful build left a private copy"
cp "$stage/bitcoind" "$source_context/bin/bitcoind"
ok "image consumption stays on the verified copy after publication changes, then removes it"

callback_must_not_run() {
    printf 'called\n' > "$scratch/unverified-callback"
    fail "unverified context reached the image build"
}
printf 'corrupt binary\n' >> "$source_context/bin/bitcoind"
refuses with_image_context "$root" "$source_context" "$images" node true callback_must_not_run
[[ "$(cat "$scratch/refusal.log")" = *"sha256 differs"* ]] || fail "wrong image hash refusal"
assert_no_private_context
cp "$stage/bitcoind" "$source_context/bin/bitcoind"
printf 'unlisted image input\n' > "$source_context/bin/extra"
refuses with_image_context "$root" "$source_context" "$images" node true callback_must_not_run
assert_no_private_context
rm "$source_context/bin/extra"
printf 'unlisted hidden image input\n' > "$source_context/.extra"
refuses with_image_context "$root" "$source_context" "$images" node true callback_must_not_run
grep -Fq 'no hash for context/.extra' "$scratch/refusal.log" || fail "unlisted hidden image input was not identified"
assert_no_private_context
rm "$source_context/.extra"
cp "$source_context/PROVENANCE.txt" "$scratch/full-provenance"
cp "$prov" "$source_context/PROVENANCE.txt"
refuses with_image_context "$root" "$source_context" "$images" node true callback_must_not_run
[[ "$(cat "$scratch/refusal.log")" = *"no context/ hashes"* ]] || fail "old context without input hashes was accepted"
[[ "$(cat "$scratch/refusal.log")" = *"rebuild an M4 image with the scripts kept with the M4 release"* ]] \
    || fail "old context refusal did not identify the release's own scripts"
assert_no_private_context
cp "$scratch/full-provenance" "$source_context/PROVENANCE.txt"
[ ! -e "$scratch/unverified-callback" ] || fail "an unverified context reached the callback"
ok "corrupt, unlisted and older image inputs are refused and leave no private copy"

failed_build() {
    trap 'printf "callback cleanup\n" > "$scratch/callback-cleaned"' EXIT
    printf '%s\n' "$1" > "$scratch/private-path"
    return 23
}
rc=0
with_image_context "$root" "$source_context" "$images" node true failed_build || rc=$?
[ "$rc" = 23 ] || fail "failed image build lost its status (exit $rc)"
[ -f "$scratch/callback-cleaned" ] || fail "callback cleanup did not run"
[ ! -e "$(cat "$scratch/private-path")" ] || fail "failed image build left its private copy"
assert_no_private_context
(
    cp() { return 7; }
    # Export the injected failure to the same bash used by the helper transport.
    export -f cp
    refuses with_image_context "$root" "$source_context" "$images" node true callback_must_not_run
)
assert_no_private_context
[ ! -e "$scratch/unverified-callback" ] || fail "failed copy reached the callback"
ok "failed builds, their own EXIT traps and failed copies still remove the private context"

# Simulate remote mkdir completing before its transport reports failure. The
# caller must already know the path and own an EXIT trap before that request.
(
    in_shell() {
        if [ "$1" = mkdir ] && [ "${2:-}" = -- ] \
            && [[ "${3:-}" = "$images/.context-node-"* ]]; then
            "$@" || return 1
            printf '%s\n' "$3" > "$scratch/created-before-error"
            return 7
        fi
        "$@"
    }
    refuses with_image_context "$root" "$source_context" "$images" node true callback_must_not_run
)
[ -f "$scratch/created-before-error" ] || fail "private directory was not created before the injected error"
[ ! -e "$(cat "$scratch/created-before-error")" ] || fail "creation transport failure left a private directory"
[ ! -e "$scratch/unverified-callback" ] || fail "creation failure reached the callback"
assert_no_private_context
ok "an error immediately after remote private-directory creation leaves no copy"

# No acknowledgement means the helper still owns and removes the copy, even
# when copying and verification themselves succeeded.
unclaimed="$images/.context-unclaimed"
mkdir -p "$unclaimed"
refuses helper_command_on_volume "$HELPER_TIMEOUT" "unclaimed image copy" \
    "$(declare -f check_publish_paths validate_publish_root with_publish_lock verify_published_files copy_image_context copy_image_context_locked)
WORK=\$1; shift
copy_image_context \"\$@\"" "$WORK" "$root" "$source_context" "$unclaimed" node 1 < /dev/null
[ ! -e "$unclaimed" ] || fail "a lost image-copy acknowledgement left a context"
command flock -n -x "$root/.publish.lock" true || fail "unclaimed image copy left its lock"
ok "the image helper cleans an unacknowledged completed copy under its deadline"

# The next image build collects expired private copies under the same root's
# exclusive lock. Young directories and a different root remain untouched.
(
    expired="$images/.context-node-abandoned"
    young="$images/.context-miner-young"
    other="$WORK/pub/other/img/.context-node-abandoned"
    mkdir -p "$expired" "$young" "$other"
    printf 'expired\n' > "$expired/sentinel"
    printf 'young\n' > "$young/sentinel"
    printf 'other root\n' > "$other/sentinel"
    touch -d "@$(( $(date +%s) - IMAGE_CONTEXT_RECLAIM_AGE - 1 ))" "$expired" "$other"
    rm() {
        if [ "${@: -1}" = "$expired" ]; then
            if command flock -n -s "$root/.publish.lock" true; then return 97; fi
            printf 'locked\n' > "$scratch/expired-context-locked"
        fi
        command rm "$@"
    }
    export expired scratch
    export -f rm
    with_image_context "$root" "$source_context" "$images" node true true
    [ ! -e "$expired" ] && [ -f "$scratch/expired-context-locked" ] || fail "next image build kept an expired private copy"
    [ -f "$young/sentinel" ] && [ -f "$other/sentinel" ] || fail "collection removed a young copy or another root"
    command rm -rf -- "$young" "$other"
)
assert_no_private_context
ok "the next image build collects expired copies under an exclusive root lock and preserves young copies and other roots"

# A copy may still be consumed after the helper's lifetime. Collection uses
# the longer image-consumer threshold, through the real remote argument path.
(
    consuming="$images/.context-node-consuming"
    mkdir -p "$consuming"
    printf 'consumer input\n' > "$consuming/sentinel"
    context_age=$((HELPER_TIMEOUT + 60))
    [ "$context_age" -lt "$IMAGE_CONTEXT_RECLAIM_AGE" ] || fail "reclaim threshold does not cover the helper deadline"
    [ "$IMAGE_CONTEXT_RECLAIM_AGE" -gt "$((2400 + HELPER_TIMEOUT))" ] \
        || fail "reclaim threshold does not cover Kaniko plus the helper and a margin"
    touch -d "@$(( $(date +%s) - context_age ))" "$consuming"
    consuming_before="$(tree_state "$consuming")"
    with_image_context "$root" "$source_context" "$images" node true true
    [ "$consuming_before" = "$(tree_state "$consuming")" ] \
        || fail "collection removed a context older than the helper but younger than the consumer threshold"
    command rm -rf -- "$consuming"
)
assert_no_private_context
ok "context reclamation preserves a consumer copy between the helper deadline and the image reclaim threshold"

# Exercise the complete image entry with isolated remote process groups.
# A lost local transport must not stop the remote watchdog. Failed lock waits
# and a lost completion receipt after acceptance must also reclaim the copy.
(
    image_scripts="$scratch/image-scripts"
    image_bin="$scratch/image-bin"
    mkdir -p "$image_scripts" "$image_bin"
    real_cp="$(command -v cp)"
    cp "$HERE/build-image.sh" "$HERE/common.sh" "$HERE/Dockerfile.builder" "$image_scripts/"
    sed 's/^HELPER_TIMEOUT=600$/HELPER_TIMEOUT=7/' "$HERE/build-support.sh" > "$image_scripts/build-support.sh"
    cat > "$image_bin/cp" <<'SCRIPT'
#!/usr/bin/env bash
if [ "$IMAGE_CASE" = receipt ]; then exec "$IMAGE_REAL_CP" "$@"; fi
printf '%s\n' "$BASHPID" > "$IMAGE_COPY_PID"
printf 'ready\n' > "$IMAGE_COPY_READY"
exec sleep 300
SCRIPT
    cat > "$image_bin/rm" <<'SCRIPT'
#!/usr/bin/env bash
target="${@: -1}"
if [[ "$target" = "$IMAGE_WORK/pub/m5pre/img/.context-"* ]]; then
    if [ -f "$IMAGE_COPY_PID" ]; then
        copier="$(cat "$IMAGE_COPY_PID")"
        state="$(awk '$1 == "State:" { print $2; exit }' "/proc/$copier/status" 2>/dev/null)" || state=""
        if kill -0 "$copier" 2>/dev/null && [ -n "$state" ] && [ "$state" != Z ]; then
            printf 'early removal\n' > "$IMAGE_EARLY_REMOVAL"
            exit 98
        fi
    fi
    printf '%s\n' "$target" >> "$IMAGE_REMOVALS"
fi
exec "$IMAGE_REAL_RM" "$@"
SCRIPT
    cat > "$image_bin/kubectl" <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
for arg; do
    if [ "$arg" = exec ]; then
        while [ "$1" != -- ]; do shift; done
        shift
        args=()
        for arg; do
            case "$arg" in
                /work|/work/*) args+=("$IMAGE_WORK${arg#/work}") ;;
                *) args+=("$arg") ;;
            esac
        done
        if [ "${args[0]}" = bash ] && [ "${args[5]:-}" = 'image context copy' ]; then
            if [ "$IMAGE_CASE" = lock ]; then
                flock() {
                    local holder rc=0
                    [ "$1" = -s ] && [ "$2" = -w ] && [ "$3" = 60 ] || return 97
                    exec {holder}> "$IMAGE_WORK/pub/m5pre/.publish.lock"
                    command flock -x "$holder"
                    command flock "$1" -w 0.1 "$4" || rc=$?
                    exec {holder}>&-
                    [ "$rc" != 0 ] || return 96
                    builtin printf 'failed\n' > "$IMAGE_LOCK_FAILED"
                    return "$rc"
                }
                export -f flock
            fi
            if [ "$IMAGE_CASE" = receipt ] || [ "$IMAGE_CASE" = lock ]; then
                printf() {
                    if [ "$1" = '%s %s\n' ] && [ "${2:-}" = 'context complete' ]; then
                        builtin printf '%s\n' "${3:-}" > "$IMAGE_LOST_RECEIPT"
                        builtin printf 'ready\n' > "$IMAGE_COPY_READY"
                        return 0
                    fi
                    builtin printf "$@"
                }
                export -f printf
            fi
            if [ "$IMAGE_CASE" = transport ]; then
                # The remote output no longer reaches the local connection.
                # Killing only kubectl closes the host pipe immediately.
                "${args[@]}" < /dev/null > "$IMAGE_REMOTE_OUTPUT" &
            else
                "${args[@]}" <&0 &
            fi
            remote=$!
            builtin printf '%s\n' "$remote" > "$IMAGE_REMOTE_PID"
            builtin printf '%s\n' "$BASHPID" > "$IMAGE_TRANSPORT_PID"
            wait "$remote"
        else
            if [ "${args[0]}" = bash ] && [ "${args[5]:-}" = 'image context cleanup' ]; then
                flock() {
                    [ "$1" = -x ] && [ "$2" = -w ] && [ "$3" = 7 ] || return 97
                    builtin printf 'exclusive\n' >> "$IMAGE_CLEANUP_LOCKS"
                    command flock "$@"
                }
                export -f flock
            fi
            if [ "${args[0]}" = mkdir ] && [ "${args[1]:-}" = -- ] \
                && [[ "${args[2]:-}" = "$IMAGE_WORK/pub/m5pre/img/.context-"* ]]; then
                builtin printf '%s\n' "${args[2]}" > "$IMAGE_PRIVATE_PATH"
            fi
            "${args[@]}"
        fi
        exit $?
    fi
done
SCRIPT
    real_rm="$(command -v rm)"
    chmod 755 "$image_bin/cp" "$image_bin/rm" "$image_bin/kubectl"
    for image_case in deadline signal transport lock receipt; do
        image_work="$scratch/image-work-$image_case"
        image_root="$image_work/pub/m5pre"
        mkdir -p "$image_root/imgctx"
        command cp -a -- "$source_context" "$image_root/imgctx/node"
        mkfifo "$scratch/image-ready-$image_case" "$scratch/image-done-$image_case"
        exec {image_ready}<> "$scratch/image-ready-$image_case"
        exec {image_done}<> "$scratch/image-done-$image_case"
        env -u CONTEXT_ROOT -u BUILT_BIN -u BUILT_TREE -u BASH_ENV \
            WORK=/work PUBLISH_ROOT=/work/pub/m5pre PATH="$image_bin:$PATH" \
            KUBECTL="$image_bin/kubectl" IMAGE_WORK="$image_work" IMAGE_CASE="$image_case" \
            IMAGE_REAL_CP="$real_cp" IMAGE_REAL_RM="$real_rm" \
            IMAGE_COPY_PID="$scratch/image-copy-pid-$image_case" \
            IMAGE_REMOTE_PID="$scratch/image-remote-pid-$image_case" \
            IMAGE_TRANSPORT_PID="$scratch/image-transport-pid-$image_case" \
            IMAGE_COPY_READY="$scratch/image-ready-$image_case" \
            IMAGE_PRIVATE_PATH="$scratch/image-private-path-$image_case" \
            IMAGE_REMOTE_OUTPUT="$scratch/image-remote-output-$image_case" \
            IMAGE_LOCK_FAILED="$scratch/image-lock-failed-$image_case" \
            IMAGE_LOST_RECEIPT="$scratch/image-lost-receipt-$image_case" \
            IMAGE_CLEANUP_LOCKS="$scratch/image-cleanup-locks-$image_case" \
            IMAGE_EARLY_REMOVAL="$scratch/image-early-removal-$image_case" \
            IMAGE_REMOVALS="$scratch/image-removals-$image_case" \
            "$BASH" "$image_scripts/build-image.sh" node > "$scratch/image-$image_case.log" 2>&1 &
        image_host=$!
        IFS= read -r -t 10 event <&"$image_ready" || fail "image entry never reached $image_case"
        if [ "$image_case" != lock ] && [ "$image_case" != receipt ]; then
            command flock -n -x "$image_root/.publish.lock" true && fail "image copy did not hold the shared lock"
        fi
        (
            if ! IFS= read -r -t 10 reply <&"$image_done"; then
                printf 'timeout\n' > "$scratch/image-timeout-$image_case"
                if [ -f "$scratch/image-copy-pid-$image_case" ]; then
                    copier="$(cat "$scratch/image-copy-pid-$image_case")"
                    kill -KILL "$copier" 2>/dev/null || : # Bound a broken remote copy.
                fi
                remote="$(cat "$scratch/image-remote-pid-$image_case")"
                kill -KILL "$remote" 2>/dev/null || :
                kill -KILL "$image_host" 2>/dev/null || :
            fi
        ) &
        watchdog=$!
        started=$SECONDS
        case "$image_case" in
            signal) kill -TERM "$image_host" ;;
            transport)
                transport="$(cat "$scratch/image-transport-pid-$image_case")"
                kill -KILL "$transport"
                copier="$(cat "$scratch/image-copy-pid-$image_case")"
                process_running "$copier" || fail "transport signal ended the remote copier"
                [ -d "$(cat "$scratch/image-private-path-$image_case")" ] || fail "transport signal removed a live copy"
                ;;
        esac
        rc=0
        wait "$image_host" || rc=$?
        if [ "$image_case" = signal ]; then
            [ "$rc" = 143 ] && [ $((SECONDS - started)) -lt 7 ] || fail "image entry deferred its cancellation"
            transport="$(cat "$scratch/image-transport-pid-$image_case")"
            if process_running "$transport"; then fail "image cancellation left the local transport"; fi
        else
            [ "$rc" != 0 ] || fail "an unconfirmed image copy reached Kaniko"
            if [ "$image_case" = deadline ]; then
                grep -Fq 'image context copy exceeded its 7-second helper deadline' "$scratch/image-$image_case.log" \
                    || fail "image helper deadline was not reported"
            fi
        fi
        # Host cancellation or local transport death must not unarm the remote
        # watchdog. It also bounds an orphaned copier that still owns a lock.
        remote="$(cat "$scratch/image-remote-pid-$image_case")"
        while process_running "$remote"; do
            [ $((SECONDS - started)) -le 8 ] || fail "image helper outlived its deadline"
            sleep 0.1
        done
        if [ -f "$scratch/image-copy-pid-$image_case" ]; then
            copier="$(cat "$scratch/image-copy-pid-$image_case")"
            if process_running "$copier"; then fail "image helper left its copier alive"; fi
        fi
        printf 'done\n' >&"$image_done"
        wait "$watchdog" || fail "image deadline watchdog failed"
        [ ! -e "$scratch/image-timeout-$image_case" ] || fail "image entry or helper hung"
        [ ! -e "$scratch/image-early-removal-$image_case" ] || fail "a private directory was removed while its copier ran"
        command flock -n -x "$image_root/.publish.lock" true || fail "image copy left its lock"
        [ -z "$(find "$image_root/img" -maxdepth 1 -name '.context-*' -print -quit)" ] || fail "image copy left a private context"
        if [ "$image_case" = lock ] || [ "$image_case" = receipt ] || [ "$image_case" = transport ]; then
            [ "$(wc -l < "$scratch/image-cleanup-locks-$image_case")" -eq 2 ] || fail "missing separate exclusive reclamation transaction"
            grep -Fxq "$(cat "$scratch/image-private-path-$image_case")" "$scratch/image-removals-$image_case" \
                || fail "unconfirmed context was not removed"
        fi
        if [ "$image_case" = lock ]; then
            [ -f "$scratch/image-lock-failed-$image_case" ] && [ -f "$scratch/image-lost-receipt-$image_case" ] \
                || fail "copy lock-wait failure was not exercised after directory creation"
        fi
        if [ "$image_case" = receipt ]; then
            [ "$(cat "$scratch/image-lost-receipt-$image_case")" = 0 ] \
                || fail "completion receipt was not lost after context acceptance"
        fi
        exec {image_ready}>&-
        exec {image_done}>&-
        ok "the complete image entry handles $image_case with its watchdog, exclusive reclamation and no early removal"
    done
)

# The outer owner must confirm that the consumer has stopped, including when
# its callback's own cleanup failed. A failed stop retains the private copy.
(
    stop_fixture() {
        rm -f -- "$scratch/context-consumer-running"
        printf 'stopped\n' > "$scratch/context-consumer-stopped"
    }
    consumer_fixture() {
        printf 'running\n' > "$scratch/context-consumer-running"
        printf '%s\n' "$1" > "$scratch/private-path"
        return 23
    }
    rm() {
        if [[ "${@: -1}" = "$images/.context-"* ]]; then
            [ ! -e "$scratch/context-consumer-running" ] || return 97
        fi
        command rm "$@"
    }
    export scratch images
    export -f rm
    rc=0
    with_image_context "$root" "$source_context" "$images" node stop_fixture consumer_fixture || rc=$?
    [ "$rc" = 23 ] && [ -f "$scratch/context-consumer-stopped" ] || fail "consumer stop lost the callback status"
    [ ! -e "$(cat "$scratch/private-path")" ] || fail "stopped consumer kept its private context"
    refuses with_image_context "$root" "$source_context" "$images" node false consumer_fixture
    retained="$(cat "$scratch/private-path")"
    [ -d "$retained" ] && [ -f "$retained/.retained" ] || fail "a failed consumer stop did not mark its retained context"
    # Resolve the failed consumer before the next sequential image build.
    # Its retained context must still require an operator's explicit removal.
    command rm -f -- "$scratch/context-consumer-running"
    touch -d "@$(( $(date +%s) - IMAGE_CONTEXT_RECLAIM_AGE - 1 ))" "$retained"
    retained_before="$(tree_state "$retained")"
    with_image_context "$root" "$source_context" "$images" node true true > "$scratch/retained-collection.log" 2>&1
    [ "$retained_before" = "$(tree_state "$retained")" ] || fail "next image build removed or changed a retained context"
    grep -Fq "left for the operator: $retained" "$scratch/retained-collection.log" \
        || fail "retained-context collection lacked an operator message"
    reclaim_image_contexts_on_volume "$root" "$images" "$retained" > "$scratch/retained-owner.log" 2>&1
    [ "$retained_before" = "$(tree_state "$retained")" ] || fail "owner reclamation removed a marked context"
    grep -Fq "left for the operator: $retained" "$scratch/retained-owner.log" \
        || fail "marked owner reclamation lacked an operator message"
    command rm -rf -- "$retained"
)
assert_no_private_context
ok "private-context cleanup confirms consumer stop and retains the copy if stop fails"

publish_binaries "$default" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
verify_published_files "$default/imgctx/node" "$default/imgctx/node/PROVENANCE.txt" context/ || fail "default publication"
ok "default publication reuses its seeded Dockerfile"

# Check real publication as well as validation with the old WORK spellings.
for spelling in "$scratch/work+1" "$scratch/work with space" "$scratch/__work__" "$scratch/trailing/"; do
    (
        WORK="$spelling"
        unset PUBLISH_ROOT
        PUBLISH_ROOT="${PUBLISH_ROOT:-$WORK}"
        mkdir -p "$WORK/imgctx/node"
        cp "$default/imgctx/node/Dockerfile.node" "$WORK/imgctx/node/Dockerfile.node"
        publish_binaries "$PUBLISH_ROOT" "$stage" "$prov" "$WORK/imgctx/node/Dockerfile.node" "$src" "$build_src"
        same_file "$stage/bitcoind" "$WORK/out/bin/bitcoind" || fail "publication did not follow WORK=$WORK"
        verify_published_files "$WORK/imgctx/node" "$WORK/imgctx/node/PROVENANCE.txt" context/ \
            || fail "publication failed with WORK=$WORK"
    )
done
ok "default publication follows WORK with punctuation, spaces, template tokens and trailing slash"

# Seeding must leave an identical file (including its inode and mode) alone,
# refuse implicit replacement, and invalidate markers on an explicit change.
seed_same="$scratch/seed-same"
seed_changed="$scratch/seed-changed"
cp "$default/imgctx/node/Dockerfile.node" "$seed_same"
printf 'FROM changed-fixture\nCOPY bin/ /usr/local/bin/\n' > "$seed_changed"
# Kill the entire helper transaction group after receipt, at the entry to cmp.
# A private file may survive that untrappable stop, but never in the context.
(
    seed_crash="$scratch/seed-crash"
    mkdir -p "$seed_crash/work/imgctx/builder" "$seed_crash/tmp" \
        "$seed_crash/source/patches" "$seed_crash/source/imgctx/builder" "$seed_crash/source/imgctx/node"
    cp -a -- "$default/imgctx/node" "$seed_crash/work/imgctx/node"
    printf 'FROM builder-fixture\n' > "$seed_crash/source/imgctx/builder/Dockerfile.builder"
    cp -p -- "$seed_crash/source/imgctx/builder/Dockerfile.builder" "$seed_crash/work/imgctx/builder/"
    cp -p -- "$seed_same" "$seed_crash/source/imgctx/node/Dockerfile.node"
    tar -C "$seed_crash/source" -cf "$seed_crash/seed.tar" patches imgctx
    crash_hash="$(sha256sum < "$seed_crash/seed.tar")"
    crash_hash="${crash_hash%% *}"
    WORK="$seed_crash/work"
    HELPER_TIMEOUT=10
    export TMPDIR="$seed_crash/tmp"
    export SEED_RECEIVED_FILE="$seed_same" SEED_RECEIVED_GROUP="$seed_crash/group"
    export SEED_RECEIVED_PATH="$seed_crash/incoming" SEED_RECEIVED_DEST="$WORK/imgctx/node/Dockerfile.node"
    mkfifo "$seed_crash/ready" "$seed_crash/release"
    exec {seed_ready}<> "$seed_crash/ready"
    exec {seed_release}<> "$seed_crash/release"
    export SEED_READY_FD="$seed_ready" SEED_RELEASE_FD="$seed_release"
    cmp() {
        [ "$#" = 4 ] && [ "$1" = -s ] && [ "$2" = -- ] || return 97
        if [ "$4" != "$SEED_RECEIVED_DEST" ]; then command cmp "$@"; return $?; fi
        command cmp -s -- "$3" "$SEED_RECEIVED_FILE" || return 98
        printf '%s\n' "$3" > "$SEED_RECEIVED_PATH" || return 1
        command awk '{ print $5 }' "/proc/$BASHPID/stat" > "$SEED_RECEIVED_GROUP" || return 1
        printf 'received\n' >&"$SEED_READY_FD" || return 1
        IFS= read -r -t 10 reply <&"$SEED_RELEASE_FD" || return 1
        command cmp "$@"
    }
    export -f cmp
    crash_before="$(tree_state "$WORK/imgctx/node")"
    crash_metadata="$(find "$WORK/imgctx/node" -printf '%y %m %i %T@ %P\n' | LC_ALL=C sort)"
    seed_workspace_on_volume 0 "$crash_hash" < "$seed_crash/seed.tar" > "$seed_crash/helper.log" 2>&1 &
    seed_helper=$!
    IFS= read -r -t 5 event <&"$seed_ready" && [ "$event" = received ] \
        || fail "seed helper did not receive the Dockerfile before comparison"
    seed_group="$(cat "$SEED_RECEIVED_GROUP")"
    [[ "$seed_group" =~ ^[0-9]+$ ]] && [ "$seed_group" -gt 1 ] || fail "invalid seed transaction group"
    kill -KILL -- "-$seed_group"
    rc=0
    wait "$seed_helper" || rc=$?
    [ "$rc" = 137 ] || fail "whole seed group death lost its status: $rc"
    [ "$crash_before" = "$(tree_state "$WORK/imgctx/node")" ] \
        && [ "$crash_metadata" = "$(find "$WORK/imgctx/node" -printf '%y %m %i %T@ %P\n' | LC_ALL=C sort)" ] \
        || fail "whole seed group death changed the context inventory or metadata"
    received_path="$(cat "$SEED_RECEIVED_PATH")"
    case "$received_path" in
        "$WORK"/.seed-context.*/Dockerfile.node) ;;
        *) fail "seed received the Dockerfile inside a context" ;;
    esac
    verify_published_files "$WORK/imgctx/node" "$WORK/imgctx/node/PROVENANCE.txt" context/ \
        || fail "whole seed group death invalidated the context"
    command flock -n -x "$WORK/.publish.lock" true || fail "whole seed group death left the root locked"
    command flock -n -x "$WORK/.build.lock" true || fail "whole seed group death left WORK locked"
    exec {seed_ready}>&-
    exec {seed_release}>&-
)
ok "whole seed transaction death after receipt leaves the context inventory unchanged and verification passing"

seed_before="$(tree_state "$default/imgctx/node")"
seed_metadata="$(find "$default/imgctx/node" -printf '%y %m %i %T@ %P\n' | LC_ALL=C sort)"
dockerfile_state="$(stat -c '%i %a %s %y' "$default/imgctx/node/Dockerfile.node")"
default_marker="$(sha256sum < "$default/imgctx/node/PROVENANCE.txt")"
seed_node_dockerfile "$default" 0 < "$seed_same"
[ "$dockerfile_state" = "$(stat -c '%i %a %s %y' "$default/imgctx/node/Dockerfile.node")" ] \
    || fail "identical seed rewrote the Dockerfile"
[ "$seed_before" = "$(tree_state "$default/imgctx/node")" ] \
    && [ "$seed_metadata" = "$(find "$default/imgctx/node" -printf '%y %m %i %T@ %P\n' | LC_ALL=C sort)" ] \
    || fail "identical seed touched the context inventory or metadata"
verify_published_files "$default/imgctx/node" "$default/imgctx/node/PROVENANCE.txt" context/ \
    || fail "identical seed invalidated the context"
refuses seed_node_dockerfile "$default" 0 < "$seed_changed"
[[ "$(cat "$scratch/refusal.log")" = *"seed.sh --replace-node-dockerfile"* ]] || fail "seed refusal omitted the flag"
same_file "$seed_same" "$default/imgctx/node/Dockerfile.node" || fail "implicit seed changed the Dockerfile"
[ "$default_marker" = "$(sha256sum < "$default/imgctx/node/PROVENANCE.txt")" ] || fail "refused seed removed provenance"
[ "$seed_before" = "$(tree_state "$default/imgctx/node")" ] \
    && [ "$seed_metadata" = "$(find "$default/imgctx/node" -printf '%y %m %i %T@ %P\n' | LC_ALL=C sort)" ] \
    || fail "refused seed touched the context inventory or metadata"
seed_expected="$scratch/seed-expected"
cp -a -- "$default/imgctx/node" "$seed_expected"
rm -- "$seed_expected/PROVENANCE.txt"
before_rename="$(tree_state "$seed_expected")"
install -m 0644 -- "$seed_changed" "$seed_expected/Dockerfile.node"
after_rename="$(tree_state "$seed_expected")"
# Keep the old inode open: a rename must preserve its old bytes for this reader.
exec {old_dockerfile}< "$default/imgctx/node/Dockerfile.node"
(
    mv() {
        [ "$#" = 4 ] && [ "$1" = -f ] && [ "$2" = -- ] \
            && [ "$4" = "$default/imgctx/node/Dockerfile.node" ] || fail "unexpected seed rename"
        case "$3" in
            "$default"/.seed-context.*/Dockerfile.node) ;;
            *) fail "seed replacement was prepared inside a context" ;;
        esac
        [ "$(stat -c %d -- "$3")" = "$(stat -c %d -- "$default/imgctx/node")" ] \
            || fail "seed replacement crosses filesystems"
        [ "$before_rename" = "$(tree_state "$default/imgctx/node")" ] \
            || fail "seed changed the context before its atomic rename"
        command flock -n -s "$default/.publish.lock" true && fail "seed renamed without the exclusive lock"
        prepared_inode="$(stat -c %i -- "$3")"
        command mv "$@" || return 1
        [ "$prepared_inode" = "$(stat -c %i -- "$4")" ] || fail "seed copied instead of renaming the prepared file"
        printf 'renamed\n' >> "$scratch/seed-atomic-rename"
    }
    seed_node_dockerfile "$default" 1 < "$seed_changed"
)
[ "$(wc -l < "$scratch/seed-atomic-rename")" -eq 1 ] || fail "seed did not use exactly one rename"
same_file "$seed_same" "/dev/fd/$old_dockerfile" || fail "seed overwrote the old Dockerfile inode"
exec {old_dockerfile}<&-
[ "$after_rename" = "$(tree_state "$default/imgctx/node")" ] || fail "explicit seed left unexpected context files"
same_file "$seed_changed" "$default/imgctx/node/Dockerfile.node" || fail "explicit seed did not replace the Dockerfile"
for marker in "$default/out/bin/PROVENANCE.txt" "$default/out/miner/PROVENANCE.txt" "$default/imgctx/node/PROVENANCE.txt"; do
    [ ! -e "$marker" ] || fail "changed Dockerfile kept an affected publication marker"
done
(
    shopt -s nullglob
    for file in "$default"/.seed-context.* "$default/imgctx/node"/.Dockerfile.node.*; do fail "seed left a temporary file"; done
)
seed_node_dockerfile "$default" 1 < "$seed_same"
publish_binaries "$default" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
ok "seed leaves identical contexts untouched, refuses implicit changes and invalidates before one atomic replacement"

# The seed helper used by seed.sh owns both locks, not a host-side flock whose
# inode might differ from the PVC. Patches always replace without a flag;
# only Dockerfiles skip identical content or require the flag. Contend both locks.
(
    seed_work="$scratch/seed-work"
    WORK="$seed_work"
    seed_source="$scratch/seed-source"
    mkdir -p "$seed_source/patches/master" "$seed_source/imgctx/builder" "$seed_source/imgctx/node"
    printf 'patch fixture\n' > "$seed_source/patches/master/0001.patch"
    ( cd "$seed_source/patches/master" && sha256sum -b 0001.patch > SHA256SUMS )
    printf 'FROM builder-fixture\n' > "$seed_source/imgctx/builder/Dockerfile.builder"
    cp "$seed_same" "$seed_source/imgctx/node/Dockerfile.node"
    seed_archive="$scratch/seed.tar"
    tar -C "$seed_source" -cf "$seed_archive" patches imgctx
    seed_hash="$(sha256sum < "$seed_archive")"
    seed_hash="${seed_hash%% *}"
    seed_workspace_on_volume 0 "$seed_hash" < "$seed_archive"
    seed_before="$(tree_state "$seed_work")"
    builder_stat="$(stat -c '%i %a %s %y' "$seed_work/imgctx/builder/Dockerfile.builder")"
    patch_inode="$(stat -c '%i' "$seed_work/patches/master/0001.patch")"
    # Keep the old inode alive so deletion cannot recycle it for the new copy.
    exec {old_patch}< "$seed_work/patches/master/0001.patch"
    seed_workspace_on_volume 0 "$seed_hash" < "$seed_archive"
    [ "$seed_before" = "$(tree_state "$seed_work")" ] || fail "identical workspace seed changed content or modes"
    [ "$builder_stat" = "$(stat -c '%i %a %s %y' "$seed_work/imgctx/builder/Dockerfile.builder")" ] \
        || fail "identical builder Dockerfile was rewritten"
    [ "$patch_inode" != "$(stat -c '%i' "$seed_work/patches/master/0001.patch")" ] \
        || fail "identical patch directory was skipped"
    exec {old_patch}<&-
    printf 'changed builder\n' > "$seed_source/imgctx/builder/Dockerfile.builder"
    tar -C "$seed_source" -cf "$seed_archive" patches imgctx
    seed_hash="$(sha256sum < "$seed_archive")"; seed_hash="${seed_hash%% *}"
    refuses seed_workspace 0 "$seed_hash" < "$seed_archive"
    [[ "$(cat "$scratch/refusal.log")" = *"Dockerfile.builder differs"* ]] || fail "builder replacement omitted its refusal"
    [ "$seed_before" = "$(tree_state "$seed_work")" ] || fail "refused builder seed changed the root"
    seed_workspace 1 "$seed_hash" < "$seed_archive"
    same_file "$seed_source/imgctx/builder/Dockerfile.builder" "$seed_work/imgctx/builder/Dockerfile.builder" || fail "explicit builder replacement failed"
    printf 'changed patch\n' > "$seed_source/patches/master/0001.patch"
    ( cd "$seed_source/patches/master" && sha256sum -b 0001.patch > SHA256SUMS )
    tar -C "$seed_source" -cf "$seed_archive" patches imgctx
    seed_hash="$(sha256sum < "$seed_archive")"; seed_hash="${seed_hash%% *}"
    printf 'obsolete patch\n' > "$seed_work/patches/master/obsolete.patch"
    mkdir -p "$seed_work/patches/m2a"
    printf 'obsolete series\n' > "$seed_work/patches/m2a/obsolete.patch"
    builder_before="$(stat -c '%i %a %s %y' "$seed_work/imgctx/builder/Dockerfile.builder")"
    seed_workspace_on_volume 0 "$seed_hash" < "$seed_archive"
    same_file "$seed_source/patches/master/0001.patch" "$seed_work/patches/master/0001.patch" || fail "patch replacement without the flag failed"
    [ ! -e "$seed_work/patches/master/obsolete.patch" ] && [ ! -e "$seed_work/patches/m2a" ] \
        || fail "patch replacement kept obsolete inputs"
    [ "$builder_before" = "$(stat -c '%i %a %s %y' "$seed_work/imgctx/builder/Dockerfile.builder")" ] \
        || fail "patch replacement rewrote the identical builder Dockerfile"

    for held in build root; do
        mkfifo "$scratch/seed-$held-ready" "$scratch/seed-$held-release" "$scratch/seed-$held-attempt"
        exec {seed_ready}<> "$scratch/seed-$held-ready"
        exec {seed_release}<> "$scratch/seed-$held-release"
        exec {seed_attempt}<> "$scratch/seed-$held-attempt"
        hold_seed_lock() {
            printf 'ready\n' >&"$seed_ready"
            IFS= read -r -t 10 reply <&"$seed_release" || fail "seed lock holder was not released"
        }
        (
            if [ "$held" = build ]; then
                acquire_build_lock
                hold_seed_lock
            else
                with_publish_lock "$seed_work" -x hold_seed_lock
            fi
        ) > "$scratch/seed-$held-holder.log" 2>&1 &
        holder=$!
        IFS= read -r -t 10 event <&"$seed_ready" || fail "seed $held holder did not acquire its lock"
        printf 'changed while %s is locked\n' "$held" > "$seed_source/patches/master/0001.patch"
        ( cd "$seed_source/patches/master" && sha256sum -b 0001.patch > SHA256SUMS )
        seed_replace=0
        if [ "$held" = root ]; then
            seed_replace=1
            printf 'changed builder while %s is locked\n' "$held" > "$seed_source/imgctx/builder/Dockerfile.builder"
            cp "$seed_changed" "$seed_source/imgctx/node/Dockerfile.node"
        fi
        tar -C "$seed_source" -cf "$seed_archive" patches imgctx
        seed_hash="$(sha256sum < "$seed_archive")"; seed_hash="${seed_hash%% *}"
        held_before="$(tree_state "$seed_work")"
        (
            flock() {
                [ "$1" = -x ] && [ "$2" = -w ] && [ "$3" = 60 ] || fail "seed lock was not exclusive and bounded"
                command flock "$1" -w 0.1 "$4"
            }
            export -f flock
            refuses seed_workspace_on_volume "$seed_replace" "$seed_hash" < "$seed_archive"
            [[ "$(cat "$scratch/refusal.log")" = *"within 60 seconds"* ]] || fail "seed $held timeout was not reported"
            if [ "$held" = build ]; then
                [[ "$(cat "$scratch/refusal.log")" = *"could not acquire build lock"* ]] || fail "patch seed did not stop at the build lock"
            fi
        )
        [ "$held_before" = "$(tree_state "$seed_work")" ] || fail "seed wrote through a held $held lock"
        (
            flock() {
                if { [ "$held" = build ] && [ "$4" = "${BUILD_LOCK_FD:-}" ]; } \
                    || { [ "$held" = root ] && [ "$4" = "${lock:-}" ]; }; then
                    printf 'attempt\n' >&"$seed_attempt"
                fi
                command flock "$@"
            }
            export held seed_attempt
            export -f flock
            seed_workspace_on_volume "$seed_replace" "$seed_hash" < "$seed_archive"
            printf 'seeded\n' > "$scratch/seed-$held-finished"
        ) > "$scratch/seed-$held-waiter.log" 2>&1 &
        waiter=$!
        IFS= read -r -t 10 event <&"$seed_attempt" || fail "seed did not attempt the held $held lock"
        [ ! -e "$scratch/seed-$held-finished" ] || fail "seed completed through a held $held lock"
        [ "$held_before" = "$(tree_state "$seed_work")" ] || fail "waiting seed changed inputs"
        printf 'continue\n' >&"$seed_release"
        wait "$holder" || fail "seed $held holder failed"
        wait "$waiter" || fail "waiting seed failed for $held"
        [ -f "$scratch/seed-$held-finished" ] || fail "seed did not finish after $held release"
        for relative in patches/master/0001.patch imgctx/builder/Dockerfile.builder imgctx/node/Dockerfile.node; do
            same_file "$seed_source/$relative" "$seed_work/$relative" || fail "seed missed $relative after $held release"
        done
        exec {seed_ready}>&-
        exec {seed_release}>&-
        exec {seed_attempt}>&-
    done
    command flock -n -x "$seed_work/.build.lock" true || fail "seed left the build lock held"
    command flock -n -x "$seed_work/.publish.lock" true || fail "seed left the root lock held"
)
ok "seed replaces patches without a flag, guards Dockerfiles, waits for both locks and fails at the bound without writing"

# A default-root publisher takes only its existing exclusive lock. While it
# is paused, both seed and a compatibility-binary reader wait on that root.
mkfifo "$scratch/default-ready" "$scratch/default-release" "$scratch/default-attempts"
exec {default_ready}<> "$scratch/default-ready"
exec {default_release}<> "$scratch/default-release"
exec {default_attempts}<> "$scratch/default-attempts"
(
    paused=0
    flock() {
        [ "$1" = -x ] || fail "same-root publisher tried to reacquire a shared default lock"
        command flock "$@"
    }
    cp() {
        if [ "$paused" = 0 ]; then
            paused=1
            printf 'ready\n' >&"$default_ready"
            IFS= read -r -t 10 reply <&"$default_release" || fail "default publisher was not released"
        fi
        command cp "$@"
    }
    publish_binaries "$default" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
) > "$scratch/default-publisher.log" 2>&1 &
default_publisher=$!
IFS= read -r -t 10 event <&"$default_ready" || fail "default publisher did not pause under its lock"
(
    flock() {
        [ "$1" = -x ] || fail "seed did not request an exclusive lock"
        printf 'seed\n' >&"$default_attempts"
        command flock "$@"
    }
    seed_node_dockerfile "$default" 0 < "$seed_same"
) > "$scratch/seed-during-publish.log" 2>&1 &
seed_reader=$!
compat_default="$WORK/out/runs/compat-fixture/compat/default-bitcoind"
(
    flock() {
        [ "$1" = -s ] || fail "compatibility snapshot did not request a shared source lock"
        printf 'compat\n' >&"$default_attempts"
        command flock "$@"
    }
    snapshot_compat_binary "$default/out/bin/bitcoind" "$compat_default"
) > "$scratch/compat-during-publish.log" 2>&1 &
compat_reader=$!
attempts=""
for attempt in 1 2; do
    IFS= read -r -t 10 event <&"$default_attempts" || fail "default-root contender did not attempt its lock"
    attempts+=" $event"
done
for event in seed compat; do
    [[ "$attempts " = *" $event "* ]] || fail "missing default-root lock attempt: $event"
done
[ ! -e "$compat_default" ] || fail "compatibility copy read during publication"
printf 'continue\n' >&"$default_release"
wait "$default_publisher" || fail "default publisher failed"
wait "$seed_reader" || fail "seed during publication failed"
wait "$compat_reader" || fail "compatibility reader during publication failed"
exec {default_ready}>&-
exec {default_release}>&-
exec {default_attempts}>&-
same_file "$stage/bitcoind" "$compat_default" || fail "compatibility snapshot mixed a publication"
same_file "$seed_same" "$default/imgctx/node/Dockerfile.node" || fail "identical seed changed the published Dockerfile"
verify_published_files "$default/imgctx/node" "$default/imgctx/node/PROVENANCE.txt" context/ || fail "seed invalidated an identical publication"
ok "seed and compatibility readers wait for a default publication; the publisher never reacquires its root"

# A named root takes the default Dockerfile under a shared source lock, then
# releases it before locking its own root. A waiting seed cannot change that copy.
mkfifo "$scratch/dockerfile-ready" "$scratch/dockerfile-release" "$scratch/dockerfile-attempt"
exec {dockerfile_ready}<> "$scratch/dockerfile-ready"
exec {dockerfile_release}<> "$scratch/dockerfile-release"
exec {dockerfile_attempt}<> "$scratch/dockerfile-attempt"
(
    flock() {
        printf '%s %s\n' "$root" "$1" >> "$scratch/dockerfile-lock-order"
        command flock "$@"
    }
    copy_node_dockerfile() {
        command install -m 0644 -- "$1" "$2" || return 1
        printf 'ready\n' >&"$dockerfile_ready"
        IFS= read -r -t 10 reply <&"$dockerfile_release" || fail "Dockerfile snapshot was not released"
    }
    publish_binaries "$root" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
) > "$scratch/named-dockerfile.log" 2>&1 &
named_publisher=$!
IFS= read -r -t 10 event <&"$dockerfile_ready" || fail "named publisher did not hold the source lock"
(
    flock() {
        [ "$1" = -x ] || fail "replacement seed did not request an exclusive lock"
        printf 'attempt\n' >&"$dockerfile_attempt"
        command flock "$@"
    }
    seed_node_dockerfile "$default" 1 < "$seed_changed"
) > "$scratch/seed-during-snapshot.log" 2>&1 &
replacement_seed=$!
IFS= read -r -t 10 event <&"$dockerfile_attempt" || fail "replacement seed did not attempt its lock"
same_file "$seed_same" "$default/imgctx/node/Dockerfile.node" || fail "seed bypassed the shared source lock"
printf 'continue\n' >&"$dockerfile_release"
wait "$named_publisher" || fail "named publisher failed"
wait "$replacement_seed" || fail "replacement seed failed"
exec {dockerfile_ready}>&-
exec {dockerfile_release}>&-
exec {dockerfile_attempt}>&-
mapfile -t dockerfile_locks < "$scratch/dockerfile-lock-order"
[ "${#dockerfile_locks[@]}" = 2 ] && [ "${dockerfile_locks[0]}" = "$default -s" ] \
    && [ "${dockerfile_locks[1]}" = "$root -x" ] || fail "Dockerfile source and target locks were not ordered"
same_file "$seed_same" "$root/imgctx/node/Dockerfile.node" || fail "named root did not use its Dockerfile snapshot"
same_file "$seed_changed" "$default/imgctx/node/Dockerfile.node" || fail "waiting seed did not replace the default"
verify_published_files "$root/imgctx/node" "$root/imgctx/node/PROVENANCE.txt" context/ || fail "named Dockerfile snapshot hashes"
seed_node_dockerfile "$default" 1 < "$seed_same"
publish_binaries "$default" "$stage" "$prov" "$default/imgctx/node/Dockerfile.node" "$src" "$build_src"
ok "named publication snapshots the default Dockerfile under its shared lock before taking the target lock"

# Named-root and non-publication binaries also get private executable copies.
# The hash record and every compatibility test continue using those copies.
compat_named="$WORK/out/runs/compat-fixture/compat/named-bitcoind"
(
    flock() {
        [ "$root" = "$WORK/pub/m5pre" ] && [ "$1" = -s ] || fail "named compatibility source used the wrong lock"
        command flock "$@"
    }
    snapshot_compat_binary "$root/out/bin/bitcoind" "$compat_named"
)
compat_hash="$(sha256sum < "$compat_named")"
printf 'later source binary\n' > "$root/out/bin/bitcoind"
[ "$compat_hash" = "$(sha256sum < "$compat_named")" ] && [ -x "$compat_named" ] \
    || fail "private compatibility input followed a later publication"
cp -p "$stage/bitcoind" "$root/out/bin/bitcoind"
outside="$scratch/external-bitcoind"
cp -p "$stage/bitcoind" "$outside"
snapshot_compat_binary "$outside" "$WORK/out/runs/compat-fixture/compat/external-bitcoind"
same_file "$outside" "$WORK/out/runs/compat-fixture/compat/external-bitcoind" || fail "external compatibility snapshot differs"
ok "compatibility inputs from named roots and external paths are copied privately before hashing and use"

export PUBLISH_ROOT="$root"

# Exercise the actual bootstrap from build.yaml. Only its mount and interpreter
# paths are substituted for this machine; the checks run exactly as in the pod.
bootstrap=""
in_bootstrap=0
while IFS= read -r line; do
    if [ "$line" = "            - |" ]; then in_bootstrap=1; continue; fi
    if [ "$in_bootstrap" = 1 ]; then
        [ "$line" != "          env:" ] || break
        [[ "$line" = "              "* ]] || fail "unexpected bootstrap indentation"
        bootstrap+="${line#              }"$'\n'
    fi
done < "$HERE/build.yaml"
[ -n "$bootstrap" ] || fail "no bootstrap in build.yaml"
mounted="$scratch/mounted"
mkdir -p "$mounted" "$scratch/private"
bootstrap="${bootstrap//\/opt\/scripts/"$mounted"}"
bootstrap="${bootstrap/'exec /bin/bash'/'exec "$BASH"'}"
export STARTED="$scratch/started" MOUNTED="$mounted" TMPDIR="$scratch/private"
cat > "$mounted/build.sh" <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/build-support.sh"
printf '%s\n' "$marker" > "$STARTED"
SCRIPT
printf 'marker=verified\n' > "$mounted/build-support.sh"
cp "$mounted/build.sh" "$scratch/build.sh"
cp "$mounted/build-support.sh" "$scratch/build-support.sh"
export BUILD_SH_SHA256 BUILD_SUPPORT_SHA256
BUILD_SH_SHA256="$(sha256sum < "$mounted/build.sh")"
BUILD_SH_SHA256="${BUILD_SH_SHA256%% *}"
BUILD_SUPPORT_SHA256="$(sha256sum < "$mounted/build-support.sh")"
BUILD_SUPPORT_SHA256="${BUILD_SUPPORT_SHA256%% *}"
"$BASH" -c "$bootstrap" > "$scratch/bootstrap.log" 2>&1
[ "$(cat "$STARTED")" = verified ] || fail "matching scripts did not start"
rm "$STARTED"
printf '\n# another uploaded build\n' >> "$mounted/build.sh"
refuses "$BASH" -c "$bootstrap"
[ ! -e "$STARTED" ] || fail "mismatched build started"
cp "$scratch/build.sh" "$mounted/build.sh"
printf 'marker=replaced\n' > "$mounted/build-support.sh"
refuses "$BASH" -c "$bootstrap"
[ ! -e "$STARTED" ] || fail "mismatched helper started"
rm "$mounted/build-support.sh"
refuses "$BASH" -c "$bootstrap"
[ ! -e "$STARTED" ] || fail "missing helper started"
cp "$scratch/build-support.sh" "$mounted/build-support.sh"
BUILD_SH_SHA256="" refuses "$BASH" -c "$bootstrap"
[ ! -e "$STARTED" ] || fail "missing expected hash started"
ok "pod bootstrap rejects replaced scripts, missing scripts and missing hashes"

# Replacing the mount after verification must not change the helper the build
# sources: build.sh and its helper both run from the verified private copy.
cat > "$mounted/build.sh" <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
printf 'marker=replaced\n' > "$MOUNTED/build-support.sh"
. "$(cd "$(dirname "$0")" && pwd)/build-support.sh"
printf '%s\n' "$marker" > "$STARTED"
SCRIPT
BUILD_SH_SHA256="$(sha256sum < "$mounted/build.sh")"
BUILD_SH_SHA256="${BUILD_SH_SHA256%% *}"
"$BASH" -c "$bootstrap" > "$scratch/bootstrap.log" 2>&1
[ "$(cat "$STARTED")" = verified ] || fail "build read a helper replaced after verification"
ok "pod executes the verified snapshot after a ConfigMap change"
