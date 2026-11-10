#!/usr/bin/env bash
#
# Publication helpers shared by the launcher, the build and the image scripts.
# Sourced, never executed. No cluster or build is needed to exercise them.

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
    local root="$1" mode="$2" lock
    shift 2
    validate_publish_root "$root" || return 1
    command -v flock > /dev/null || { echo "flock from util-linux is required for PUBLISH_ROOT=$root" >&2; return 1; }
    mkdir -p -- "$root" || return 1
    exec {lock}> "$root/.publish.lock" || return 1
    flock "$mode" -w 60 "$lock" || {
        echo "could not acquire publish lock ($mode) within 60 seconds for PUBLISH_ROOT=$root: $root/.publish.lock" >&2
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
    local src="$1" bin="$2" ctx="$3" root="$4" mode="$5" b file left right
    validate_publish_root "$root" "$src" "$bin" "$bin/PROVENANCE.txt" "$ctx" || return 1
    ctx="$(realpath -ms -- "$ctx")" || return 1
    for file in "$src" "$bin"; do
        file="$(realpath -ms -- "$file")" || return 1
        case "$file/" in
            "$ctx/"*) echo "miner context would replace its own input: $file" >&2; return 1 ;;
        esac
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
    rm -rf -- "$ctx" || return 1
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
    # The host checks exactly these signer bytes before sending its tar stream.
    # A rejected signer closes stdin; a tar error leaves no final marker.
    b="$(wc -c < "$ctx/bin/signet-slh-sign")" || return 1
    printf '%s\n' "$b" || return 1
    cat "$ctx/bin/signet-slh-sign" || return 1
    tar -C "$ctx" -xf - || return 1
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
    finalize_miner_context "$root" "$ctx" || return 1
    find "$ctx" -maxdepth 3 -not -path "*/test_framework/*" | sort
    du -sh "$ctx"
)

# Called only by the process that holds the exclusive staging lock.
# Replace node-context records with hashes of every file the miner image takes.
finalize_miner_context() {
    local root="$1" ctx="$2" line
    validate_publish_root "$root" "$ctx" "$ctx/.PROVENANCE.txt.tmp" "$ctx/.PROVENANCE.txt.final" || return 1
    while IFS= read -r line; do
        if [[ "$line" =~ ^\ \ [0-9a-f]{64}\ \*context/ ]]; then continue; fi
        printf '%s\n' "$line"
    done < "$ctx/.PROVENANCE.txt.tmp" > "$ctx/.PROVENANCE.txt.final" || return 1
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

# One helper process owns the exclusive lock for the entire exchange. It sends
# the copied signer first; only a successful host check releases the producer tar.
collect_miner_files() (
    local src="$1" bin="$2" ctx="$3" root="$4" mode="$5" producer="$6"
    local exchange="" transfer="" input="" output="" size status
    cleanup_miner_transfer() {
        local status=$?
        [ -z "$input" ] || exec {input}>&-
        [ -z "$output" ] || exec {output}<&-
        if [ -n "$transfer" ]; then
            wait "$transfer" || status=1
        fi
        [ -z "$exchange" ] || rm -rf -- "$exchange" || status=1
        exit "$status"
    }
    trap cleanup_miner_transfer EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    exchange="$(mktemp -d)" || return 1
    mkfifo "$exchange/input" "$exchange/output" || return 1
    in_shell_stdin bash -c "$(declare -f check_publish_paths validate_publish_root with_publish_lock provenance_sha256 verify_file_hash verify_published_files write_file_hashes stage_miner_files stage_miner_files_locked finalize_miner_context)
WORK=\$1; shift
stage_miner_files \"\$@\"" bash "${WORK:-/work}" "$src" "$bin" "$ctx" "$root" "$mode" \
        < "$exchange/input" > "$exchange/output" &
    transfer=$!
    exec {input}> "$exchange/input"
    exec {output}< "$exchange/output"
    IFS= read -r size <&"$output" || { echo "miner staging did not supply the signer" >&2; return 1; }
    [[ "$size" =~ ^[0-9]+$ ]] && [ "$size" -gt 0 ] || { echo "invalid staged signer size" >&2; return 1; }
    check_streamed head -c "$size" <&"$output" || {
        echo "the staged signet-slh-sign is not a release signer; not staging it" >&2
        return 1
    }
    tar -C "$producer" -cf - Dockerfile.miner miner-entrypoint.sh check-signer.sh demo/ark0.py demo/miner_loop.sh >&"$input" || return 1
    exec {input}>&-
    input=""
    cat <&"$output" || return 1
    status=0
    wait "$transfer" || status=$?
    transfer=""
    return "$status"
)

# An identical seeded Dockerfile is untouched. A deliberate replacement
# invalidates the publication before changing any attested input.
seed_node_dockerfile() {
    with_publish_lock "$1" -x seed_node_dockerfile_locked "$@"
}

seed_node_dockerfile_locked() (
    local root="$1" replace="$2" ctx="$1/imgctx/node" incoming="" rc
    trap '[ -z "$incoming" ] || rm -f -- "$incoming"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    mkdir -p -- "$ctx" || return 1
    incoming="$(mktemp "$ctx/.Dockerfile.node.XXXXXX")" || return 1
    cat > "$incoming" || return 1
    if [ -f "$ctx/Dockerfile.node" ]; then
        rc=0
        cmp -s -- "$incoming" "$ctx/Dockerfile.node" || rc=$?
        case "$rc" in
            0) return 0 ;;
            1) ;;
            *) echo "could not compare the seeded Dockerfile.node" >&2; return 1 ;;
        esac
        [ "$replace" = 1 ] || {
            echo "Dockerfile.node differs at $ctx; use seed.sh --replace-node-dockerfile to replace it, then publish again" >&2
            return 1
        }
    fi
    rm -f -- "$root/out/bin/PROVENANCE.txt" "$root/out/miner/PROVENANCE.txt" "$ctx/PROVENANCE.txt" || return 1
    chmod 0644 "$incoming" || return 1
    mv -f -- "$incoming" "$ctx/Dockerfile.node"
)

