#!/usr/bin/env bash
#
# Publication helpers shared by the launcher, the build and the image scripts.
# Sourced, never executed. No cluster or build is needed to exercise them.

# Total helper lifetimes, including five seconds for TERM cleanup.
HELPER_TIMEOUT=600
MINER_STAGE_TIMEOUT=$HELPER_TIMEOUT
# Host waits include transport startup and delivery of the helper's report.
HELPER_WAIT_MARGIN=30
# Reclamation may first wait for the copier's full lifetime, then remove files.
CONTEXT_CLEANUP_MARGIN=60
# Cover Kaniko's 2400-second wait, the helper deadline and a margin.
IMAGE_CONTEXT_RECLAIM_AGE=3600

# Refuse aliases even when the last components do not exist yet.
check_publish_paths() {
    local path resolved spelled component
    for path; do
        # Inspect prefixes too: a link followed by /.. must not disappear
        # during lexical normalization of an existing WORK spelling.
        component="$path"
        while [ -n "$component" ]; do
            [ ! -L "$component" ] || { echo "symbolic link in publish path: $component" >&2; return 1; }
            case "$component" in
                */*) component="${component%/*}" ;;
                *) break ;;
            esac
        done
        resolved="$(realpath -m -- "$path")" || return 1
        spelled="$(realpath -ms -- "$path")" || return 1
        [ "$resolved" = "$spelled" ] || {
            echo "publish path resolves somewhere else: $path -> $resolved" >&2
            return 1
        }
    done
}

validate_publish_root() {
    local root="$1" work="${WORK:-/work}" name
    shift
    # WORK is the build driver's existing path, with its original spelling.
    # Only the alternate publication's name has the new spelling restriction.
    if [ "$root" != "$work" ]; then
        case "$root" in
            "${work%/}/pub/"*) name="${root#"${work%/}/pub/"}" ;;
            *) echo "PUBLISH_ROOT must be WORK ($work) or ${work%/}/pub/<name>" >&2; return 1 ;;
        esac
        [[ "$name" =~ ^[a-z0-9][a-z0-9-]*$ ]] || {
            echo "PUBLISH_ROOT name must match [a-z0-9][a-z0-9-]*" >&2
            return 1
        }
    fi
    check_publish_paths "$root" "$root/.publish.lock" "$root/out/bin" "$root/out/bin/PROVENANCE.txt" \
        "$root/out/miner" "$root/out/miner/PROVENANCE.txt" \
        "$root/imgctx/node/bin" "$root/imgctx/node/Dockerfile.node" \
        "$root/imgctx/node/PROVENANCE.txt" "$root/imgctx/miner" "$root/img" "$@"
}

# Host entry points all use the one mount in the manifests.
require_host_work() {
    [ "${WORK-/work}" = /work ] || {
        echo "WORK is fixed at /work for host scripts; use PUBLISH_ROOT to choose a publish root" >&2
        return 1
    }
    WORK=/work
}

# Keep this descriptor in the build shell until it exits, including failures.
# The export, shared checkout and caches belong to only one build at a time.
acquire_build_lock() {
    local work="${WORK:-/work}"
    check_publish_paths "$work" "$work/.build.lock" || return 1
    command -v flock > /dev/null || { echo "flock from util-linux is required for WORK=$work" >&2; return 1; }
    mkdir -p -- "$work" || return 1
    exec {BUILD_LOCK_FD}> "$work/.build.lock" || return 1
    flock -x -w 60 "$BUILD_LOCK_FD" || {
        exec {BUILD_LOCK_FD}>&-
        echo "could not acquire build lock within 60 seconds for WORK=$work: $work/.build.lock" >&2
        return 1
    }
}

# Called under the build lock, before logs, staging or compatibility copies.
# A run directory is a reservation, including when its first build failed.
prepare_build_run() {
    local run_id="$1" work="${WORK:-/work}" dir
    dir="$work/out/runs/$run_id"
    if [ -e "$dir" ] || [ -L "$dir" ] || [ -e "$work/logs/$run_id" ] || [ -L "$work/logs/$run_id" ]; then
        echo "RUN_ID=$run_id already has a run directory; choose a new RUN_ID" >&2
        return 1
    fi
    check_publish_paths "$dir" "$work/logs/$run_id" || return 1
    mkdir -p -- "$work/out/runs" || return 1
    mkdir -- "$dir" || { echo "could not reserve RUN_ID=$run_id at $dir" >&2; return 1; }
}

# Receive all bytes before extracting anything or changing a public context.
receive_archive() {
    local expected="$1" archive="$2" size="${3:-}" actual confirmation
    [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || { echo "invalid producer archive sha256" >&2; return 1; }
    if [ -n "$size" ]; then
        [[ "$size" =~ ^[0-9]+$ ]] && [ "$size" -gt 0 ] || { echo "invalid producer archive size" >&2; return 1; }
        head -c "$size" > "$archive" || return 1
    else
        cat > "$archive" || return 1
    fi
    actual="$(sha256sum < "$archive")" || return 1
    [ "${actual%% *}" = "$expected" ] || {
        echo "producer archive sha256 mismatch; not installing the context" >&2
        return 1
    }
    if [ -n "$size" ]; then
        # Full bytes alone do not prove that the host's send succeeded.
        # Only a successful send is followed by this separate confirmation.
        IFS= read -r confirmation && [ "$confirmation" = "commit $expected" ] || {
            echo "producer transfer was not confirmed; not installing the context" >&2
            return 1
        }
    fi
}

# Use a fixed absolute path for ccache, but never reuse configured build files.
export_build_source() (
    set -o pipefail
    local src="$1" head="$2" dest="$3"
    dest="$(realpath -ms -- "$dest")" || return 1
    [ "$dest" = "$(realpath -ms -- "${WORK:-/work}/build-src")" ] || {
        echo "build export must be at WORK/build-src" >&2
        return 1
    }
    check_publish_paths "$src" "$dest" || return 1
    rm -rf -- "$dest" || return 1
    mkdir -p -- "$dest" || return 1
    git -C "$src" archive --format=tar "$head" | tar -C "$dest" -xf -
)

copy_compat_binary() {
    local src="$1" dest="$2"
    [ -f "$src" ] && [ -x "$src" ] || { echo "not an executable compatibility binary: $src" >&2; return 1; }
    check_publish_paths "$src" "$dest" || return 1
    mkdir -p -- "${dest%/*}" || return 1
    install -m 0755 -- "$src" "$dest"
}

# Resolve the actual file, then take a private copy under its publication lock.
# Other files under WORK conservatively use the default root's lock.
snapshot_compat_binary() {
    local src="$1" dest="$2" work root="" relative name
    [ "${src#/}" != "$src" ] || { echo "compatibility binary must have an absolute path: $src" >&2; return 1; }
    src="$(realpath -m -- "$src")" || return 1
    work="$(realpath -m -- "${WORK:-/work}")" || return 1
    case "$src" in
        "$work"/pub/*)
            relative="${src#"$work/pub/"}"
            name="${relative%%/*}"
            if [[ "$name" =~ ^[a-z0-9][a-z0-9-]*$ ]] && [ "$name" != "$relative" ]; then
                root="${WORK%/}/pub/$name"
            else
                root="$WORK"
            fi
            ;;
        "$work"/*) root="$WORK" ;;
    esac
    if [ -n "$root" ]; then
        with_publish_lock "$root" -s copy_compat_binary "$src" "$dest"
    else
        copy_compat_binary "$src" "$dest"
    fi
}

# All consumers derive their paths from PUBLISH_ROOT. Matching old environment
# values are harmless; conflicting values must never select another root.
resolve_publish_context() {
    local root context bin
    WORK="${WORK:-/work}"
    PUBLISH_ROOT="${PUBLISH_ROOT:-$WORK}"
    validate_publish_root "$PUBLISH_ROOT" || return 1
    root="$(realpath -ms -- "$PUBLISH_ROOT")" || return 1
    case "$root" in
        /work|/work/*) ;;
        *) echo "image contexts must be on the volume mounted at /work" >&2; return 1 ;;
    esac
    context="${root#/work}/imgctx"
    context="${context#/}"
    bin="$root/out/bin"
    if [ "${CONTEXT_ROOT+x}" = x ] && [ "$CONTEXT_ROOT" != "$context" ]; then
        echo "CONTEXT_ROOT is no longer an input; PUBLISH_ROOT=$PUBLISH_ROOT requires CONTEXT_ROOT=$context" >&2
        return 1
    fi
    if [ "${BUILT_BIN+x}" = x ] && [ "$BUILT_BIN" != "$bin" ]; then
        echo "BUILT_BIN is no longer an input; PUBLISH_ROOT=$PUBLISH_ROOT requires BUILT_BIN=$bin" >&2
        return 1
    fi
    CONTEXT_ROOT="$context"
    BUILT_BIN="$bin"
    CONTEXT_PATH="$root/imgctx"
    IMG_PATH="$root/img"
    if [ "$root" = /work ]; then
        POD_PREFIX="kaniko"
        IMG_SUBPATH="img"
    else
        POD_PREFIX="$(printf '%s' "$root" | sha256sum)" || return 1
        POD_PREFIX="kaniko-${POD_PREFIX:0:12}"
        IMG_SUBPATH="${root#/work/}/img"
    fi
    validate_publish_root "$PUBLISH_ROOT" "$CONTEXT_PATH" "$IMG_PATH" "$BUILT_BIN"
}

# One persistent inode per root, never removed or replaced. The subshell owns
# the descriptor, so every return and handled signal releases the lock.
with_publish_lock() (
    local root="$1" mode="$2" lock wait="${publish_lock_wait:-60}"
    shift 2
    validate_publish_root "$root" || return 1
    command -v flock > /dev/null || { echo "flock from util-linux is required for PUBLISH_ROOT=$root" >&2; return 1; }
    mkdir -p -- "$root" || return 1
    exec {lock}> "$root/.publish.lock" || return 1
    flock "$mode" -w "$wait" "$lock" || {
        echo "could not acquire publish lock ($mode) within $wait seconds for PUBLISH_ROOT=$root: $root/.publish.lock" >&2
        return 1
    }
    "$@"
)

# Insert volume paths after all other template substitutions. WORK can contain
# punctuation or template tokens, so paths travel as YAML strings, never as sed
# replacements or text to be substituted again.
render_image_paths() {
    local line value index
    local -a paths=("$1" "$2")
    for index in 0 1; do
        value="${paths[$index]}"
        value="${value//\\/\\\\}"
        value="${value//\"/\\\"}"
        value="${value//$'\n'/\\n}"
        value="${value//$'\r'/\\r}"
        value="${value//$'\t'/\\t}"
        paths[$index]="\"$value\""
    done
    while IFS= read -r line; do
        case "$line" in
            *__CONTEXT_SUBPATH__) printf '%s%s\n' "${line%__CONTEXT_SUBPATH__}" "${paths[0]}" ;;
            *__IMG_SUBPATH__) printf '%s%s\n' "${line%__IMG_SUBPATH__}" "${paths[1]}" ;;
            *) printf '%s\n' "$line" ;;
        esac
    done
}

# Keep the existing bare binary names; additional records use miner/ and
# context/ prefixes so existing release readers still find the same names.
provenance_sha256() {
    local prov="$1" name="$2" line hash=""
    while IFS= read -r line; do
        if [[ "$line" =~ ^\ \ ([0-9a-f]{64})\ \*(.+)$ ]] && [ "${BASH_REMATCH[2]}" = "$name" ]; then
            [ -z "$hash" ] || { echo "duplicate hash for $name in $prov" >&2; return 1; }
            hash="${BASH_REMATCH[1]}"
        fi
    done < "$prov"
    [ -n "$hash" ] || { echo "no hash for $name in $prov; publish again" >&2; return 1; }
    printf '%s\n' "$hash"
}

verify_file_hash() {
    local prov="$1" name="$2" file="$3" expected actual
    check_publish_paths "$file" || return 1
    [ -f "$file" ] || { echo "missing published file: $file" >&2; return 1; }
    expected="$(provenance_sha256 "$prov" "$name")" || return 1
    actual="$(sha256sum < "$file")" || return 1
    [ "${actual%% *}" = "$expected" ] || { echo "sha256 differs from $prov: $file" >&2; return 1; }
}

# Hash regular files recursively, without following links. The optional names
# are temporary markers owned by the caller, never image inputs.
write_file_hashes() (
    local dir="$1" prefix="$2" file relative hash ignored skip
    shift 2
    shopt -s globstar dotglob nullglob
    for file in "$dir"/**; do
        [ ! -L "$file" ] || { echo "symbolic link in published files: $file" >&2; return 1; }
        [ ! -d "$file" ] || continue
        relative="${file#"$dir/"}"
        skip=0
        for ignored in PROVENANCE.txt "$@"; do
            [ "$relative" != "$ignored" ] || skip=1
        done
        [ "$skip" = 0 ] || continue
        [ -f "$file" ] || { echo "not a regular published file: $file" >&2; return 1; }
        hash="$(sha256sum < "$file")" || return 1
        printf '  %s *%s%s\n' "${hash%% *}" "$prefix" "$relative"
    done
)

# Check both directions: every file needs a record, and every record needs a
# file. Only PROVENANCE.txt itself is excluded from its own checksum list.
verify_published_files() (
    local dir="$1" prov="$2" prefix="$3" line name relative file actual count=0
    local -A hashes=()
    check_publish_paths "$dir" "$prov" || return 1
    [ -f "$prov" ] || { echo "no PROVENANCE.txt at $prov; publish again" >&2; return 1; }
    while IFS= read -r line; do
        if [[ "$line" =~ ^\ \ ([0-9a-f]{64})\ \*(.+)$ ]]; then
            actual="${BASH_REMATCH[1]}"
            name="${BASH_REMATCH[2]}"
            [[ "$name" = "$prefix"* ]] || continue
            relative="${name#"$prefix"}"
            case "$relative" in
                ""|/*|*[!a-zA-Z0-9_./-]*|*//*|.|./*|*/./*|*/.|..|../*|*/../*|*/..)
                    echo "invalid published file name in $prov" >&2; return 1 ;;
            esac
            [ -z "${hashes[$relative]+present}" ] || { echo "duplicate hash for $name in $prov" >&2; return 1; }
            hashes["$relative"]="$actual"
            check_publish_paths "$dir/$relative" || return 1
            [ -f "$dir/$relative" ] || { echo "missing published file: $dir/$relative" >&2; return 1; }
            count=$((count + 1))
        fi
    done < "$prov"
    [ "$count" -gt 0 ] || {
        echo "no $prefix hashes in $prov; publish again" >&2
        if [ "$prefix" = context/ ]; then
            echo "contexts without complete image-input provenance are refused; rebuild an M4 image with the scripts kept with the M4 release, or publish and stage a new build" >&2
        fi
        return 1
    }
    shopt -s globstar dotglob nullglob
    for file in "$dir"/**; do
        [ ! -L "$file" ] || { echo "symbolic link in published files: $file" >&2; return 1; }
        [ ! -d "$file" ] || continue
        [ "$file" != "$dir/PROVENANCE.txt" ] || continue
        relative="${file#"$dir/"}"
        [ -f "$file" ] || { echo "not a regular published file: $file" >&2; return 1; }
        [ -n "${hashes[$relative]+present}" ] || {
            echo "no hash for $prefix$relative in $prov; publish again" >&2
            if [ "$prefix" = context/ ]; then
                echo "contexts without complete image-input provenance are refused; rebuild an M4 image with the scripts kept with the M4 release, or publish and stage a new build" >&2
            fi
            return 1
        }
        actual="$(sha256sum < "$file")" || return 1
        [ "${actual%% *}" = "${hashes[$relative]}" ] || { echo "sha256 differs from $prov: $file" >&2; return 1; }
    done
)

# The identity was recorded before compilation, never inferred at publication.
check_build_source() {
    local src="$1" head="$2" current dirty
    local -a paths=(contrib/signet/miner test/functional/test_framework)
    current="$(git -C "$src" rev-parse HEAD)" || return 1
    [ "$current" = "$head" ] || { echo "source HEAD differs from the recorded build head; not publishing" >&2; return 1; }
    dirty="$(git -C "$src" status --porcelain --untracked-files=all -- "${paths[@]}")" || return 1
    [ -z "$dirty" ] || { echo "miner source paths have changes against HEAD; not publishing" >&2; return 1; }
    git -C "$src" diff --quiet "$head" -- "${paths[@]}" \
        || { echo "miner source paths differ from the recorded head; not publishing" >&2; return 1; }
}

# Take only tracked miner inputs from the same export used by the compiler.
snapshot_miner_files() {
    local src="$1" dest="$2" head="$3" build_src="$4" entries mode kind object path actual
    check_build_source "$src" "$head" || return 1
    entries="$(git -C "$src" ls-tree -r "$head" -- contrib/signet/miner test/functional/test_framework)" || return 1
    [ -n "$entries" ] || { echo "no miner files at $src" >&2; return 1; }
    while read -r mode kind object path; do
        case "$mode:$kind:$path" in
            100644:blob:*|100755:blob:*) ;;
            *) echo "miner source is not a regular tracked file" >&2; return 1 ;;
        esac
        case "$path" in
            *[!a-zA-Z0-9_./-]*|*/__pycache__/*) echo "invalid miner source path" >&2; return 1 ;;
        esac
        check_publish_paths "$build_src/$path" || return 1
        actual="$(git -C "$src" hash-object --no-filters -- "$build_src/$path")" || return 1
        [ "$actual" = "$object" ] || { echo "exported miner file differs from the recorded head: $path" >&2; return 1; }
        mkdir -p -- "$dest/${path%/*}" || return 1
        install -m "${mode#100}" -- "$build_src/$path" "$dest/$path" || return 1
    done <<< "$entries"
    [ -f "$dest/contrib/signet/miner" ] && [ -d "$dest/test/functional/test_framework" ] \
        || { echo "incomplete miner source paths at $build_src" >&2; return 1; }
}

copy_node_dockerfile() {
    check_publish_paths "$1" "$2" || return 1
    install -m 0644 -- "$1" "$2"
}

# publish_binaries <root> <staged bin> <provenance> <default Dockerfile.node> <tree> <export>
# Snapshot the default Dockerfile before locking a named root. Never nest roots.
publish_binaries() (
    local root="$1" stage="$2" prov="$3" dockerfile="$4" src="$5" build_src="$6" private=""
    trap '[ -z "$private" ] || rm -rf -- "$private"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [ "$(realpath -ms -- "$root")" != "$(realpath -ms -- "$WORK")" ]; then
        private="$(mktemp -d)" || return 1
        with_publish_lock "$WORK" -s copy_node_dockerfile "$dockerfile" "$private/Dockerfile.node" || return 1
        dockerfile="$private/Dockerfile.node"
    fi
    with_publish_lock "$root" -x publish_binaries_locked "$root" "$stage" "$prov" "$dockerfile" "$src" "$build_src"
)

publish_binaries_locked() {
    local root="$1" stage="$2" prov="$3" dockerfile="$4" src="$5" build_src="$6" file b head="" line
    local published="$1/out/bin" ctx="$1/imgctx/node" miner="$1/out/miner"
    validate_publish_root "$root" "$stage" "$prov" "$dockerfile" \
        "$published/.PROVENANCE.txt.tmp" "$ctx/.PROVENANCE.txt.tmp" "$miner/.PROVENANCE.txt.tmp" || return 1
    while IFS= read -r line; do
        if [[ "$line" =~ ^head[[:space:]]*:[[:space:]]*([0-9a-fA-F]{40}|[0-9a-fA-F]{64})[[:space:]]*$ ]]; then
            head="${BASH_REMATCH[1]}"
        fi
    done < "$prov"
    [ -n "$head" ] || { echo "no head commit in $prov" >&2; return 1; }
    check_build_source "$src" "$head" || return 1
    mkdir -p "$published" "$ctx/bin" "$miner" || return 1
    # Invalidate every destination before changing any of its inputs.
    rm -f "$published/PROVENANCE.txt" "$ctx/PROVENANCE.txt" "$miner/PROVENANCE.txt" \
        "$published/.PROVENANCE.txt.tmp" "$ctx/.PROVENANCE.txt.tmp" "$miner/.PROVENANCE.txt.tmp" || return 1
    rm -f "$published"/* "$ctx/bin"/* || return 1
    rm -rf -- "$miner" || return 1
    mkdir -p "$miner" || return 1
    for file in "$stage"/*; do
        [ "${file##*/}" != PROVENANCE.txt ] || continue
        check_publish_paths "$file" || return 1
        cp -p -- "$file" "$published/" || return 1
        verify_file_hash "$prov" "${file##*/}" "$published/${file##*/}" || return 1
    done
    for b in bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet; do
        if [ -f "$published/$b" ]; then
            cp -p -- "$published/$b" "$ctx/bin/$b" || return 1
            verify_file_hash "$prov" "$b" "$ctx/bin/$b" || return 1
        fi
    done
    if [ "$ctx/Dockerfile.node" != "$dockerfile" ]; then
        cp -p -- "$dockerfile" "$ctx/Dockerfile.node" || return 1
    fi
    snapshot_miner_files "$src" "$miner" "$head" "$build_src" || return 1
    cat "$prov" > "$published/.PROVENANCE.txt.tmp" || return 1
    {
        echo "miner files         :"
        write_file_hashes "$miner" miner/ || return 1
        echo "context files       :"
        write_file_hashes "$ctx" context/ || return 1
    } >> "$published/.PROVENANCE.txt.tmp" || return 1
    # Recheck identity and destination binaries before installing any marker.
    check_build_source "$src" "$head" || return 1
    for file in "$stage"/*; do
        b="${file##*/}"
        [ "$b" != PROVENANCE.txt ] || continue
        verify_file_hash "$prov" "$b" "$published/$b" || return 1
        if [ -f "$ctx/bin/$b" ]; then
            verify_file_hash "$prov" "$b" "$ctx/bin/$b" || return 1
        fi
    done
    install -m 0644 "$published/.PROVENANCE.txt.tmp" "$stage/PROVENANCE.txt" || return 1
    for file in "$miner" "$ctx"; do
        install -m 0644 "$published/.PROVENANCE.txt.tmp" "$file/.PROVENANCE.txt.tmp" || return 1
    done
    # The node context marker is the last write of a complete publication.
    for file in "$published" "$miner" "$ctx"; do
        mv -f -- "$file/.PROVENANCE.txt.tmp" "$file/PROVENANCE.txt" || return 1
    done
}

