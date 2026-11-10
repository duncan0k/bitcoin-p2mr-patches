#!/usr/bin/env bash
#
# Publication helpers shared by the launcher, the build and the image scripts.
# Sourced, never executed. No cluster or build is needed to exercise them.

validate_publish_root() {
    local root="$1" name
    case "$root" in
        /work|/work/*) ;;
        *) echo "PUBLISH_ROOT must be /work or an absolute path below it" >&2; return 1 ;;
    esac
    # Keep the spelling unambiguous, including when put into sed and YAML.
    case "$root" in
        *[!a-zA-Z0-9_./-]*|*..*|*/./*|*/.|*//*|*/)
            echo "PUBLISH_ROOT must use plain path components, with no .., dot component or trailing slash" >&2
            return 1
            ;;
    esac
    name="${root#/work/}"
    name="${name%%/*}"
    case "$name" in
        src|ccache|test-cache|test-tmp|patches|out|logs|archive|archives|runs|img|imgctx)
            echo "PUBLISH_ROOT is inside a directory reserved for build state: /work/$name" >&2
            return 1
            ;;
    esac
    if [ -n "${CCACHE_DIR:-}" ]; then
        case "$root/" in
            "${CCACHE_DIR%/}/"*) echo "PUBLISH_ROOT is inside CCACHE_DIR" >&2; return 1 ;;
        esac
    fi
}

# A different spelling must not lead back into the default context or source.
# Run on the volume as well as checking the spelling on the launcher. realpath
# -m also checks existing parents when the new directories do not exist yet.
check_publish_paths() {
    local root="$1" path resolved
    for path in "$root" "$root/out/bin" "$root/imgctx/node/bin" \
                "$root/imgctx/node/Dockerfile.node" "$root/imgctx/miner" "$root/img"; do
        resolved="$(realpath -m -- "$path")" || return 1
        [ "$resolved" = "$path" ] || {
            echo "publish path resolves somewhere else: $path -> $resolved" >&2
            return 1
        }
    done
}

# publish_binaries <root> <staged bin> <provenance> <default Dockerfile.node>
# The caller has already decided whether this run passed. Explicit returns
# also keep a failed copy fatal when a test calls this function in a condition.
publish_binaries() {
    local root="$1" stage="$2" prov="$3" dockerfile="$4" file b
    local published="$1/out/bin" ctx="$1/imgctx/node"
    check_publish_paths "$root" || return 1
    mkdir -p "$published" "$ctx/bin" || return 1
    # Invalidate both destinations before changing a single binary. In
    # particular the context marker must not survive a failed or interrupted cp.
    rm -f "$published/PROVENANCE.txt" "$ctx/PROVENANCE.txt" || return 1
    rm -f "$published"/* "$ctx/bin"/* || return 1
    for file in "$stage"/*; do
        # A reused run id can leave a marker in STAGE. Never copy it early.
        [ "${file##*/}" != PROVENANCE.txt ] || continue
        cp -p -- "$file" "$published/" || return 1
    done
    for b in bitcoind bitcoin-cli bitcoin-tx bitcoin-util bitcoin-wallet; do
        if [ -f "$stage/$b" ]; then
            cp -p -- "$stage/$b" "$ctx/bin/$b" || return 1
        fi
    done
    if [ "$ctx/Dockerfile.node" != "$dockerfile" ]; then
        cp -p -- "$dockerfile" "$ctx/Dockerfile.node" || return 1
    fi
    install -m 0644 "$prov" "$stage/PROVENANCE.txt" || return 1
    # Rename complete markers into place; an interrupted install must not leave
    # a partially written file that already says result: pass.
    for file in "$published" "$ctx"; do
        rm -f "$file/.PROVENANCE.txt.tmp" || return 1
        install -m 0644 "$prov" "$file/.PROVENANCE.txt.tmp" || return 1
        mv -f -- "$file/.PROVENANCE.txt.tmp" "$file/PROVENANCE.txt" || return 1
    done
}

