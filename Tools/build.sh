#!/bin/bash
set -euo pipefail

fail() {
    printf 'AudioGuard: %s\n' "$*" >&2
    exit 1
}

umask 022
repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd -- "$repo_dir"

# Hash the checkout path so simultaneous work in other checkouts uses its own cache.
checkout_hash="$(printf '%s' "$repo_dir" | /usr/bin/shasum -a 256)"
checkout_hash="${checkout_hash%% *}"
scratch_dir="${AG_BUILD_DIR:-${TMPDIR:-/tmp}/AudioGuard-$UID-${checkout_hash:0:16}}"
mkdir -p -- "$scratch_dir"
scratch_dir="$(cd -- "$scratch_dir" && pwd -P)"
case "$scratch_dir/" in
    "$repo_dir/"*) fail "AG_BUILD_DIR must be outside the checkout." ;;
esac

swift build -c release --scratch-path "$scratch_dir"
bin_dir="$(swift build -c release --scratch-path "$scratch_dir" --show-bin-path)"

dist_dir="$repo_dir/dist"
[[ ! -L "$dist_dir" ]] || fail "dist must not be a symbolic link."
mkdir -p -- "$dist_dir"
app_path="$scratch_dir/AudioGuard.app"
lock_dir="$dist_dir/.build-lock"
mkdir -- "$lock_dir" || fail "Could not acquire the bundle output lock at $lock_dir."

stage_dir=
cleanup() {
    if [[ -n "$stage_dir" ]]; then
        if [[ -d "$stage_dir/previous.app" ]]; then
            printf 'AudioGuard: previous bundle preserved at %s\n' "$stage_dir/previous.app" >&2
        else
            rm -rf -- "$stage_dir"
        fi
    fi
    rmdir -- "$lock_dir"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Package outside a synced checkout. Finder metadata on newly created .app
# directories can otherwise invalidate the resource seal before signing.
stage_dir="$(mktemp -d "$scratch_dir/.bundle.XXXXXXXX")"
staged_app="$stage_dir/AudioGuard.app"
contents="$staged_app/Contents"
mkdir -p -- "$contents/MacOS"

for executable in AudioGuard GuardService GuardProbe GuardInstaller; do
    /usr/bin/install -m 755 "$bin_dir/$executable" "$contents/MacOS/$executable"
    # Remove the compiler's local source and build paths before re-signing.
    /usr/bin/strip -S "$contents/MacOS/$executable"
    if LC_ALL=C /usr/bin/grep -aFq '/Users/' "$contents/MacOS/$executable"; then
        fail "A local source path remains in $executable."
    else
        [[ $? -eq 1 ]] || fail "Could not check paths in $executable."
    fi
done
/usr/bin/install -m 644 Resources/Info.plist "$contents/Info.plist"

/usr/bin/xattr -dr com.apple.FinderInfo "$staged_app"
/usr/bin/xattr -dr com.apple.ResourceFork "$staged_app"
identity="${CODE_SIGN_IDENTITY:--}"
/usr/bin/codesign --force --sign "$identity" --options runtime \
    --identifier app.cola16.AudioGuard.recovery "$contents/MacOS/GuardService"
/usr/bin/codesign --force --sign "$identity" --options runtime \
    --identifier app.cola16.AudioGuard.probe "$contents/MacOS/GuardProbe"
/usr/bin/codesign --force --sign "$identity" --options runtime \
    --identifier app.cola16.AudioGuard.installer "$contents/MacOS/GuardInstaller"
# Seal the exact set of signed components. An app update can change these
# without changing or authorizing the installed recovery service.
for helper in GuardService GuardProbe GuardInstaller; do
    digest="$(/usr/bin/shasum -a 256 "$contents/MacOS/$helper")"
    /usr/bin/plutil -insert "${helper}SHA256" -string "${digest%% *}" "$contents/Info.plist"
    /usr/bin/codesign --verify --strict "$contents/MacOS/$helper"
done
/usr/bin/codesign --force --sign "$identity" --options runtime "$staged_app"
/usr/bin/codesign --verify --deep --strict "$staged_app"

/usr/bin/ditto -c -k --keepParent --norsrc "$staged_app" "$stage_dir/AudioGuard.zip"
/usr/bin/ditto -x -k "$stage_dir/AudioGuard.zip" "$stage_dir/check"
/usr/bin/codesign --verify --deep --strict "$stage_dir/check/AudioGuard.app"
[[ ! -d "$dist_dir/AudioGuard.zip" && ! -L "$dist_dir/AudioGuard.zip" ]] || fail "Unsafe archive destination."
mv -- "$stage_dir/AudioGuard.zip" "$dist_dir/AudioGuard.zip"
# Replace an earlier bundle only after the new one has passed signature verification.
if [[ -e "$app_path" || -L "$app_path" ]]; then
    [[ -d "$app_path" && ! -L "$app_path" && ! -L "$app_path/Contents" ]] ||
        fail "Refusing to replace an unexpected item at $app_path."
    previous_id="$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$app_path/Contents/Info.plist")"
    [[ "$previous_id" == app.cola16.AudioGuard ]] ||
        fail "Refusing to replace a bundle with identifier $previous_id."
    mv -- "$app_path" "$stage_dir/previous.app"
fi
if ! mv -- "$staged_app" "$app_path"; then
    if [[ -d "$stage_dir/previous.app" ]]; then
        mv -- "$stage_dir/previous.app" "$app_path"
    fi
    fail "Could not publish the verified bundle."
fi
if [[ -d "$stage_dir/previous.app" ]]; then
    rm -rf -- "$stage_dir/previous.app"
fi
/usr/bin/codesign --verify --deep --strict "$app_path"
printf '%s\n' "$app_path" "$dist_dir/AudioGuard.zip"