# Default staging needs neither the shared source tree nor git. BUILT_TREE is
# the deliberate escape hatch for older publications and operator-owned trees.
stage_miner_files() {
    with_publish_lock "$4" -x stage_miner_files_locked "$@"
}

stage_miner_files_locked() (
    local src="$1" bin="$2" target="$3" root="$4" mode="$5" expected="$6" archive_size="${7:-}"
    local ctx="" transaction="" committed=0 installing=0 b file left right stale now modified
    cleanup_miner_context() {
        local status=$? remove_transaction=1
        trap - EXIT
        trap '' HUP INT TERM PIPE
        if [ -n "$transaction" ]; then
            if [ "$committed" = 0 ]; then
                # The absence of context means its rename finished, even if
                # a signal arrived before the following shell assignment.
                if [ "$installing" = 1 ] && [ ! -d "$transaction/context" ]; then
                    rm -rf -- "$target" || { status=1; remove_transaction=0; }
                fi
                if [ -d "$transaction/previous" ]; then
                    mv -T -- "$transaction/previous" "$target" || { status=1; remove_transaction=0; }
                fi
            fi
            if [ "$remove_transaction" = 1 ]; then
                rm -rf -- "$transaction" || status=1
            else
                echo "could not restore miner context; previous files retained at $transaction/previous" >&2
            fi
        fi
        exit "$status"
    }
    trap cleanup_miner_context EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 141' PIPE
    validate_publish_root "$root" "$src" "$bin" "$bin/PROVENANCE.txt" "$target" || return 1
    target="$(realpath -ms -- "$target")" || return 1
    [ ! -e "$target" ] || [ -d "$target" ] || { echo "miner context is not a directory: $target" >&2; return 1; }
    for file in "$src" "$bin"; do
        file="$(realpath -ms -- "$file")" || return 1
        case "$file/" in
            "$target/"*) echo "miner context would replace its own input: $file" >&2; return 1 ;;
        esac
    done
    # Only the lock holder may remove an earlier helper's expired transaction.
    # Preserve its previous context if interruption left no complete target.
    now="$(date +%s)" || return 1
    shopt -s nullglob
    for stale in "$root/imgctx"/.miner-stage.*; do
        check_publish_paths "$stale" "$stale/previous" || return 1
        [ -d "$stale" ] || continue
        modified="$(stat -c %Y -- "$stale")" || return 1
        if [ "$((now - modified))" -gt "$MINER_STAGE_TIMEOUT" ]; then
            if [ -d "$stale/previous" ]; then
                if ! verify_published_files "$target" "$target/PROVENANCE.txt" context/; then
                    rm -rf -- "$target" || return 1
                    mv -T -- "$stale/previous" "$target" || return 1
                fi
            fi
            rm -rf -- "$stale" || return 1
        fi
    done
    [ -f "$bin/PROVENANCE.txt" ] || { echo "no PROVENANCE.txt at $bin; publish again" >&2; return 1; }
    if [ "$mode" = published ]; then
        [ -f "$src/PROVENANCE.txt" ] && [ -f "$src/contrib/signet/miner" ] \
            && [ -d "$src/test/functional/test_framework" ] || {
            echo "published miner files are missing at $src; publish again, or set BUILT_TREE explicitly to a tree you take responsibility for" >&2
            return 1
        }
        left="$(sha256sum < "$src/PROVENANCE.txt")" || return 1
        right="$(sha256sum < "$bin/PROVENANCE.txt")" || return 1
        [ "$left" = "$right" ] || {
            echo "miner files and binaries have different provenance; restore their matching publication, publish again, or set BUILT_TREE explicitly" >&2
            return 1
        }
        verify_published_files "$src" "$src/PROVENANCE.txt" miner/ || return 1
    else
        echo "WARNING: BUILT_TREE=$src is not checked; the operator is responsible for this tree." >&2
    fi
    [ -f "$src/contrib/signet/miner" ] && [ -d "$src/test/functional/test_framework" ] \
        || { echo "no miner source files at $src" >&2; return 1; }
    for b in bitcoin-cli bitcoin-util signet-slh-sign; do
        [ -x "$bin/$b" ] || { echo "no executable $b at $bin; publish a build with the M4-T and M4-B series" >&2; return 1; }
        verify_file_hash "$bin/PROVENANCE.txt" "$b" "$bin/$b" || return 1
    done
    mkdir -p -- "$root/imgctx" || return 1
    transaction="$(mktemp -d "$root/imgctx/.miner-stage.XXXXXX")" || return 1
    ctx="$transaction/context"
    mkdir -p "$ctx/bin" "$ctx/bitcoin/contrib/signet" "$ctx/bitcoin/test/functional" "$ctx/demo" || return 1
    cp "$bin/PROVENANCE.txt" "$ctx/.PROVENANCE.txt.tmp" || return 1
    cp -p "$src/contrib/signet/miner" "$ctx/bitcoin/contrib/signet/miner" || return 1
    cp -r "$src/test/functional/test_framework" "$ctx/bitcoin/test/functional/" || return 1
    shopt -s globstar nullglob
    for file in "$ctx/bitcoin"/**/__pycache__; do
        rm -rf -- "$file" || return 1
    done
    cp -p "$bin/bitcoin-cli" "$bin/bitcoin-util" "$bin/signet-slh-sign" "$ctx/bin/" || return 1
    for b in bitcoin-cli bitcoin-util signet-slh-sign; do
        verify_file_hash "$ctx/.PROVENANCE.txt.tmp" "$b" "$ctx/bin/$b" || return 1
    done
    if [ "$mode" = published ]; then
        verify_published_files "$ctx/bitcoin" "$ctx/.PROVENANCE.txt.tmp" miner/ || return 1
    fi
    # Check exactly these copied signer bytes before accepting the archive.
    # The public context stays intact until the complete payload is verified.
    b="$(wc -c < "$ctx/bin/signet-slh-sign")" || return 1
    printf '%s\n' "$b" || return 1
    cat "$ctx/bin/signet-slh-sign" || return 1
    receive_archive "$expected" "$transaction/producer.tar" "$archive_size" || return 1
    tar -C "$ctx" -xf "$transaction/producer.tar" || return 1
    for file in Dockerfile.miner miner-entrypoint.sh check-signer.sh demo/ark0.py demo/miner_loop.sh; do
        [ -f "$ctx/$file" ] || { echo "missing miner image input: $file" >&2; return 1; }
    done
    # Uploaded files must not change the already attested inputs.
    for b in bitcoin-cli bitcoin-util signet-slh-sign; do
        verify_file_hash "$ctx/.PROVENANCE.txt.tmp" "$b" "$ctx/bin/$b" || return 1
    done
    if [ "$mode" = published ]; then
        verify_published_files "$ctx/bitcoin" "$ctx/.PROVENANCE.txt.tmp" miner/ || return 1
    fi
    finalize_miner_context "$root" "$ctx" "$expected" || return 1
    # The receipt can be lost after commit. Matching provenance includes the
    # archive hash and all publication inputs, so a retry needs no replacement.
    # A new publication still stages even when its producer archive is unchanged.
    if [ -f "$target/PROVENANCE.txt" ]; then
        left="$(sha256sum < "$target/PROVENANCE.txt")" || return 1
        right="$(sha256sum < "$ctx/PROVENANCE.txt")" || return 1
        if [ "$left" = "$right" ]; then
            verify_published_files "$target" "$target/PROVENANCE.txt" context/ || return 1
            printf 'miner staging already done: producer archive sha256 %s\n' "$expected" || return 1
            return 0
        fi
    fi
    # Finish output while the old context is still recoverable. A broken
    # output stream must not turn diagnostics after commit into a failed run.
    find "$ctx" -maxdepth 3 -not -path "*/test_framework/*" | sort || return 1
    du -sh "$ctx" || return 1
    installing=1
    if [ -e "$target" ]; then
        mv -T -- "$target" "$transaction/previous" || return 1
    fi
    mv -T -- "$ctx" "$target" || return 1
    committed=1
)

