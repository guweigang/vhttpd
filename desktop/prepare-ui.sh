#!/usr/bin/env bash
set -euo pipefail
# Apply reviewed compiler/input workarounds only to a build-local copy.
# The pinned upstream checkout stays clean; an upstream update must recheck it.
root="$(cd "$(dirname "$0")/.." && pwd)"
source_dir="$root/.deps/ui"
revision="$(tr -d '[:space:]' < "$root/desktop/ui.commit")"
: "${1:?Usage: prepare-ui.sh NEW_MODULE_DIRECTORY/ui}"
destination="$1"
if [[ ! -d "$source_dir/.git" ]]; then
  mkdir -p "$root/.deps"
  git clone https://github.com/vlang/ui.git "$source_dir" >&2
  git -C "$source_dir" checkout --detach "$revision" >&2
fi
if [[ "$(git -C "$source_dir" rev-parse HEAD)" != "$revision" ||
      -n "$(git -C "$source_dir" status --porcelain --untracked-files=no)" ]]; then
  echo 'ui must be a clean checkout matching desktop/ui.commit.' >&2
  exit 1
fi
if [[ -e "$destination" ]]; then
  echo 'ui staging destination must not already exist.' >&2
  exit 1
fi
mkdir -p "$(dirname "$destination")"
git clone --quiet --shared --no-checkout --config core.autocrlf=false "$source_dir" "$destination"
git -C "$destination" checkout --quiet --detach "$revision"
# Workbench uses the default ownership mode. The pinned V compiler predates
# the value_semantics manifest field, so omit it from the build-local module.
for patch_file in "$root/desktop/patches/ui-v-module-compat.patch" \
                  "$root/desktop/patches/ui-linux-workbench-input.patch" \
                  "$root/desktop/patches/ui-windows-workbench-rendering.patch" \
                  "$root/desktop/patches/ui-windows-focus-borders.patch" \
                  "$root/desktop/patches/ui-workbench-menu-edit.patch" \
                  "$root/desktop/patches/ui-tray-primary-action.patch" \
                  "$root/desktop/patches/ui-macos-dropdown-refresh.patch" \
                  "$root/desktop/patches/ui-macos-explicit-line-breaks.patch" \
                  "$root/desktop/patches/ui-macos-input-focus-ring.patch" \
                  "$root/desktop/patches/ui-windows-edit-line-endings.patch"; do
  git -C "$destination" apply --check "$patch_file"
  git -C "$destination" apply "$patch_file"
done
python3 "$root/desktop/prepare_fontstash.py" "$(dirname "$destination")/fontstash" >/dev/null
printf '%s\n' "$destination"
