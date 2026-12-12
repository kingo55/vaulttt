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
# screen_pos counts columns in characters, which needs a UTF-8 locale.
export LC_ALL=C.UTF-8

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

expect_file() { # NAME PATH CONTENT: PATH exists and holds CONTENT (trailing newlines ignored)
  if [[ -f "$2" && "$(cat "$2")" == "$3" ]]; then
    pass "$1"
  else
    fail "$1: $2"
    [[ -f "$2" ]] && diff <(printf '%s\n' "$3") "$2" || true
  fi
}

# select_line LINE COUNT: --exec keys selecting COUNT characters from the
# start of LINE.
select_line() {
  printf '%s key home; %s' "$(repeat_key down $(($1 - 1)))" "$(repeat_key shift+right "$2")"
}

screen_pos() { # FILE TEXT: "COLUMN ROW" (0-based) where TEXT starts on a screenshot
  local row=0 line prefix
  while IFS= read -r line; do
    if [[ $line == *"$2"* ]]; then
      prefix=${line%%"$2"*}
      echo "${#prefix} $row"
      return
    fi
    row=$((row + 1))
  done < "$1"
  echo "screen_pos: '$2' not on screen" >&2
  return 1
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

# Follow a link to a missing attachment: warns, creates nothing.
run "$v" Links.md "wait-for \"6 notes\"; $(repeat_key down 5) key end; key left; key left; key ctrl+k g; wait 200; screenshot $shot"
expect_screen "missing attachment warns" "$shot" "no file named missing.png"
if [[ -e "$v/missing.png" || -e "$v/missing.png.md" ]]; then fail "missing attachment creates no file"; else pass "missing attachment creates no file"; fi

# Following an unresolved link creates the note where the link will find it.
c="$work/create"
cp -r "$here/fixtures/vault" "$c"
mkdir -p "$c/.trash"
printf 'keep me\n' > "$c/.trash/Old.md"
printf '# Ideas\n[[Fresh Idea]]\n[[Notes/Deep Idea]]\n[[/.trash/Old]]\n[[Second Idea]]\n[[Third Idea]]\n' > "$c/Projects/Ideas.md"
# follow_line LINE: --exec keys that follow the link at the start of LINE.
follow_line() { printf '%s key right; key right; key ctrl+k g;' "$(repeat_key down $(($1 - 1)))"; }

run "$c" Projects/Ideas.md "wait-for \"7 notes\"; $(follow_line 5) wait-for \"created Second Idea.md\"; debug $dump"
expect_json "new note opens" "$dump" '.tabs[.active_tab].path' "$c/Second Idea.md"
expect_file "Obsidian's default location is the vault root; notes start empty" "$c/Second Idea.md" ""

printf '{"newFileLocation": "folder", "newFileFolderPath": "Inbox/"}\n' > "$c/.obsidian/app.json"
run "$c" Projects/Ideas.md "wait-for \"8 notes\"; $(follow_line 2) wait-for \"created Inbox/Fresh Idea.md\"; key ctrl+k v; wait 200; screenshot $shot"
expect_file "newFileLocation folder" "$c/Inbox/Fresh Idea.md" ""
reject_screen "created note is no longer unresolved" "$shot" "Fresh Idea 1"
run "$c" Projects/Ideas.md "wait-for \"9 notes\"; $(follow_line 3) wait-for \"created Notes/Deep Idea.md\"; debug $dump"
expect_file "[[Folder/Name]] is created from the vault root" "$c/Notes/Deep Idea.md" ""
run "$c" Projects/Ideas.md "wait-for \"10 notes\"; $(follow_line 4) wait 200; debug $dump"
expect_json "an existing unindexed file opens" "$dump" '.tabs[.active_tab].path' "$c/.trash/Old.md"
expect_file "an existing unindexed file is not overwritten" "$c/.trash/Old.md" "keep me"

printf '{"newFileLocation": "current"}\n' > "$c/.obsidian/app.json"
run "$c" Projects/Ideas.md "wait-for \"10 notes\"; $(follow_line 6) wait-for \"created Projects/Third Idea.md\"; debug $dump"
expect_file "newFileLocation current" "$c/Projects/Third Idea.md" ""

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

# Foam creates placeholders with its default template's heading; Markdown
# links get their note beside the linking note.
fc="$work/foam-create"
cp -r "$here/fixtures/foam" "$fc"
printf '# New\n[[Fresh Idea]]\n' > "$fc/notes/new.md"
run "$fc" notes/links.md "wait-for \"6 notes\"; $(repeat_key down 3) key end; key left; key left; key ctrl+k g; wait-for \"created notes/todo.md\"; key ctrl+k v; wait 200; screenshot $shot"
expect_file "Foam Markdown link creates its note beside the linking note" "$fc/notes/todo.md" "# todo"
reject_screen "created Markdown target is no longer unresolved" "$shot" "todo.md 1"
run "$fc" notes/new.md "wait-for \"7 notes\"; $(follow_line 2) wait-for \"created Fresh Idea.md\"; debug $dump"
expect_file "Foam wikilink creates its note at the root" "$fc/Fresh Idea.md" "# Fresh Idea"
expect_json "Foam new note opens" "$dump" '.tabs[.active_tab].path' "$fc/Fresh Idea.md"

# Foam's new-note.md template: variables, snippet syntax, `filepath`, and
# links retargeted at notes the template moved.
ft="$work/foam-template"
cp -r "$here/fixtures/foam" "$ft"
mkdir -p "$ft/.foam/templates"
printf '# New\n[[Fresh Idea|the idea]] then [x](Other%%20Thing.md)\n[[Plain One]]\n[[Mixed One]]\n' > "$ft/notes/new.md"
cat > "$ft/.foam/templates/new-note.md" <<'EOF'
---
foam_template:
  name: Inbox note
  filepath: 'inbox/${FOAM_SLUG}.md'
---
# ${FOAM_TITLE}

Created ${FOAM_DATE_YEAR}-${FOAM_DATE_MONTH}-${FOAM_DATE_DATE} (${FOAM_DATE_FORMAT:YYYY-MM-DD}) as $TM_FILENAME_BASE in $WORKSPACE_NAME.
Safe: $FOAM_TITLE_SAFE. Mood: ${1:great}. Pick: ${2|one,two|}. Unknown: $NOT_A_VAR, ${ALSO_UNKNOWN:fallback}. Price: \$5$0
Week: ${FOAM_DATE_WEEK_YEAR}-W${FOAM_DATE_WEEK}-${FOAM_DATE_DAY_ISO} $CURRENT_TIMEZONE_OFFSET ${FOAM_DATE_FORMAT:dddd MMMM ZZ [at] YY}
EOF
today=$(date +%Y-%m-%d)
week=$(LC_ALL=C date '+%G-W%V-%u %:z %A %B %z at %y')
run "$ft" notes/new.md "wait-for \"6 notes\"; $(follow_line 2) wait-for \"created inbox/fresh-idea.md\"; exec \"Save All\"; wait 200; debug $dump"
expect_file "template variables, snippet syntax and filepath" "$ft/inbox/fresh-idea.md" "# Fresh Idea

Created $today ($today) as fresh-idea in foam-template.
Safe: Fresh Idea. Mood: great. Pick: one. Unknown: NOT_A_VAR, fallback. Price: \$5
Week: $week"
expect_json "note from the template opens" "$dump" '.tabs[.active_tab].path' "$ft/inbox/fresh-idea.md"
expect_file "wikilink retargeted at the template's note, alias kept" "$ft/notes/new.md" "# New
[[fresh-idea|the idea]] then [x](Other%20Thing.md)
[[Plain One]]
[[Mixed One]]"

run "$ft" notes/new.md "wait-for \"7 notes\"; key down; key end; key left; key left; key ctrl+k g; wait-for \"created inbox/other-thing.md\"; exec \"Save All\"; wait 200"
expect_file "Markdown link retargeted with a relative path" "$ft/notes/new.md" "# New
[[fresh-idea|the idea]] then [x](../inbox/other-thing.md)
[[Plain One]]
[[Mixed One]]"

# Without `filepath` the note goes where the link points; new-note.js is not run.
printf 'Plain ${FOAM_TITLE}\n' > "$ft/.foam/templates/new-note.md"
: > "$ft/.foam/templates/new-note.js"
run "$ft" notes/new.md "wait-for \"8 notes\"; $(follow_line 3) wait-for \"new-note.js templates are not supported\"; debug $dump"
expect_file "template without filepath uses the link's path" "$ft/Plain One.md" "Plain Plain One"
expect_json "a link that resolves is left as it is" "$dump" '[.tabs[] | select(.path | endswith("notes/new.md")) | .modified][0]' "false"
rm "$ft/.foam/templates/new-note.js"

cat > "$ft/.foam/templates/new-note.md" <<'EOF'
---
type: idea
foam_template:
  filepath: "ideas/$FOAM_TITLE.md"
tags: [new]
---
Body
EOF
run "$ft" notes/new.md "wait-for \"9 notes\"; $(follow_line 4) wait-for \"created ideas/Mixed One.md\""
expect_file "other frontmatter keys stay, foam_template goes" "$ft/ideas/Mixed One.md" "---
type: idea
tags: [new]
---
Body"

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

# Right-click menu: Follow Link on links only.
run "$v" Home.md "wait-for \"6 notes\"; screenshot $shot"
read -r col row < <(screen_pos "$shot" "[[Beta#Plan]]")
read -r plain_col plain_row < <(screen_pos "$shot" "Also [[")
run "$v" Home.md "wait-for \"6 notes\"; rclick $((col + 3)) $row; wait 100; screenshot $shot; key up; key enter; wait 200; debug $dump"
expect_screen "right-click on a link offers Follow Link" "$shot" "Follow Link"
expect_json "Follow Link from the menu opens the note" "$dump" '.tabs[.active_tab].path' "$v/Beta.md"
expect_json "Follow Link from the menu jumps to the heading" "$dump" '.cursor.line' "2"
run "$v" Home.md "wait-for \"6 notes\"; rclick $((plain_col + 1)) $plain_row; wait 100; screenshot $shot"
reject_screen "right-click outside a link has no Follow Link" "$shot" "Follow Link"

# Daily notes, Obsidian: today's note at the root by default, empty; the
# Daily notes settings pick folder, name format and template.
d="$work/daily"
cp -r "$here/fixtures/vault" "$d"
today=$(date +%Y-%m-%d)
run "$d" Home.md "wait-for \"6 notes\"; key ctrl+k d; wait-for \"created $today.md\"; debug $dump"
expect_file "Obsidian daily note defaults to an empty YYYY-MM-DD note at the root" "$d/$today.md" ""
expect_json "today's daily note opens" "$dump" '.tabs[.active_tab].path' "$d/$today.md"
printf 'keep me\n' > "$d/$today.md"
run "$d" Home.md "wait-for \"7 notes\"; key ctrl+k d; wait 200; debug $dump"
expect_json "an existing daily note opens" "$dump" '.tabs[.active_tab].path' "$d/$today.md"
expect_file "an existing daily note is not overwritten" "$d/$today.md" "keep me"

mkdir -p "$d/Templates"
printf '{"folder": "Daily/", "format": "YYYY/MM/YYYY-MM-DD", "template": "Templates/Daily"}\n' > "$d/.obsidian/daily-notes.json"
printf '{{date:dddd D MMMM YYYY}} | {{date+1w:YYYY-MM-DD}} | {{tomorrow}} | {{unknown}}\n' > "$d/Templates/Daily.md"
tomorrow_path="Daily/$(date -d tomorrow +%Y/%m/%Y-%m-%d).md"
run "$d" Home.md "wait-for \"8 notes\"; exec \"Open Tomorrow's Daily Note\"; wait-for \"created $tomorrow_path\""
expect_file "Obsidian daily note settings and template variables" "$d/$tomorrow_path" \
  "$(LC_ALL=C date -d tomorrow '+%A %-d %B %Y') | $(date -d '+8 days' +%F) | $(date -d '+2 days' +%Y/%m/%Y-%m-%d) | {{unknown}}"

# Daily notes, Foam: journal/YYYY-MM-DD.md with a date heading by default;
# daily-note.md sets path and content, and links the previous daily note.
fd="$work/foam-daily"
cp -r "$here/fixtures/foam" "$fd"
run "$fd" inbox.md "wait-for \"5 notes\"; key ctrl+k d; wait-for \"created journal/$today.md\""
expect_file "Foam daily note defaults to journal/YYYY-MM-DD.md" "$fd/journal/$today.md" "# $today"

mkdir -p "$fd/.foam/templates"
cat > "$fd/.foam/templates/daily-note.md" <<'EOF'
---
foam_template:
  filepath: '/journal/${FOAM_DATE_YEAR}/${FOAM_DATE_MONTH}-${FOAM_DATE_DATE}.md'
---
# ${FOAM_TITLE} ${FOAM_DATE_DAY_NAME}

Previously: [[${FOAM_PREVIOUS_DAILY_NOTE:nothing yet}]] in ${FOAM_CURRENT_DIR:no folder}
EOF
yesterday_path="journal/$(date -d yesterday +%Y/%m-%d).md"
run "$fd" inbox.md "wait-for \"6 notes\"; exec \"Open Yesterday's Daily Note\"; wait-for \"created $yesterday_path\""
expect_file "Foam daily template; no earlier daily note" "$fd/$yesterday_path" \
  "# $(date -d yesterday +%F) $(LC_ALL=C date -d yesterday +%A)

Previously: [[nothing yet]] in no folder"
today_path="journal/$(date +%Y/%m-%d).md"
run "$fd" inbox.md "wait-for \"7 notes\"; key ctrl+k d; wait-for \"created $today_path\""
expect_file "FOAM_PREVIOUS_DAILY_NOTE names the latest earlier daily note" "$fd/$today_path" \
  "# $today $(LC_ALL=C date +%A)

Previously: [[$(date -d yesterday +%m-%d)]] in no folder"

# Insert Link picker: Enter takes the best match; Tab moves to the list.
il="$work/insert"
cp -r "$here/fixtures/vault" "$il"
printf '# Scratch\nA: \nB: \nthe plan\nD: \nE: \nF: \nFresh Idea today\nHome\nWhat: next?\n' > "$il/Projects/Scratch.md"
pick() { # LINE QUERY [EXTRA KEYS]: open the picker at the end of LINE, search QUERY
  printf '%s key end; key ctrl+k w; wait 100; type "%s"; wait 100; %s key enter; wait 100;' \
    "$(repeat_key down $(($1 - 1)))" "$2" "${3:-}"
}
run "$il" Projects/Scratch.md "wait-for \"7 notes\"; $(pick 2 road) exec \"Save All\""
run "$il" Projects/Scratch.md "wait-for \"7 notes\"; $(pick 3 beta 'key tab; key down;') exec \"Save All\""
run "$il" Projects/Scratch.md "wait-for \"7 notes\"; $(select_line 4 8) key ctrl+k w; wait 100; type \"beta\"; wait 100; key enter; wait 100; exec \"Save All\""
run "$il" Projects/Scratch.md "wait-for \"7 notes\"; $(pick 5 'Brand New Idea') exec \"Save All\""
printf '{"useMarkdownLinks": true, "newLinkFormat": "relative"}\n' > "$il/.obsidian/app.json"
run "$il" Projects/Scratch.md "wait-for \"7 notes\"; $(pick 6 road) $(pick 2 home) exec \"Save All\""
expect_file "Insert Link: shortest names, full paths for shared names, selection as text, unknown names, Markdown links" \
  "$il/Projects/Scratch.md" "# Scratch
A: [[Road Map]]
B: [[Archive/Beta]]
[[Beta|the plan]]
D: [[Brand New Idea]]
E: [Road Map](Road%20Map.md)
F: [Home](../Home.md)
Fresh Idea today
Home
What: next?"

# New Note from Selection: the selection becomes the note's title and a link.
printf '{"newFileLocation": "folder", "newFileFolderPath": "Inbox"}\n' > "$il/.obsidian/app.json"
run "$il" Projects/Scratch.md "wait-for \"7 notes\"; $(select_line 8 11) key ctrl+k n; wait-for \"created Inbox/Fresh Idea.md\"; exec \"Save All\"; debug $dump"
expect_json "New Note from Selection stays in the note" "$dump" '.tabs[.active_tab].path' "$il/Projects/Scratch.md"
run "$il" Projects/Scratch.md "wait-for \"8 notes\"; $(select_line 9 4) key ctrl+k n; wait 200; exec \"Save All\""
run "$il" Projects/Scratch.md "wait-for \"8 notes\"; $(select_line 10 11) key ctrl+k n; wait-for \"created Inbox/What- next-.md\"; exec \"Save All\""
expect_file "New Note from Selection links new and existing notes, keeps spacing, replaces unsafe characters" \
  "$il/Projects/Scratch.md" "# Scratch
A: [[Road Map]]
B: [[Archive/Beta]]
[[Beta|the plan]]
D: [[Brand New Idea]]
E: [Road Map](Road%20Map.md)
F: [Home](../Home.md)
[[Fresh Idea]] today
[[Home]]
[[What- next-|What: next?]]"
expect_file "New Note from Selection creates the note in the new-note folder" "$il/Inbox/Fresh Idea.md" ""
if [[ -e "$il/Inbox/Home.md" ]]; then fail "an existing note is linked, not created"; else pass "an existing note is linked, not created"; fi

# Foam: templates name the note, folder notes link by folder name, and
# foam.completion.linkFormat "link" inserts relative Markdown links.
fl="$work/foam-links"
cp -r "$here/fixtures/foam" "$fl"
mkdir -p "$fl/.foam/templates"
printf -- "---\nfoam_template:\n  filepath: 'inbox/\${FOAM_SLUG}.md'\n---\n# \${FOAM_TITLE}\n" > "$fl/.foam/templates/new-note.md"
printf '# New\nBig Plan\nP: \nT: \n' > "$fl/notes/new.md"
run "$fl" notes/new.md "wait-for \"6 notes\"; $(select_line 2 8) key ctrl+k n; wait-for \"created inbox/big-plan.md\"; key up; $(pick 3 projects) exec \"Save All\""
printf '{ "foam.completion.linkFormat": "link" }\n' > "$fl/.vscode/settings.json"
run "$fl" notes/new.md "wait-for \"7 notes\"; $(pick 4 todo) exec \"Save All\""
expect_file "Foam: template-named note, folder link, Markdown link format" "$fl/notes/new.md" "# New
[[big-plan|Big Plan]]
P: [[projects]]
T: [todo](../work/todo.md)"
expect_file "Foam: New Note from Selection applies new-note.md" "$fl/inbox/big-plan.md" "# Big Plan"

# A file outside any vault leaves the panel empty.
printf '# Loose\n' > "$work/loose.md"
run "$work" loose.md "key ctrl+k v; wait 200; screenshot $shot"
expect_screen "no vault without a root marker" "$shot" "No vault open."

if ((failures)); then
  printf '%d failed\n' "$failures"
  exit 1
fi
printf 'all passed\n'