# Called only by the process that holds the exclusive staging lock.
# Replace node-context records with hashes of every file the miner image takes.
finalize_miner_context() {
    local root="$1" ctx="$2" archive_sha256="$3" line
    validate_publish_root "$root" "$ctx" "$ctx/.PROVENANCE.txt.tmp" "$ctx/.PROVENANCE.txt.final" || return 1
    while IFS= read -r line; do
        if [[ "$line" =~ ^\ \ [0-9a-f]{64}\ \*context/ ]]; then continue; fi
        printf '%s\n' "$line"
    done < "$ctx/.PROVENANCE.txt.tmp" > "$ctx/.PROVENANCE.txt.final" || return 1
    printf 'producer archive sha256: %s\n' "$archive_sha256" >> "$ctx/.PROVENANCE.txt.final" || return 1
    write_file_hashes "$ctx" context/ .PROVENANCE.txt.tmp .PROVENANCE.txt.final \
        >> "$ctx/.PROVENANCE.txt.final" || return 1
    rm -f -- "$ctx/.PROVENANCE.txt.tmp" || return 1
    mv -f -- "$ctx/.PROVENANCE.txt.final" "$ctx/PROVENANCE.txt"
}

# Functions travel as code, paths as arguments. WORK is passed explicitly;
# none of these commands depend on the helper pod inheriting the host's env.
validate_publish_root_on_volume() {
    in_shell bash -c "$(declare -f check_publish_paths validate_publish_root)
WORK=\$1; shift
validate_publish_root \"\$@\"" bash "${WORK:-/work}" "$@"
}

