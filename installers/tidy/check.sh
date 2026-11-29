#!/usr/bin/env bash
# Copyright 2026 Toluwalase Mebaanne
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Toluwalase Mebaanne
# SPDX-License-Identifier: Apache-2.0
# m0t tidy check (macOS, Linux). It only lists; it never moves or deletes anything.
# Run it from anywhere inside the project. Output: one "<reason><TAB><path>" line per finding.
set -u
root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
cd "$root" || exit 1
tmp="_to_be_deleted"
if [ -f docs/LAYOUT.md ]; then
  t="$(sed -n 's/.*[Tt]emporary folder[^`]*`\([^`]*\)`.*/\1/p' docs/LAYOUT.md | head -n 1)"
  t="${t%/}"; [ -n "$t" ] && tmp="$t"
fi
litter='(\.(log|tmp|temp|bak|old|orig|rej|swp|swo)|~|(^|/)\.DS_Store|(^|/)Thumbs\.db|(^|/)desktop\.ini)$|(^|/)(scratch|tmp_|temp_|old_|copy of |copy_of_)[^/]*$|[._-](copy|old|backup)(\.[^/]*)?$'
skip() { case "$1" in "$tmp"|"$tmp"/*|docs/.local|docs/.local/*|.git/*) return 0 ;; esac; return 1; }
is_litter() { printf '%s\n' "$1" | grep -Eiq "$litter"; }
{
  if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git ls-files --others --exclude-standard | while IFS= read -r f; do
      skip "$f" && continue
      if is_litter "$f"; then printf 'untracked, looks temporary\t%s\n' "$f"; else printf 'untracked\t%s\n' "$f"; fi
    done
    git ls-files --others --ignored --exclude-standard --directory | while IFS= read -r f; do
      skip "$f" && continue
      is_litter "$f" && printf 'ignored, looks temporary\t%s\n' "$f"
    done
    git ls-files | while IFS= read -r f; do
      skip "$f" && continue
      is_litter "$f" && printf 'committed, looks temporary\t%s\n' "$f"
    done
  else
    find . \( -name .git -o -name node_modules \) -prune -o -type f -print | sed 's|^\./||' | while IFS= read -r f; do
      skip "$f" && continue
      is_litter "$f" && printf 'looks temporary\t%s\n' "$f"
    done
  fi
  find . \( -name .git -o -name node_modules \) -prune -o -type d -empty -print | sed 's|^\./||' | while IFS= read -r d; do
    [ "$d" = "." ] && continue
    skip "$d" && continue
    printf 'empty folder\t%s\n' "$d"
  done
} | sort -u
