#!/usr/bin/env bash
set -euo pipefail

script_path=${BASH_SOURCE[0]}
script_dir=$(cd -- "$(dirname -- "$script_path")" && pwd -P)
repo_root=$(cd -- "$script_dir/.." && pwd -P)
module_dir="$repo_root/src"
manifest="$module_dir/modules.list"
artifact="$repo_root/xray_2go.sh"
mode=build

if [[ $# == 1 && $1 == --check ]]; then
    mode=check
elif [[ $# == 1 && ( $1 == --help || $1 == -h ) ]]; then
    printf 'Usage: bash tools/build-single-file.sh [--check]\n'
    exit 0
elif [[ $# != 0 ]]; then
    printf 'Usage: bash tools/build-single-file.sh [--check]\n' >&2
    exit 2
fi

[[ -d "$module_dir" && ! -L "$module_dir" ]] || {
    printf 'Source directory is missing or unsafe: %s\n' "$module_dir" >&2
    exit 1
}
[[ -f "$manifest" && ! -L "$manifest" ]] || {
    printf 'Source manifest is missing or unsafe: %s\n' "$manifest" >&2
    exit 1
}
if [[ -e "$artifact" || -L "$artifact" ]]; then
    [[ -f "$artifact" && ! -L "$artifact" ]] || {
        printf 'Build destination is not a regular file: %s\n' "$artifact" >&2
        exit 1
    }
fi

if [[ "$mode" == check ]]; then
    tmp=$(mktemp "/tmp/xray2go-build.XXXXXX")
else
    tmp=$(mktemp "$repo_root/.xray_2go.sh.XXXXXX")
fi
trap 'rm -f -- "$tmp"' EXIT
seen='|'
count=0

while IFS= read -r relative || [[ -n "$relative" ]]; do
    case "$relative" in
        ''|\#*) continue ;;
    esac
    [[ "$relative" =~ ^src/[A-Za-z0-9_.-]+[.]sh$ ]] || {
        printf 'Invalid source path in manifest: %s\n' "$relative" >&2
        exit 1
    }
    module="$repo_root/$relative"
    [[ -f "$module" && ! -L "$module" && -s "$module" ]] || {
        printf 'Source module is missing or unsafe: %s\n' "$relative" >&2
        exit 1
    }
    case "$seen" in
        *"|$relative|"*)
            printf 'Duplicate source module in manifest: %s\n' "$relative" >&2
            exit 1
            ;;
    esac
    [[ -z "$(tail -c 1 "$module")" ]] || {
        printf 'Source module must end with a newline: %s\n' "$relative" >&2
        exit 1
    }
    seen="$seen$relative|"
    cat -- "$module" >> "$tmp"
    count=$((count + 1))
done < "$manifest"

[[ $count -gt 0 ]] || {
    printf 'Source manifest is empty: %s\n' "$manifest" >&2
    exit 1
}
shopt -s dotglob nullglob
for module in "$module_dir"/*.sh; do
    [[ -e "$module" ]] || continue
    relative="src/$(basename -- "$module")"
    case "$seen" in
        *"|$relative|"*) ;;
        *)
            printf 'Source module is not listed: %s\n' "$relative" >&2
            exit 1
            ;;
    esac
done

chmod 0644 "$tmp"
if [[ "$mode" == check ]]; then
    if [[ -f "$artifact" ]] && cmp -s -- "$tmp" "$artifact"; then
        printf 'xray_2go.sh matches the ordered source modules\n'
        exit 0
    fi
    printf 'xray_2go.sh is out of date; run bash tools/build-single-file.sh\n' >&2
    exit 1
fi

if [[ -f "$artifact" ]] && cmp -s -- "$tmp" "$artifact"; then
    printf 'xray_2go.sh is up to date\n'
    exit 0
fi
mv -f -- "$tmp" "$artifact"
printf 'Built %s from %s modules\n' "$artifact" "$count"