# The watchdog lives inside the group it guards. Its own membership pins the
# group ID until its last signal, including after the transaction shell dies.
helper_watchdog() {
    local group="$1" seconds="$2"
    trap '' HUP INT TERM PIPE
    printf 'watchdog ready\n' || return 1
    # Readiness uses a private pipe, never the transport carrying build data.
    exec > /dev/null 2>&1
    sleep "$((seconds - 5))"
    kill -TERM -- "-$group"
    sleep 5
    kill -KILL -- "-$group"
}

# This supervisor is the session/group leader, so even a failed watchdog
# leaves one of our living processes holding the group ID during termination.
supervise_helper_transaction() {
    set +m
    local seconds="$1" label="$2" result="$3" code="$4" group="$$"
    local transaction watchdog ready="" ready_fd status=0 started=$SECONDS
    shift 4
    trap ':' HUP INT TERM PIPE
    coproc HELPER_WATCHDOG { helper_watchdog "$group" "$seconds"; }
    watchdog=$!
    ready_fd="${HELPER_WATCHDOG[0]:-}"
    if [ -z "$ready_fd" ] || ! IFS= read -r -t 5 ready <&"$ready_fd" || [ "$ready" != 'watchdog ready' ]; then
        printf 'watchdog-startup\n' > "$result"
        kill -KILL -- "-$group"
    fi
    exec {ready_fd}<&-
    # No transaction code, including lock acquisition, runs before readiness.
    bash -c "$code" bash "$@" <&0 &
    transaction=$!
    # Monitor both children. A watchdog exit never leaves a transaction running
    # until the original deadline; this supervisor ends its own group at once.
    while kill -0 "$transaction" 2>/dev/null && kill -0 "$watchdog" 2>/dev/null; do
        sleep 0.1
    done
    if kill -0 "$watchdog" 2>/dev/null; then
        wait "$transaction" || status=$?
        if [ "$status" = 137 ] || [ "$((SECONDS - started))" -ge "$((seconds - 5))" ]; then
            # A killed direct shell can leave nested cleanup holding a lock.
            # Once TERM starts, keep the watchdog armed through its final KILL.
            while kill -0 "$watchdog" 2>/dev/null; do sleep 0.1; done
        else
            printf '%s\n' "$status" > "$result"
            # End any remaining descendants and disarm the watchdog together.
            # We still belong to this group; no saved, unpinned ID is signalled.
            kill -KILL -- "-$group"
        fi
    fi
    wait "$watchdog" 2>/dev/null || : # Collect an unexpectedly ended watchdog.
    printf 'watchdog-ended\n' > "$result"
    kill -KILL -- "-$group"
}

