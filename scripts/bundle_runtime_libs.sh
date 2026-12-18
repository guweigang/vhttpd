#!/usr/bin/env bash
set -euo pipefail

bin_path="${1:-./vhttpd}"
runtime_dir="${2:-./runtime/libs}"
os_name="$(uname -s)"
tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/vhttpd-bundle.XXXXXX")"
seen_file="${tmp_root}/seen.txt"
mapping_file="${tmp_root}/mapping.txt"

cleanup() {
  rm -rf "$tmp_root"
}

trap cleanup EXIT

log() {
  printf '[bundle-runtime-libs] %s\n' "$*"
}

fail() {
  printf '[bundle-runtime-libs] error: %s\n' "$*" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "missing required command: $1"
}

should_bundle_dependency() {
  local path="$1"
  local base
  base="$(basename "$path")"
  if [ "$os_name" = Linux ]; then
    # Bundle the complete non-glibc dependency tree, including libpq/MySQL's
    # transitive dependencies. A target server must not need development packages.
    case "$base" in
      libc.so.*|libm.so.*|libdl.so.*|libpthread.so.*|librt.so.*|ld-linux*|libresolv.so.*|libutil.so.*)
        return 1 ;;
      *) return 0 ;;
    esac
  fi
  # Homebrew DB clients also depend on compression and Kerberos libraries.
  # Bundle every non-system dependency rather than a fixed library-name list.
  case "$path" in
    /usr/lib/*|/System/Library/*|/Library/Apple/System/Library/*)
      return 1 ;;
    /*) return 0 ;;
    *) return 1 ;;
  esac
}

mark_seen() {
  printf '%s\n' "$1" >> "$seen_file"
}

is_seen() {
  [ -f "$seen_file" ] && grep -Fqx "$1" "$seen_file"
}

record_mapping() {
  printf '%s\t%s\n' "$1" "$2" >> "$mapping_file"
}

lookup_staged_path() {
  [ -f "$mapping_file" ] || return 1
  awk -F '\t' -v key="$1" '$1 == key { print $2; exit }' "$mapping_file"
}

lookup_source_path() {
  awk -F '\t' -v key="$1" '$2 == key { print $1; exit }' "$mapping_file"
}

resolve_macos_dependency() {
  local dep="$1"
  local loader="$2"
  local path
  # Resolve relative load commands against the original files before relocation.
  case "$dep" in
    @loader_path/*)
      path="$(dirname "$loader")/${dep#@loader_path/}"
      ;;
    @executable_path/*)
      path="$(dirname "$bin_path")/${dep#@executable_path/}"
      ;;
    *)
      printf '%s\n' "$dep"
      return
      ;;
  esac
  [ -f "$path" ] || fail "missing dependency $path referenced by $loader"
  realpath "$path"
}

mapping_count() {
  [ -f "$mapping_file" ] || {
    printf '0\n'
    return 0
  }
  wc -l < "$mapping_file" | tr -d ' '
}

list_deps() {
  local target="$1"
  case "$os_name" in
    Darwin)
      otool -L "$target" | awk 'NR > 1 {print $1}'
      ;;
    Linux)
      ldd "$target" | awk '/=>/ && $3 ~ /^\// {print $3}'
      ;;
    *)
      fail "unsupported OS: ${os_name}"
      ;;
  esac
}

copy_dependency_tree() {
  local target="$1"
  local dep staged_path
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    if [ "$os_name" = Darwin ]; then
      dep="$(resolve_macos_dependency "$dep" "$target")"
    fi
    if ! should_bundle_dependency "$dep"; then
      continue
    fi
    [ -f "$dep" ] || continue
    if is_seen "$dep"; then
      continue
    fi
    mark_seen "$dep"
    mkdir -p "$runtime_dir"
    staged_path="$runtime_dir/$(basename "$dep")"
    if [ ! -f "$staged_path" ]; then
      cp "$dep" "$staged_path"
      log "bundled $(basename "$dep")"
    else
      log "reused $(basename "$dep")"
    fi
    record_mapping "$dep" "$staged_path"
    copy_dependency_tree "$dep"
  done < <(list_deps "$target")
}

rewrite_macos_binary() {
  local dep resolved staged_path
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    resolved="$(resolve_macos_dependency "$dep" "$bin_path")"
    staged_path="$(lookup_staged_path "$resolved" || true)"
    if [ -n "$staged_path" ]; then
      install_name_tool -change "$dep" "@loader_path/runtime/libs/$(basename "$staged_path")" "$bin_path"
    fi
  done < <(list_deps "$bin_path")
}

rewrite_macos_staged_lib() {
  local staged_lib="$1"
  local source_lib dep resolved dep_staged_path
  source_lib="$(lookup_source_path "$staged_lib")"
  [ -n "$source_lib" ] || return 0
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    resolved="$(resolve_macos_dependency "$dep" "$source_lib")"
    dep_staged_path="$(lookup_staged_path "$resolved" || true)"
    if [ -n "$dep_staged_path" ]; then
      install_name_tool -change "$dep" "@loader_path/$(basename "$dep_staged_path")" "$staged_lib"
    fi
  done < <(list_deps "$source_lib")
  install_name_tool -id "@loader_path/$(basename "$staged_lib")" "$staged_lib"
}

rewrite_linux_rpaths() {
  local staged_lib
  need_cmd patchelf
  patchelf --set-rpath '$ORIGIN/runtime/libs' "$bin_path"
  for staged_lib in "$runtime_dir"/*; do
    [ -f "$staged_lib" ] || continue
    patchelf --set-rpath '$ORIGIN' "$staged_lib"
  done
}

[ -f "$bin_path" ] || fail "binary not found: ${bin_path}"

case "$os_name" in
  Darwin)
    need_cmd otool
    need_cmd install_name_tool
    need_cmd codesign
    need_cmd realpath
    bin_path="$(realpath "$bin_path")"
    ;;
  Linux)
    need_cmd ldd
    need_cmd patchelf
    ;;
esac

mkdir -p "$runtime_dir"
copy_dependency_tree "$bin_path"

if [ "$(mapping_count)" -eq 0 ]; then
  log "no runtime libraries selected for bundling"
  exit 0
fi

case "$os_name" in
  Darwin)
    rewrite_macos_binary
    for staged_lib in "$runtime_dir"/*; do
      [ -f "$staged_lib" ] || continue
      rewrite_macos_staged_lib "$staged_lib"
    done
    # Relocation changes signed Mach-O load commands. Sign after all rewrites.
    for staged_lib in "$runtime_dir"/*; do
      [ -f "$staged_lib" ] || continue
      codesign --force --sign - "$staged_lib"
      codesign --verify --strict "$staged_lib"
    done
    codesign --force --sign - "$bin_path"
    codesign --verify --strict "$bin_path"
    ;;
  Linux)
    rewrite_linux_rpaths
    ;;
esac

log "done: $(find "$runtime_dir" -type f | wc -l | tr -d ' ') bundled libraries"
