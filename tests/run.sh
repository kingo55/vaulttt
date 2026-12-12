#!/usr/bin/env bash
# Headless end-to-end tests: drives ttt with --plugin/--exec against a copy of
# tests/fixtures/vault and asserts on screenshots and the state dump.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
plugin=$(dirname "$here")/init.lua
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -r "$here/fixtures/vault" "$work/vault"
cp -r "$here/fixtures/foam" "$work/foam"
export TTT_CONFIG_DIR="$work/config"

failures=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; failures=$((failures + 1)); }

# run DIR FILE SCRIPT: open FILE from DIR, wait for indexing, then run SCRIPT.
run() {
  (cd "$1" && timeout 30 ttt --size 160x40 --plugin "$plugin" . "$2" \
    --exec "wait 300; $3; quit")
}

expect_screen() { # NAME FILE TEXT
  if grep -qF -- "$3" "$2"; then pass "$1"; else fail "$1: '$3' not on screen"; cat "$2"; fi
}

reject_screen() { # NAME FILE TEXT
  if grep -qF -- "$3" "$2"; then fail "$1: '$3' on screen"; cat "$2"; else pass "$1"; fi
}

repeat_key() { # KEY COUNT: "key KEY; " COUNT times, for --exec scripts
  local i
  for ((i = 0; i < $2; i++)); do printf 'key %s; ' "$1"; done
}

expect_json() { # NAME FILE JQ_FILTER EXPECTED
  local got
  got=$(jq -r "$3" "$2")
  if [[ "$got" == "$4" ]]; then pass "$1"; else fail "$1: $3 = '$got', want '$4'"; fi
}

v="$work/vault"
shot="$work/screen.txt"
dump="$work/state.json"

# Backlinks, unresolved links, code fences, attachments, duplicate names.
run "$v" Beta.md "wait-for \"6 notes\"; key ctrl+k v; wait 200; screenshot $shot"
expect_screen "backlink from Home" "$shot" "Home L2"
expect_screen "[[Beta]] in Projects/ resolves to the shorter path" "$shot" "Projects/Alpha L2"
reject_screen "Archive/Beta does not link to Beta" "$shot" "Archive/Beta L"
expect_screen "unresolved link counted across notes" "$shot" "Missing Note 2"
reject_screen "links in code fences are ignored" "$shot" "Ignored In Code"
reject_screen "attachment embeds resolve" "$shot" "diagram.png 1"
expect_screen "inline Markdown link" "$shot" "Links L2"
expect_screen "full reference link" "$shot" "Links L4"
reject_screen "code spans and URLs are not links" "$shot" "Links L5"
expect_screen "unresolved Markdown link, percent-decoded" "$shot" "Gone Away.md 1"

run "$v" Home.md "wait-for \"6 notes\"; key ctrl+k v; wait 200; screenshot $shot"
expect_screen "Markdown link without .md" "$shot" "Links L2"
expect_screen "collapsed reference to an angle-bracket definition" "$shot" "Links L4"
reject_screen "reference definitions are not links" "$shot" "Links L9"

run "$v" "Projects/Road Map.md" "wait-for \"6 notes\"; key ctrl+k v; wait 200; screenshot $shot"
expect_screen "percent-encoded path resolves" "$shot" "Links L3"

# Follow Markdown links.
run "$v" Links.md "wait-for \"6 notes\"; key down; $(repeat_key right 9) key ctrl+k g; wait 200; debug $dump"
expect_json "follow inline link opens the note" "$dump" '.tabs[.active_tab].path' "$v/Beta.md"
expect_json "follow inline link jumps to the heading" "$dump" '.cursor.line' "2"
run "$v" Links.md "wait-for \"6 notes\"; $(repeat_key down 2) $(repeat_key right 9) key ctrl+k g; wait 200; debug $dump"
expect_json "follow encoded link to an encoded heading" "$dump" '.tabs[.active_tab].path' "$v/Projects/Road Map.md"
expect_json "encoded heading fragment finds the heading" "$dump" '.cursor.line' "2"
run "$v" Links.md "wait-for \"6 notes\"; $(repeat_key down 3) $(repeat_key right 13) key ctrl+k g; wait 200; debug $dump"
expect_json "follow reference link" "$dump" '.tabs[.active_tab].path' "$v/Beta.md"

# Follow [[Beta#Plan]]: opens Beta.md on the heading (dump lines are 0-based).
run "$v" Home.md "wait-for \"6 notes\"; key down; key end; key left; key left; key ctrl+k g; wait 200; debug $dump"
expect_json "follow heading link opens the note" "$dump" '.tabs[.active_tab].path' "$v/Beta.md"
expect_json "follow heading link jumps to the heading" "$dump" '.cursor.line' "2"