run_helper_transaction() (
    set +m
    local seconds="$1" label="$2" completion="$3" code="$4"
    local supervisor state="" status=0 result
    shift 4
    command -v setsid > /dev/null || { echo "setsid from util-linux is required for helper deadlines" >&2; return 1; }
    trap '[ -z "$state" ] || rm -rf -- "$state"' EXIT
    # Losing the transport must not end supervision of the guarded group.
    trap ':' HUP INT TERM PIPE
    state="$(mktemp -d)" || return 1
    setsid bash -c "$(declare -f helper_watchdog supervise_helper_transaction)
supervise_helper_transaction \"\$@\"" bash "$seconds" "$label" "$state/status" "$code" "$@" <&0 &
    supervisor=$!
    while :; do
        status=0
        wait "$supervisor" 2>/dev/null || status=$? # Its group ends itself, including on success.
        kill -0 "$supervisor" 2>/dev/null || break
    done
    if [ ! -f "$state/status" ]; then
        if [ "$status" = 137 ]; then
            echo "$label exceeded its $seconds-second helper deadline" >&2
        else
            echo "$label supervisor ended without a transaction result (status $status)" >&2
        fi
        [ "$status" = 137 ] && return 137
        return 1
    fi
    IFS= read -r result < "$state/status" || return 1
    # Report only after group termination, so a blocked transport diagnostic
    # cannot delay ending a transaction whose watchdog has failed.
    case "$result" in
        watchdog-startup)
            echo "$label watchdog did not become ready; transaction not started" >&2
            return 1
            ;;
        watchdog-ended)
            echo "$label watchdog ended before the transaction group; group ended" >&2
            return 1
            ;;
    esac
    [[ "$result" =~ ^[0-9]+$ ]] && [ "$result" -le 255 ] || {
        echo "$label supervisor supplied an invalid transaction result" >&2
        return 1
    }
    # The group leader has been reaped after ending its entire group.
    if [ -n "$completion" ]; then
        printf '%s %s\n' "$completion" "$result" || return 1
    fi
    return "$result"
)