seed_node_dockerfile_on_volume() {
    in_shell_stdin bash -c "$(declare -f check_publish_paths validate_publish_root with_publish_lock seed_node_dockerfile seed_node_dockerfile_locked)
WORK=/work
seed_node_dockerfile /work \"\$@\"" bash "$@"
}

copy_image_context() {
    with_publish_lock "$1" -s copy_image_context_locked "$@"
}

copy_image_context_locked() {
    local root="$1" src="$2" dest="$3" target="$4"
    validate_publish_root "$root" "$src" "$dest" || return 1
    cp -a -- "$src/." "$dest/" || return 1
    # The builder is a Dockerfile only, with no published build to attest to.
    if [ "$target" != builder ]; then
        verify_published_files "$dest" "$dest/PROVENANCE.txt" context/ || return 1
    fi
}

# Own the private directory for the entire build, including error and signal
# paths. Run the callback in a child shell so its EXIT trap cannot replace ours.
with_image_context() (
    local root="$1" src="$2" images="$3" target="$4" private nonce
    shift 4
    validate_publish_root_on_volume "$root" "$src" "$images" "$images/p2mr-$target.tar" || return 1
    in_shell mkdir -p -- "$images" || return 1
    # Choose the remote name here, so cleanup is armed even if creation
    # succeeds but the transport reports failure before returning to us.
    nonce="$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')" || return 1
    [[ "$nonce" =~ ^[0-9a-f]{32}$ ]] || { echo "could not name private image context" >&2; return 1; }
    private="$images/.context-$target-$nonce"
    remove_image_context() {
        local status=$?
        in_shell rm -rf -- "$private" || { echo "could not remove private image context: $private" >&2; status=1; }
        exit "$status"
    }
    trap remove_image_context EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    in_shell mkdir -- "$private" || return 1
    in_shell bash -c "$(declare -f check_publish_paths validate_publish_root with_publish_lock verify_published_files copy_image_context copy_image_context_locked)
WORK=\$1; shift
copy_image_context \"\$@\"" bash "${WORK:-/work}" "$root" "$src" "$private" "$target" || return 1
    ( "$@" "$private" )
)