# Follow [[Projects/Alpha|Alpha project]] from inside its brackets.
run "$v" Home.md "wait-for \"6 notes\"; key down; key right; key right; key right; key right; key right; key ctrl+k g; wait 200; debug $dump"
expect_json "follow path link with alias" "$dump" '.tabs[.active_tab].path' "$v/Projects/Alpha.md"

# Follow an unresolved link: warns, stays on the note.
run "$v" Home.md "wait-for \"6 notes\"; key down; key down; key end; key left; key left; key ctrl+k g; wait 200; screenshot $shot"
expect_screen "unresolved follow warns" "$shot" "no note named Missing Note"

# Saving a note reindexes it.
run "$v" Beta.md "wait-for \"6 notes\"; type \"[[Brand New]] \"; key ctrl+s; key ctrl+k v; wait-for \"Brand New 1\"; screenshot $shot"
expect_screen "save picks up new links" "$shot" "Brand New 1"

# Foam workspace recognised by `foam.*` keys in .vscode/settings.json.
f="$work/foam"
run "$f" inbox.md "wait-for \"5 notes\"; key ctrl+k v; wait 200; screenshot $shot"
expect_screen "Foam workspace detected from .vscode/settings.json" "$shot" "Foam · 5 notes"
expect_screen "relative [[../../inbox]] link" "$shot" "chores/home/todo L2"
expect_screen "backlink in Foam workspace" "$shot" "projects/index L2"
reject_screen "Foam default excludes skip node_modules" "$shot" "node_modules"
expect_screen "root-path Markdown link" "$shot" "notes/links L3"
expect_screen "only the relative [todo](todo.md) is unresolved" "$shot" "Unresolved links 1"
expect_screen "Foam Markdown links are paths, not identifiers" "$shot" "todo.md 1"

run "$f" work/todo.md "wait-for \"5 notes\"; key ctrl+k v; wait 200; screenshot $shot"
if [[ $(grep -cF "inbox L2" "$shot") == 1 ]]; then pass "two links on one line list once"; else fail "two links on one line list once"; cat "$shot"; fi
expect_screen "block link counts as a backlink" "$shot" "inbox L4"
expect_screen "relative Markdown link" "$shot" "notes/links L2"

run "$f" chores/home/todo.md "wait-for \"5 notes\"; key ctrl+k v; wait 200; screenshot $shot"
expect_screen "ambiguous [[todo]] resolves alphabetically in Foam, not by path length" "$shot" "inbox L3"
reject_screen "Foam's generated definitions add no backlinks" "$shot" "inbox L7"
expect_screen "relative Markdown link without .md" "$shot" "notes/links L3"

run "$f" projects/index.md "wait-for \"5 notes\"; key ctrl+k v; wait 200; screenshot $shot"
expect_screen "Markdown link to a folder opens its index.md" "$shot" "notes/links L2"

# Follow [today](../work/todo.md#today): Foam fragments are heading slugs.
run "$f" notes/links.md "wait-for \"5 notes\"; key down; $(repeat_key right 12) key ctrl+k g; wait 200; debug $dump"
expect_json "follow relative Markdown link" "$dump" '.tabs[.active_tab].path' "$f/work/todo.md"
expect_json "slug fragment finds the heading" "$dump" '.cursor.line' "2"

# Follow [[projects]]: Foam opens the folder's index.md.
run "$f" inbox.md "wait-for \"5 notes\"; key down; key right; key right; key right; key right; key right; key right; key right; key ctrl+k g; wait 200; debug $dump"
expect_json "folder link opens index.md" "$dump" '.tabs[.active_tab].path' "$f/projects/index.md"

# Follow [[work/todo#^call-bob]]: the anchor sits alone under a list.
run "$f" inbox.md "wait-for \"5 notes\"; key down; key down; key down; key end; key left; key left; key left; key ctrl+k g; wait 200; debug $dump"
expect_json "block link opens the note" "$dump" '.tabs[.active_tab].path' "$f/work/todo.md"
expect_json "block link jumps to an own-line anchor" "$dump" '.cursor.line' "4"

# Other root markers.
mkdir -p "$work/dotfoam/.foam" "$work/oxide"
printf '# Note\n' > "$work/dotfoam/note.md"
printf '# Note\n' > "$work/oxide/note.md"
: > "$work/oxide/.moxide.toml"
run "$work/dotfoam" note.md "wait-for \"1 notes\"; screenshot $shot"
expect_screen ".foam folder marks a Foam workspace" "$shot" "Foam dotfoam · 1 notes"
run "$work/oxide" note.md "wait-for \"1 notes\"; screenshot $shot"
expect_screen ".moxide.toml marks a vault" "$shot" "Markdown oxide · 1 notes"

# A file outside any vault leaves the panel empty.
printf '# Loose\n' > "$work/loose.md"
run "$work" loose.md "key ctrl+k v; wait 200; screenshot $shot"
expect_screen "no vault without a root marker" "$shot" "No vault open."

if ((failures)); then
  printf '%d failed\n' "$failures"
  exit 1
fi
printf 'all passed\n'