helper_command_on_volume() {
    local seconds="$1" label="$2" code="$3"
    # in_shell_stdin bounds the host transport separately from the helper.
    local helper_wait_seconds helper_wait_step="$label"
    shift 3
    [[ "$seconds" =~ ^[0-9]+$ ]] && [ "$seconds" -gt 5 ] || {
        echo "helper deadline must be greater than five seconds" >&2
        return 1
    }
    helper_wait_seconds=$((seconds + HELPER_WAIT_MARGIN))
    in_shell_stdin bash -c "$(declare -f helper_watchdog supervise_helper_transaction run_helper_transaction)
run_helper_transaction \"\$@\"" bash "$seconds" "$label" "${helper_completion_message:-}" "$code" "$@"
}

stage_miner_files_on_volume() {
    helper_command_on_volume "$MINER_STAGE_TIMEOUT" "miner staging" \
        "$(declare -f check_publish_paths validate_publish_root with_publish_lock receive_archive provenance_sha256 verify_file_hash verify_published_files write_file_hashes stage_miner_files stage_miner_files_locked finalize_miner_context)
WORK=\$1; MINER_STAGE_TIMEOUT=\$2; shift 2
stage_miner_files \"\$@\"" "${WORK:-/work}" "$MINER_STAGE_TIMEOUT" "$@"
}

# Own the exchange in a separate process group. wait is interruptible even
# when that group is in a FIFO open, a signer check or a transport read.
collect_miner_files() {
    local src="$1" bin="$2" ctx="$3" root="$4" mode="$5" producer="$6"
    local exchange="" worker="" status=0 launching=0 cancelled=0 attempt previous_signals monitor=0
    previous_signals="$(trap -p HUP INT TERM)"
    case "$-" in *m*) monitor=1 ;; esac
    cleanup_miner_transfer() {
        local status="$1"
        trap '' HUP INT TERM
        if [ -n "$worker" ]; then
            # The group owns the transport and every local IO child. Allow
            # handled TERM cleanup, then enforce a five-second cancellation bound.
            if kill -0 -- "-$worker" 2>/dev/null; then
                kill -TERM -- "-$worker" 2>/dev/null || : # The group may have just exited.
            elif kill -0 "$worker" 2>/dev/null; then
                kill -TERM "$worker" 2>/dev/null || : # It may not have created its group yet.
            fi
            for ((attempt = 0; attempt < 50; attempt++)); do
                kill -0 -- "-$worker" 2>/dev/null || break
                sleep 0.1
            done
            if kill -0 -- "-$worker" 2>/dev/null; then
                kill -KILL -- "-$worker" 2>/dev/null || : # Exit can race the final kill.
            fi
            if kill -0 "$worker" 2>/dev/null; then
                kill -KILL "$worker" 2>/dev/null || : # Also cover cancellation before group creation.
            fi
            wait "$worker" 2>/dev/null || : # Its status was collected above, or cancellation is intended.
        fi
        [ -z "$exchange" ] || rm -rf -- "$exchange" || status=1
        return "$status"
    }
    # Stay in the invoking shell so a signal to stage-miner.sh interrupts wait
    # immediately. Keep its EXIT trap, which owns the producer upload snapshot.
    trap 'if [ "$launching" = 1 ]; then cancelled=129; else cleanup_miner_transfer 129 || :; exit 129; fi' HUP
    trap 'if [ "$launching" = 1 ]; then cancelled=130; else cleanup_miner_transfer 130 || :; exit 130; fi' INT
    trap 'if [ "$launching" = 1 ]; then cancelled=143; else cleanup_miner_transfer 143 || :; exit 143; fi' TERM
    exchange="$(mktemp -d)" || status=1
    if [ "$status" = 0 ]; then
        launching=1
        set -m
        exchange_miner_files "$src" "$bin" "$ctx" "$root" "$mode" "$exchange" "$producer" &
        worker=$!
        set +m
        launching=0
        if [ "$cancelled" != 0 ]; then
            cleanup_miner_transfer "$cancelled" || :
            exit "$cancelled"
        fi
        wait "$worker" || status=$?
    fi
    cleanup_miner_transfer "$status" || status=$?
    trap - HUP INT TERM
    eval "$previous_signals"
    if [ "$monitor" = 1 ]; then set -m; fi
    return "$status"
}

exchange_miner_files() (
    # Descendants stay in the worker's process group for bounded cancellation.
    set +m
    local src="$1" bin="$2" ctx="$3" root="$4" mode="$5" exchange="$6" producer="$7"
    local transfer="" input="" output="" input_anchor="" output_anchor="" expected archive_size size status=0
    cleanup_miner_exchange() {
        local status=$?
        trap - EXIT
        trap '' HUP INT TERM
        [ -z "$input" ] || exec {input}>&-
        [ -z "$output" ] || exec {output}<&-
        [ -z "$input_anchor" ] || exec {input_anchor}>&-
        [ -z "$output_anchor" ] || exec {output_anchor}>&-
        if [ -n "$transfer" ]; then
            case "$status" in
                129|130|143)
                    kill -KILL "$transfer" 2>/dev/null || : # Cancellation still ends the local transport.
                    ;;
            esac
            # Closed pipes let the helper finish cleanup and report its own
            # deadline. The host transport has a separate, longer bound.
            wait "$transfer" 2>/dev/null || : # Reap success, failure or cancellation; never open a FIFO here.
        fi
        exit "$status"
    }
    trap cleanup_miner_exchange EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    # Archive creation belongs to this cancellable group as well. Do not
    # start a receiver when tar emitted a valid archive but failed.
    # Snapshot timestamps and ownership vary between invocations. Keep those
    # tar headers fixed so retrying unchanged inputs sends the same archive.
    tar -C "$producer" -cf "$exchange/producer.tar" \
        --mtime=@0 --owner=0 --group=0 --numeric-owner \
        Dockerfile.miner miner-entrypoint.sh check-signer.sh demo/ark0.py demo/miner_loop.sh || return 1
    expected="$(sha256sum < "$exchange/producer.tar")" || return 1
    expected="${expected%% *}"
    archive_size="$(wc -c < "$exchange/producer.tar")" || return 1
    mkfifo "$exchange/input" "$exchange/output" || return 1
    # O_RDWR anchors do not wait for a peer. Open the host's two ends before
    # launching transport, then close anchors in both processes so EOF works.
    exec {input_anchor}<> "$exchange/input"
    exec {output_anchor}<> "$exchange/output"
    exec {input}> "$exchange/input"
    exec {output}< "$exchange/output"
    (
        exec {input}>&-
        exec {output}<&-
        exec {input_anchor}>&-
        exec {output_anchor}>&-
        printf 'connected\n' || exit 1
        stage_miner_files_on_volume "$src" "$bin" "$ctx" "$root" "$mode" "$expected" "$archive_size"
    ) < "$exchange/input" > "$exchange/output" &
    transfer=$!
    IFS= read -r -t 60 size <&"$output" && [ "$size" = connected ] || {
        echo "miner transfer did not open its FIFOs within 60 seconds" >&2
        return 1
    }
    exec {input_anchor}>&-
    input_anchor=""
    exec {output_anchor}>&-
    output_anchor=""
    IFS= read -r size <&"$output" || { echo "miner staging did not supply the signer" >&2; return 1; }
    [[ "$size" =~ ^[0-9]+$ ]] && [ "$size" -gt 0 ] || { echo "invalid staged signer size" >&2; return 1; }
    check_streamed head -c "$size" <&"$output" || {
        echo "the staged signet-slh-sign is not a release signer; not staging it" >&2
        return 1
    }
    cat "$exchange/producer.tar" >&"$input" || return 1
    printf 'commit %s\n' "$expected" >&"$input" || return 1
    exec {input}>&-
    input=""
    cat <&"$output" || return 1
    wait "$transfer" || status=$?
    transfer=""
    return "$status"
)

