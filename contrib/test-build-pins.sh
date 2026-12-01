#!/usr/bin/env bash
# Source-pin checks using bash, coreutils and git only. No network, root or container is needed.
# Run with: bash contrib/test-build-pins.sh
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
ok() { printf 'ok: %s\n' "$*"; }
refuses() {
    local rc=0
    "$@" > "$scratch/refusal.log" 2>&1 || rc=$?
    [ "$rc" = 2 ] || fail "expected exit 2, got $rc: $*"
}
contains_line() {
    local line
    while IFS= read -r line; do
        [ "$line" != "$2" ] || return 0
    done < "$1"
    return 1
}
no_calls() { [ ! -s "$scratch/calls" ] || fail "a stand-in was called: $(cat "$scratch/calls")"; }
system_git="$(command -v git)"
mkdir -p "$scratch/bin"
for name in mkdir tee apt-get curl git dpkg-query; do
    cat > "$scratch/bin/$name" <<'STANDIN'
#!/usr/bin/env bash
printf '%s\n' "${0##*/}" >> "$PIN_CALLS"
exit 99
STANDIN
    chmod +x "$scratch/bin/$name"
done
export PIN_CALLS="$scratch/calls"
check_path="$scratch/bin:$PATH"
public_repo=https://github.com/duncan0k/bitcoin-p2mr-patches.git
release_tag=ark0-node-m5
release_commit=cbe760107d029515968a78337c23ac8413825f6d
test_commit=0123456789abcdef0123456789abcdef01234567
expected_tree=ebf0aa6c6bf59226d75d34186b0146da5a164bf0
test_tag=test-release
patch_sets='patches patches-m05 patches-spacing patches-m1 patches-m2 patches-m3 patches-m4 patches-m4r patches-m4t patches-m4b patches-m5w patches-m5k patches-backports'

# The scripts carry the release pins. Scratch copies with the placeholders put back test the
# refusal of unfilled pins and their filling.
placeholder_pins() {
    local line
    while IFS= read -r line; do
        case "$line" in
            "PATCH_TAG=\"\${PATCH_TAG:-$release_tag}\"") line='PATCH_TAG="${PATCH_TAG:-TBD-m5-release-tag}"' ;;
            "PATCH_COMMIT=$release_commit") line='PATCH_COMMIT=TBD-m5-release-commit' ;;
        esac
        printf '%s\n' "$line"
    done < "$1" > "$2"
}
# Fill only the release pins in scratch copies; keep the override expressions intact.
fill_pins() {
    local line
    while IFS= read -r line; do
        line="${line//TBD-m5-release-tag/$test_tag}"
        line="${line//TBD-m5-release-commit/$test_commit}"
        printf '%s\n' "$line"
    done < "$1" > "$2"
}
check_output() {
    local expected
    expected="$(printf 'PATCH_REPO=%s\nPATCH_TAG=%s\nPATCH_COMMIT=%s\nPATCH_SETS=%s\nSERIES_TREE=%s\n' \
        "$2" "$3" "$4" "$patch_sets" "$expected_tree")"
    [ "$(cat "$1")" = "$expected" ] || fail "unexpected check output: $(cat "$1")"
}
for target in windows cross; do
    script="$HERE/$target/build.sh"
    bash -n "$script"
    env -u PATCH_REPO -u PATCH_TAG PATH="$check_path" PHASE=check bash "$script" > "$scratch/release.log" 2>&1 \
        || fail "$target: release check failed"
    check_output "$scratch/release.log" "$public_repo" "$release_tag" "$release_commit"
    no_calls
    ok "$target: pinned to $release_tag at $release_commit"
    placeholder="$scratch/$target-placeholder.sh"
    placeholder_pins "$script" "$placeholder"
    contains_line "$placeholder" 'PATCH_TAG="${PATCH_TAG:-TBD-m5-release-tag}"' \
        && contains_line "$placeholder" 'PATCH_COMMIT=TBD-m5-release-commit' \
        || fail "$target: the release pin lines to put the placeholders back are missing"
    phases=(check build)
    [ "$target" != windows ] || phases+=(full)
    for phase in "${phases[@]}"; do
        refuses env -u PATCH_REPO -u PATCH_TAG PATH="$check_path" PHASE="$phase" bash "$placeholder"
        expected_refusal=$'invalid PATCH_COMMIT: TBD-m5-release-commit\ninvalid PATCH_TAG: TBD-m5-release-tag\nThe pins are filled from the M5 release candidate.'
        [ "$(cat "$scratch/refusal.log")" = "$expected_refusal" ] \
            || fail "$target/$phase has unexpected refusal output: $(cat "$scratch/refusal.log")"
        no_calls
    done
    ok "$target: placeholders refused before external commands in every supported phase"
    copy="$scratch/$target.sh"
    fill_pins "$placeholder" "$copy"
    env -u PATCH_REPO -u PATCH_TAG PATH="$check_path" PHASE=check bash "$copy" > "$scratch/default.log" 2>&1 \
        || fail "$target: default check failed"
    check_output "$scratch/default.log" "$public_repo" "$test_tag" "$test_commit"
    no_calls
    env PATH="$check_path" PHASE=check PATCH_REPO="$scratch/test.bundle" PATCH_TAG=test-branch \
        bash "$copy" > "$scratch/override.log" 2>&1 || fail "$target: override check failed"
    check_output "$scratch/override.log" "$scratch/test.bundle" test-branch "$test_commit"
    no_calls
    ok "$target: check prints defaults and environment overrides without external commands"
done

# The annotated tag and branch deliberately name different commits.
"$system_git" init -q --initial-branch=test-branch "$scratch/repo"
printf 'tagged\n' > "$scratch/repo/content"
"$system_git" -C "$scratch/repo" add content
"$system_git" -C "$scratch/repo" -c user.name=Test -c user.email=test@example.invalid commit -q -m tagged
"$system_git" -C "$scratch/repo" -c user.name=Test -c user.email=test@example.invalid tag -a test-tag -m tagged
tag_commit="$("$system_git" -C "$scratch/repo" rev-parse HEAD)"
printf 'branch\n' > "$scratch/repo/content"
"$system_git" -C "$scratch/repo" add content
"$system_git" -C "$scratch/repo" -c user.name=Test -c user.email=test@example.invalid commit -q -m branch
branch_commit="$("$system_git" -C "$scratch/repo" rev-parse HEAD)"
"$system_git" -C "$scratch/repo" bundle create "$scratch/test.bundle" --all
for target in windows cross; do
    contains_line "$HERE/$target/build.sh" 'git clone -q --branch "$PATCH_TAG" --depth 1 "$PATCH_REPO" "$W/patches"' \
        || fail "$target: patch clone command changed"
    for ref in test-tag test-branch; do
        destination="$scratch/$target-$ref"
        "$system_git" clone -q --branch "$ref" --depth 1 "$scratch/test.bundle" "$destination"
        expected="$tag_commit"
        [ "$ref" != test-branch ] || expected="$branch_commit"
        [ "$("$system_git" -C "$destination" rev-parse HEAD)" = "$expected" ] \
            || fail "$target: bundle clone of $ref checked out the wrong commit"
    done
    ok "$target: unchanged clone flags accept a bundle tag and branch"
done
no_calls
ok "both build scripts pass bash -n"
