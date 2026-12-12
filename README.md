# VaulTTT

Obsidian vault and Foam workspace support for [TTT Editor](https://tttedit.dev).

## Install

In TTT, run **Plugins: Install from URL** and enter `https://github.com/kingo55/vaulttt`. Or clone it yourself:

```sh
git clone https://github.com/kingo55/vaulttt ~/.config/ttt/plugins/vaulttt
```

The folder must be named `vaulttt`, matching the manifest `name`. TTT asks you to approve the plugin's [permissions](#permissions) on first load. **Plugins: Update** pulls new versions.

## Features

- **Vault detection:** the vault is the nearest folder above the active file that contains a root marker (see below). Dot-folders (`.obsidian`, `.foam`, `.git`) are skipped while indexing, as in Obsidian and Foam.
- **Vault panel** (sidebar tab "Vault", `Ctrl+K V`):
  - Backlinks to the active note, with line numbers.
  - Unresolved links across the vault, grouped by target.
  - Enter or click opens the linking line.
- **Follow link** (`Ctrl+K G`, or **Follow Link** in the right-click menu on a link): opens the wikilink or Markdown link and jumps to the `#heading` or `#^block-id` it names. Following an unresolved link creates the note (see below).
- **Insert Link** (`Ctrl+K W`): pick a note from a searchable list and insert a link to it at the cursor (see below).
- **New Note from Selection** (`Ctrl+K N`): turn the selected text into a link to a new note with that title (see below).
- **Daily notes** (`Ctrl+K D` for today; **Open Yesterday's Daily Note** and **Open Tomorrow's Daily Note** in the command palette): opens the day's note, creating it from your Obsidian or Foam daily-note settings (see below).
- **Status bar:** shows the vault kind, name and note count. Click it to show the panel.
- **Reindexing:** saving a note reindexes it. Run **VaulTTT: Reindex Vault** after you create, rename or delete files outside TTT.

### Links

- Wikilinks and embeds: `[[note]]`, `![[note]]`.
- Inline Markdown links and images: `[text](note.md)`, `![alt](pic.png)`, `[text](<Note name.md>)`. Destinations are percent-decoded (`My%20Note.md`); URLs with a scheme (`https:`, `mailto:`) are skipped.
- Reference links: `[text][label]`, `[label][]` and `[label]`, using a `[label]: dest` definition in the same note. Definition lines are not links themselves, and labels inside `[[wikilinks]]` are not references, so Foam's generated definitions add no backlinks.

Links in frontmatter count; links in fenced code blocks and inline code spans don't. A link to an attachment (such as `![[diagram.png]]`) resolves when the file exists.

### Root markers

Checked in each folder from the active file upwards; in a folder with several, the first in this list sets the kind.

| Marker | Kind |
|---|---|
| `.obsidian/` | Obsidian |
| `.foam/` | Foam |
| `.vscode/settings.json` containing a `"foam.` setting | Foam |
| `.vscode/extensions.json` recommending `foam.foam-vscode` | Foam |
| `.moxide.toml`, `.marksman.toml` | Markdown (Obsidian rules) |

Foam doesn't require any of these: a plain folder of notes is a valid Foam workspace. If yours isn't detected, create an empty `.foam/` folder at its root.

In Foam workspaces, folders that Foam's default `foam.files.exclude` skips (`node_modules`, `_site`, `_layouts`, `venv`, `dist`, `build`, …) are not indexed. Custom `foam.files.include`/`foam.files.exclude` settings are not read.

### Link resolution

- `[[Name]]` matches files named `Name` (case-insensitive, with or without `.md`).
- `[[Folder/Name]]` matches a path ending in `Folder/Name`.
- `[[/Folder/Name]]` is a path from the vault root; `[[./Name]]` and `[[../Name]]` are relative to the linking note.
- When several files match, Foam workspaces take the first path alphabetically, as Foam does. Other vaults take the file in the linking note's folder, then the shortest path, then the first alphabetically.
- In Foam workspaces a link to a folder with no note of the same name opens the folder's `index.md`, else its `README.md`.
- `#^block-id` targets an anchor at the end of a line, or alone on the line after a list, quote, table or code block.
- Markdown links in Foam workspaces are paths, as in Foam: relative to the linking note, or to the vault root with a leading `/`, so `[todo](todo.md)` only finds a `todo.md` beside the note. In other vaults they resolve like wikilinks, as Obsidian's shortest-path links need.
- A Markdown link's `#fragment` matches a heading by its text (Obsidian, `#Next%20Steps`) or by its slug (Foam, `#next-steps`).

### Creating notes from unresolved links

Following a link to a note that doesn't exist creates it, then opens it. The note goes where the link will find it:

- `[[Name]]`: in Obsidian vaults, the folder set by **Default location for new notes** (`newFileLocation` and `newFileFolderPath` in `.obsidian/app.json`); otherwise the vault root, where Foam creates notes for placeholders.
- `[[Folder/Name]]` and `[[/Folder/Name]]`: that path from the vault root.
- `[[./Name]]`, `[[../Name]]`, and Markdown links in Foam workspaces: relative to the linking note.

Obsidian notes start empty. A file that already exists at that path is opened, never overwritten. Links to attachments (`.png`, `.pdf`, …) are not created; they show a warning.

#### Foam templates

In Foam workspaces the new note comes from `new-note.md` in Foam's templates folder (`foam.templates.folder` in `.vscode/settings.json`, default `.foam/templates`), or from Foam's built-in `# ${FOAM_TITLE}` template when there is none. The title is the link target without `.md`.

- **Foam variables:** `FOAM_TITLE`, `FOAM_TITLE_SAFE`, `FOAM_SLUG`, `FOAM_CURRENT_DIR`, `FOAM_DATE_*` and `FOAM_DATE_FORMAT` (dayjs tokens such as `${FOAM_DATE_FORMAT:YYYY-MM-DD}`). `FOAM_SELECTED_TEXT` is empty.
- **VS Code snippet syntax**, which Foam leaves to VS Code: `CURRENT_*` dates, `RANDOM`, `RANDOM_HEX`, `UUID`, `TM_FILENAME`, `TM_FILENAME_BASE`, `TM_DIRECTORY`, `TM_FILEPATH`, `RELATIVE_FILEPATH`, `WORKSPACE_NAME` and `WORKSPACE_FOLDER`. Selection, clipboard and current-line variables are empty. Tab stops become their placeholder text (`${1:text}`) or the first choice (`${1|a,b|}`); `$1` and `$0` disappear. Unknown variables become their default, else their name, as in VS Code. Month and day names are English.
- **`foam_template` frontmatter:** `filepath` picks where the note goes (from the vault root unless it is an absolute path inside the vault) and is removed from the note with the rest of the `foam_template` block.
- **Links are retargeted** when the note lands where the link can't find it (a `filepath` such as `inbox/${FOAM_SLUG}.md`), as Foam does: a wikilink gets the note's shortest unique name, keeping its `#section` and `|alias`; an inline Markdown link gets the path from the linking note. The linking note is left unsaved. Reference links are not changed; a warning says so.
- JavaScript templates (`new-note.js`) are not run; a warning says so.

### Inserting links

**Insert Link** opens a list of the vault's notes. Type to filter it: matches in a note's name come first, then in its path, then notes whose path holds the typed letters in order. Enter in the search box takes the first match; Tab moves into the list, where Enter takes the selected note. With no match, Enter links to the typed name, and following that link creates the note. Text selected on one line becomes the link's text (`[[Note|selected text]]`).

**New Note from Selection** takes the selected text (on one line) as a title, creates the note as following an unresolved link would (location, Foam templates), and replaces the selection with a link to it. A note that already has that name is linked instead. Characters a file name can't hold (`\ / : * ? " < > | # ^ [ ]`) become `-`, and the link keeps the original text as its label. The cursor stays in the current note.

Both write links the way the vault does:

- **Foam:** wikilinks with the note's shortest unique name (a folder's name for an `index.md` or `README.md` the folder link opens). With `foam.completion.linkFormat` set to `link`, Markdown links with the path from the linking note.
- **Obsidian:** **Use [[Wikilinks]]** (`useMarkdownLinks` in `.obsidian/app.json`) chooses wikilinks or Markdown links; **New link format** (`newLinkFormat`) chooses the name alone when no other file has it, else the path from the vault root (shortest, the default), the path from the linking note (relative), or the path from the vault root (absolute).