# Receive and compare outside the contexts, on the same volume for an atomic
# rename. Identical files stay untouched; only permitted node changes invalidate markers.
seed_context_file_locked() (
    local root="$1" replace="$2" relative="$3" dest="$1/$3" private="" incoming rc
    case "$relative" in
        imgctx/node/Dockerfile.node|imgctx/builder/Dockerfile.builder) ;;
        *) echo "unknown seeded context file: $relative" >&2; return 1 ;;
    esac
    trap '[ -z "$private" ] || rm -rf -- "$private"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    validate_publish_root "$root" "$dest" || return 1
    private="$(mktemp -d "$root/.seed-context.XXXXXX")" || return 1
    incoming="$private/${dest##*/}"
    cat > "$incoming" || return 1
    if [ -f "$dest" ]; then
        rc=0
        cmp -s -- "$incoming" "$dest" || rc=$?
        case "$rc" in
            0) return 0 ;;
            1) ;;
            *) echo "could not compare the seeded ${dest##*/}" >&2; return 1 ;;
        esac
        [ "$replace" = 1 ] || {
            echo "${dest##*/} differs at ${dest%/*}; use seed.sh --replace-node-dockerfile to replace Dockerfiles, then publish again" >&2
            return 1
        }
    fi
    chmod 0644 "$incoming" || return 1
    mkdir -p -- "${dest%/*}" || return 1
    if [ "$relative" = imgctx/node/Dockerfile.node ]; then
        rm -f -- "$root/out/bin/PROVENANCE.txt" "$root/out/miner/PROVENANCE.txt" "$root/imgctx/node/PROVENANCE.txt" || return 1
    fi
    mv -f -- "$incoming" "$dest"
)

seed_node_dockerfile() {
    with_publish_lock "$1" -x seed_node_dockerfile_locked "$@"
}

seed_node_dockerfile_locked() {
    seed_context_file_locked "$1" "$2" imgctx/node/Dockerfile.node
}

seed_node_dockerfile_on_volume() {
    helper_command_on_volume "$HELPER_TIMEOUT" "Dockerfile seeding" "$(declare -f check_publish_paths validate_publish_root with_publish_lock seed_context_file_locked seed_node_dockerfile seed_node_dockerfile_locked)
WORK=\$1; shift
seed_node_dockerfile \"\$WORK\" \"\$@\"" "${WORK:-/work}" "$@"
}

# Patch inputs may contain regular files and directories, never links.
check_seed_inputs() (
    local dir="$1" file
    shopt -s globstar dotglob nullglob
    for file in "$dir"/**; do
        [ "$file" != "$dir" ] && [ "$file" != "$dir/" ] || continue
        [ ! -L "$file" ] || { echo "symbolic link in seeded inputs: $file" >&2; return 1; }
        [ -d "$file" ] || [ -f "$file" ] || {
            echo "not a regular seeded input: $file" >&2
            return 1
        }
    done
)
# The caller holds WORK's build lock and the root's exclusive publish lock.
# Patch directories are build inputs: always replace them, with no flag or
# same-content skip, including removal of a series absent from this checkout.
seed_workspace_locked() {
    local root="$1" replace="$2" incoming="$3" set_name dest wanted
    for set_name in master m05 spacing m1 m2 m2a m2b m3 m4 m4r m4t m4b m5w m5k backports; do
        dest="$root/patches/$set_name"
        wanted="$incoming/patches/$set_name"
        check_publish_paths "$dest" "$wanted" || return 1
        if [ -d "$dest" ]; then check_seed_inputs "$dest" || return 1; fi
        if [ -d "$wanted" ]; then check_seed_inputs "$wanted" || return 1; fi
        rm -rf -- "$dest" || return 1
        if [ -d "$wanted" ]; then
            mkdir -p -- "$root/patches" || return 1
            cp -a -- "$wanted" "$dest" || return 1
        fi
    done
    seed_context_file_locked "$root" "$replace" imgctx/builder/Dockerfile.builder \
        < "$incoming/imgctx/builder/Dockerfile.builder" || return 1
    seed_node_dockerfile_locked "$root" "$replace" \
        < "$incoming/imgctx/node/Dockerfile.node" || return 1
    mkdir -p -- "$root/imgctx/node/bin" "$root/img" || return 1
    for set_name in master m05 spacing m1 m2 m2a m2b m3 m4 m4r m4t m4b m5w m5k backports; do
        if [ -d "$root/patches/$set_name" ]; then
            ( cd "$root/patches/$set_name" && sha256sum -c --quiet SHA256SUMS* ) || return 1
            printf 'seeded patch set: %s, checksums verified\n' "$set_name"
        fi
    done
}

seed_workspace() (
    local replace="$1" expected="$2" incoming=""
    trap '[ -z "$incoming" ] || rm -rf -- "$incoming"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    incoming="$(mktemp -d)" || return 1
    receive_archive "$expected" "$incoming/seed.tar" || return 1
    tar -C "$incoming" -xf "$incoming/seed.tar" || return 1
    acquire_build_lock || return 1
    with_publish_lock "${WORK:-/work}" -x seed_workspace_locked "${WORK:-/work}" "$replace" "$incoming"
)

seed_workspace_on_volume() {
    helper_command_on_volume "$HELPER_TIMEOUT" "workspace seeding" "$(declare -f check_publish_paths validate_publish_root acquire_build_lock with_publish_lock receive_archive check_seed_inputs seed_context_file_locked seed_node_dockerfile_locked seed_workspace_locked seed_workspace)
WORK=\$1; shift
seed_workspace \"\$@\"" "${WORK:-/work}" "$@"
}

copy_image_context() {
    with_publish_lock "$1" -s copy_image_context_locked "$@"
}

copy_image_context_locked() (
    local root="$1" src="$2" dest="$3" target="$4" handoff="${5:-0}" copied=0 cleanup_armed=0 confirmation
    cleanup_image_copy() {
        local status=$?
        trap - EXIT
        trap '' HUP INT TERM PIPE
        if [ "$cleanup_armed" = 1 ] && [ "$copied" = 0 ]; then rm -rf -- "$dest" || status=1; fi
        exit "$status"
    }
    trap cleanup_image_copy EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 141' PIPE
    validate_publish_root "$root" "$src" "$dest" || return 1
    cleanup_armed=1
    cp -a -- "$src/." "$dest/" || return 1
    touch -- "$dest" || return 1
    # The builder is a Dockerfile only, with no published build to attest to.
    if [ "$target" != builder ]; then
        verify_published_files "$dest" "$dest/PROVENANCE.txt" context/ || return 1
    fi
    if [ "$handoff" = 1 ]; then
        # Keep ownership until the host has seen the completed copy. A lost
        # connection before this acknowledgement cleans up under the deadline.
        printf 'context ready\n' || return 1
        IFS= read -r confirmation && [ "$confirmation" = 'context accepted' ] || return 1
    fi
    copied=1
)

# Reclaim a named private copy, or collect expired copies on the next build.
# Even a failed transport or a lock wait gives no evidence that copying ended:
# only acquiring this same root's exclusive lock permits removal.
reclaim_image_contexts_locked() (
    local root="$1" images="$2" seconds="$3" private="${4:-}" file now modified name
    local -a contexts=()
    validate_publish_root "$root" "$images" || return 1
    [ "$(realpath -ms -- "$images")" = "$(realpath -ms -- "$root/img")" ] || {
        echo "private image contexts must be in PUBLISH_ROOT/img" >&2
        return 1
    }
    now="$(date +%s)" || return 1
    shopt -s nullglob
    if [ -n "$private" ]; then
        name="${private#"$images/"}"
        case "$name" in
            .context-*) ;;
            *) echo "not a private image context: $private" >&2; return 1 ;;
        esac
        [[ "$name" != */* ]] || { echo "not a private image context: $private" >&2; return 1; }
        contexts=("$private")
    else
        contexts=("$images"/.context-*)
    fi
    for file in "${contexts[@]}"; do
        check_publish_paths "$file" || return 1
        [ -d "$file" ] || continue
        if [ -e "$file/.retained" ] || [ -L "$file/.retained" ]; then
            echo "private image context has a .retained marker; left for the operator: $file" >&2
            continue
        fi
        modified="$(stat -c %Y -- "$file")" || return 1
        if [ -n "$private" ] || [ "$((now - modified))" -gt "$seconds" ]; then
            rm -rf -- "$file" || return 1
        fi
    done
)