# The helper pod has bash and coreutils but no git. Resolve the HEAD of the
# clone there from its loose ref or packed-refs, including detached HEADs.
# This reads only git metadata, never a source file that could contain keys.
built_tree_head() {
    local src="$1" gitdir="$1/.git" head ref hash name rest
    [ -d "$gitdir" ] || { echo "no git clone at $src" >&2; return 1; }
    head="$(cat "$gitdir/HEAD")" || return 1
    case "$head" in
        "ref: "*)
            ref="${head#ref: }"
            case "$ref" in
                refs/*) ;;
                *) echo "invalid HEAD ref at $src" >&2; return 1 ;;
            esac
            case "$ref" in
                *..*|*[!a-zA-Z0-9_./-]*) echo "invalid HEAD ref at $src" >&2; return 1 ;;
            esac
            if [ -f "$gitdir/$ref" ]; then
                head="$(cat "$gitdir/$ref")" || return 1
            else
                head=""
                if [ -f "$gitdir/packed-refs" ]; then
                    while read -r hash name rest; do
                        if [ "$name" = "$ref" ]; then head="$hash"; break; fi
                    done < "$gitdir/packed-refs"
                fi
            fi
            ;;
    esac
    case "$head" in
        ""|*[!0-9a-fA-F]*) echo "no head commit at $src" >&2; return 1 ;;
    esac
    case "${#head}" in
        40|64) printf '%s\n' "$head" ;;
        *) echo "invalid head commit at $src" >&2; return 1 ;;
    esac
}

require_built_tree_head() {
    local src="$1" prov="$2" head built_head="" line
    [ -f "$prov" ] || { echo "no PROVENANCE.txt at $prov" >&2; return 1; }
    while IFS= read -r line; do
        if [[ "$line" =~ ^head[[:space:]]*:[[:space:]]*([0-9a-fA-F]{40}|[0-9a-fA-F]{64})[[:space:]]*$ ]]; then
            built_head="${BASH_REMATCH[1]}"
            break
        fi
    done < "$prov"
    [ -n "$built_head" ] || { echo "no head commit in $prov" >&2; return 1; }
    head="$(built_tree_head "$src")" || return 1
    [ "$head" = "$built_head" ] || {
        echo "BUILT_TREE HEAD $head differs from the binaries' head $built_head in $prov" >&2
        return 1
    }
}

# Defaults derived from PUBLISH_ROOT. An explicit CONTEXT_ROOT keeps its old
# meaning: one directory directly under /work, including its tarball layout.
resolve_publish_context() {
    PUBLISH_ROOT="${PUBLISH_ROOT:-/work}"
    validate_publish_root "$PUBLISH_ROOT" || return 1
    if [ -n "${CONTEXT_ROOT:-}" ]; then
        case "$CONTEXT_ROOT" in
            img|-*|*[!a-z0-9-]*)
                echo "CONTEXT_ROOT must be one directory name of lower-case letters, digits and dashes, not img" >&2
                return 1
                ;;
        esac
        case "$CONTEXT_ROOT" in
            imgctx) POD_PREFIX="kaniko"; IMG_SUBPATH="img" ;;
            *) POD_PREFIX="kaniko-$CONTEXT_ROOT"; IMG_SUBPATH="$CONTEXT_ROOT/img" ;;
        esac
    else
        CONTEXT_ROOT="${PUBLISH_ROOT#/work}/imgctx"
        CONTEXT_ROOT="${CONTEXT_ROOT#/}"
        if [ "$PUBLISH_ROOT" = /work ]; then
            POD_PREFIX="kaniko"
            IMG_SUBPATH="img"
        else
            # Hash the full path so nested roots cannot share a pod name.
            POD_PREFIX="$(printf '%s' "$PUBLISH_ROOT" | sha256sum)" || return 1
            POD_PREFIX="kaniko-${POD_PREFIX:0:12}"
            IMG_SUBPATH="${PUBLISH_ROOT#/work/}/img"
        fi
    fi
    CONTEXT_PATH="/work/$CONTEXT_ROOT"
}

# The work volume has bash and coreutils, but the helper pod has no git. Keep
# this callable there, and in a temporary git clone in test-publish.sh.
stage_miner_files() {
    local src="$1" bin="$2" ctx="$3" root="$4" resolved
    check_publish_paths "$root" || return 1
    resolved="$(realpath -m -- "$ctx")" || return 1
    [ "$resolved" = "$ctx" ] || { echo "miner context resolves somewhere else: $ctx" >&2; return 1; }
    require_built_tree_head "$src" "$bin/PROVENANCE.txt" || return 1
    [ -f "$src/contrib/signet/miner" ] || { echo "no built tree at $src" >&2; return 1; }
    [ -x "$bin/bitcoin-cli" ] || { echo "no binaries at $bin" >&2; return 1; }
    [ -x "$bin/signet-slh-sign" ] || {
        echo "no signet-slh-sign at $bin: build with the M4-T and M4-B series (PATCH_SETS ending in m4r m4t m4b)" >&2
        return 1
    }
    rm -rf -- "$ctx" || return 1
    mkdir -p "$ctx/bin" "$ctx/bitcoin/contrib/signet" "$ctx/bitcoin/test/functional" "$ctx/demo" || return 1
    cp "$src/contrib/signet/miner" "$ctx/bitcoin/contrib/signet/miner" || return 1
    cp -r "$src/test/functional/test_framework" "$ctx/bitcoin/test/functional/" || return 1
    find "$ctx/bitcoin" -name __pycache__ -type d -prune -exec rm -rf {} + || return 1
    cp "$bin/bitcoin-cli" "$bin/bitcoin-util" "$bin/signet-slh-sign" "$ctx/bin/" || return 1
    cp "$bin/PROVENANCE.txt" "$ctx/PROVENANCE.txt" || return 1
}

# Functions travel as code, paths as arguments. The helper pod only executes
# these checked-in functions; it does not need a second uploaded script.
collect_miner_files() {
    in_shell bash -c "$(declare -f check_publish_paths built_tree_head require_built_tree_head stage_miner_files)
stage_miner_files \"\$@\"" bash "$@"
}