A link that would not reach the note under the vault's resolution rules names it from the vault root instead (`[[/Folder/Name]]`).

### Daily notes

The daily-note commands open the note for that day and create it if it doesn't exist; an existing note is never overwritten. They need a vault: open one of its notes first.

**Obsidian** (and `.moxide.toml`/`.marksman.toml` vaults) read the Daily notes settings in `.obsidian/daily-notes.json`:

- `format`: the note's name as a Moment date format, default `YYYY-MM-DD`. Slashes make folders (`YYYY/MM/YYYY-MM-DD`).
- `folder`: where daily notes go, default the vault root.
- `template`: a note (found like a link) whose text starts the daily note. Without one the note starts empty. As in Obsidian's Daily notes, `{{date}}` and `{{title}}` become the note's name, `{{time}}` the time as `HH:mm`, `{{date:FORMAT}}` and `{{time:FORMAT}}` the day (with the current time) in that format, optionally moved first (`{{date+1w:YYYY-MM-DD}}`; units `y q M w d h m s`), and `{{yesterday}}` and `{{tomorrow}}` those days' names.

**Foam** uses `daily-note.md` from the templates folder, rendered like new-note templates (see [Foam templates](#foam-templates)), with `FOAM_TITLE` as the date (`YYYY-MM-DD`) and `FOAM_DATE_*` for that day. Its `filepath` places the note; without a template or `filepath` the note is `journal/YYYY-MM-DD.md`, and without a template it holds only a `# YYYY-MM-DD` heading. `FOAM_PREVIOUS_DAILY_NOTE` names the latest earlier daily note (looking back up to ten years) at the template's path, or is empty when there is none. `FOAM_CURRENT_DIR` is unknown, as in Foam. The old `foam.openDailyNote.*` settings are not read; current Foam ignores them too. `daily-note.js` templates are not run.

## Autocomplete with markdown-oxide

TTT plugins can't provide completions, so pair VaulTTT with the [markdown-oxide](https://oxide.md) language server for `[[` completion (notes, headings, `[[today]]`-style daily notes), hover previews, go to definition (F12) and references (Ctrl+L R). Add it to `lsp.servers` in TTT's `settings.json`:

```json
"markdown": {
  "command": ["markdown-oxide"],
  "languages": { ".md": "markdown" },
  "rootMarkers": [".obsidian", ".foam", ".moxide.toml", ".git"]
}
```

For a Foam workspace, tell markdown-oxide where Foam's daily notes go and which folders Foam skips, in `~/.config/moxide/settings.toml` or a `.moxide.toml` at the workspace root:

```toml
daily_notes_folder = "journal"  # the folder in your daily-note template's filepath
dailynote = "%Y-%m-%d"
excluded_folders = ["node_modules", "venv", "_layouts", "_site"]
```

TTT doesn't yet apply language-server edits that create, rename or delete files, so markdown-oxide's "Create File" code action and file renames (F2 on a link) do nothing in TTT. Follow Link (`Ctrl+K G`) creates missing notes instead.

## Development

TTT loads plugins from `~/.config/ttt/plugins/<name>/`, and the folder name must equal the manifest `name`. To develop in place:

```sh
ln -s "$PWD" ~/.config/ttt/plugins/vaulttt
```

Then use **Plugins: Reload** after edits. To run it once without installing:

```sh
ttt --plugin ./init.lua /path/to/vault
```

TTT's Lua sandbox only lets `require` load `ttt.*` modules, so the plugin is a single `init.lua`.

## Tests

`tests/run.sh` drives ttt headlessly (`--plugin`/`--exec`) against a copy of `tests/fixtures/vault`, with an isolated `TTT_CONFIG_DIR`. It needs `ttt` and `jq` on `PATH`.

```sh
tests/run.sh
```

## Permissions

| Permission | Used for |
|---|---|
| `panel.sidebar` | Vault panel |
| `commands`, `keybindings` | Palette commands, `Ctrl+K G` / `Ctrl+K V`, status bar item |
| `editor.read` | Link under the cursor |
| `editor.write` | Retargeting a link at the note a Foam template created |
| `events.editor`, `events.file` | Active note changes, reindex on save |
| `fs.read` | Reading the vault (workspace folders only) |
| `fs.write` | Creating notes from unresolved links (workspace folders only) |

## License

[MIT](LICENSE)