reclaim_image_contexts_on_volume() {
    # The copier can still use its whole deadline after transport loss. Allow
    # that lock wait, then a separate minute for removal, under our own watchdog.
    helper_command_on_volume "$((HELPER_TIMEOUT + CONTEXT_CLEANUP_MARGIN))" "image context cleanup" \
        "$(declare -f check_publish_paths validate_publish_root with_publish_lock reclaim_image_contexts_locked)
WORK=\$1; publish_lock_wait=\$2; shift 2
with_publish_lock \"\$1\" -x reclaim_image_contexts_locked \"\$@\"" \
        "${WORK:-/work}" "$HELPER_TIMEOUT" "$1" "$2" "$IMAGE_CONTEXT_RECLAIM_AGE" "${3:-}"
}

copy_image_context_on_volume() (
    set +m
    local transfer="" input="" output="" pipe_input="" pipe_output="" ready receipt="" status=0
    local host_wait=$((HELPER_TIMEOUT + HELPER_WAIT_MARGIN))
    local helper_completion_message='context complete'
    cleanup_image_transfer() {
        local status=$?
        trap - EXIT
        trap '' HUP INT TERM
        [ -z "$input" ] || exec {input}>&-
        [ -z "$output" ] || exec {output}<&-
        if [ -n "$transfer" ]; then
            # Reap the local transport. Its exit never proves that a remote
            # copier has ended; the owner's cleanup takes the exclusive lock.
            wait "$transfer" 2>/dev/null || : # The transport has its own deadline.
        fi
        exit "$status"
    }
    trap cleanup_image_transfer EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    coproc IMAGE_COPY {
        helper_command_on_volume "$HELPER_TIMEOUT" "image context copy" \
            "$(declare -f check_publish_paths validate_publish_root with_publish_lock verify_published_files copy_image_context copy_image_context_locked)
WORK=\$1; shift
copy_image_context \"\$@\"" "${WORK:-/work}" "$@" 1
    }
    transfer="${IMAGE_COPY_PID:-}"
    [ -n "$transfer" ] && [ -n "${IMAGE_COPY[1]:-}" ] && [ -n "${IMAGE_COPY[0]:-}" ] || return 1
    pipe_input="${IMAGE_COPY[1]}"
    pipe_output="${IMAGE_COPY[0]}"
    # Duplicate the pipe ends before Bash discards the coprocess descriptors.
    exec {input}>&"$pipe_input"
    exec {output}<&"$pipe_output"
    exec {pipe_input}>&-
    exec {pipe_output}<&-
    IFS= read -r -t "$host_wait" ready <&"$output" || {
        status=$?
        if [ "$status" -gt 128 ]; then
            echo "image context copy exceeded its $host_wait-second host wait for context ready" >&2
        else
            echo "image context copy ended without its completion message" >&2
        fi
        return 1
    }
    case "$ready" in
        'context ready')
            printf 'context accepted\n' >&"$input" || return 1
            exec {input}>&-
            input=""
            IFS= read -r -t "$host_wait" receipt <&"$output" || {
                status=$?
                if [ "$status" -gt 128 ]; then
                    echo "image context copy exceeded its $host_wait-second host wait for completion" >&2
                else
                    echo "image context copy ended without its completion message" >&2
                fi
                return 1
            }
            ;;
        'context complete '*) receipt="$ready" ;;
        *)
            echo "image context copy supplied an unexpected context-ready response" >&2
            return 1
            ;;
    esac
    [[ "$receipt" =~ ^context\ complete\ ([0-9]+)$ ]] || {
        echo "image context copy supplied no valid completion message" >&2
        return 1
    }
    [ "${BASH_REMATCH[1]}" = 0 ] || return 1
    wait "$transfer" || status=$?
    transfer=""
    return "$status"
)

# Own the private directory for the entire build, including error and signal
# paths. Run the callback in a child shell so its EXIT trap cannot replace ours.
with_image_context() (
    local root="$1" src="$2" images="$3" target="$4" stop_consumer="$5" private nonce consumer_started=0
    shift 5
    validate_publish_root_on_volume "$root" "$src" "$images" "$images/p2mr-$target.tar" || return 1
    in_shell mkdir -p -- "$images" || return 1
    reclaim_image_contexts_on_volume "$root" "$images" || return 1
    # Choose the remote name here, so cleanup is armed even if creation
    # succeeds but the transport reports failure before returning to us.
    nonce="$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')" || return 1
    [[ "$nonce" =~ ^[0-9a-f]{32}$ ]] || { echo "could not name private image context" >&2; return 1; }
    private="$images/.context-$target-$nonce"
    remove_image_context() {
        local status=$?
        trap - EXIT
        trap '' HUP INT TERM
        # Cancellation can kill the callback before its EXIT trap finishes.
        # Confirm its pod has stopped before removing any context it could read.
        if [ "$consumer_started" = 1 ] && ! "$stop_consumer"; then
            if ! in_shell touch -- "$private/.retained"; then
                echo "could not mark retained private context; protect it before another image build: $private" >&2
            fi
            echo "could not stop image build; private context retained for the operator: $private" >&2
            exit 1
        fi
        if ! reclaim_image_contexts_on_volume "$root" "$images" "$private"; then
            echo "could not reclaim private image context under its exclusive lock: $private" >&2
            status=1
        fi
        exit "$status"
    }
    trap remove_image_context EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    in_shell mkdir -- "$private" || return 1
    copy_image_context_on_volume "$root" "$src" "$private" "$target" || return 1
    consumer_started=1
    ( "$@" "$private" )
)
