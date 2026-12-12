-- VaulTTT: Obsidian vault and Foam workspace support for TTT.
--
-- A vault is the nearest ancestor of the active file that holds one of
-- ROOT_MARKERS. The plugin indexes its notes in batches on the main loop, then
-- shows the active note's backlinks and the vault's unresolved links in a
-- sidebar panel.
--
-- The sandbox only lets `require` load ttt modules, so the plugin is one file.

local ttt = require("ttt")
local fs = require("ttt.fs")
local json = require("ttt.json")
local editor = require("ttt.editor")
local events = require("ttt.events")

-- Directory listings plus file parses per main-loop tick while indexing.
local BATCH_SIZE = 64
local STATUS_ID = "vault"

-- Files or folders that mark a vault root, checked in order in each folder from
-- the active file upwards; the first match decides the vault kind. `contains`
-- requires the file to include that text (VS Code's JSON allows comments, so
-- the files are searched rather than decoded).
local ROOT_MARKERS = {
  { path = ".obsidian", kind = "obsidian" },
  { path = ".foam", kind = "foam" },
  { path = ".vscode/settings.json", kind = "foam", contains = '"foam.' },
  { path = ".vscode/extensions.json", kind = "foam", contains = '"foam.foam-vscode"' },
  { path = ".moxide.toml", kind = "markdown" },
  { path = ".marksman.toml", kind = "markdown" },
}

local KIND_LABELS = { obsidian = "Obsidian", foam = "Foam", markdown = "Markdown" }

-- Folders Foam's default `foam.files.exclude` skips; dot-folders are always
-- skipped. Entries with a slash match a folder together with its parent.
local FOAM_EXCLUDED_DIRS = {
  ["_layouts"] = true,
  ["_site"] = true,
  ["node_modules"] = true,
  ["vendor/bundle"] = true,
  ["venv"] = true,
  ["env"] = true,
  ["site-packages"] = true,
  ["target"] = true,
  ["dist"] = true,
  ["build"] = true,
  ["__pycache__"] = true,
}

-- Extensions of linkable files that are not notes: Obsidian's accepted formats
-- and Foam's default attachments. Following an unresolved link to one warns
-- instead of creating a note.
local ATTACHMENT_EXTENSIONS = {}
for ext in ([[avif bmp gif jpeg jpg png svg webp flac m4a mp3 ogg wav webm 3gp mkv mov
    mp4 ogv avi pdf canvas base rtf txt doc docx pages xls xlsx numbers ppt pptm pptx]]):gmatch("%S+") do
  ATTACHMENT_EXTENSIONS[ext] = true
end

local state = {
  vault = nil,      -- the indexed vault shown in the panel
  pending = nil,    -- vault being indexed; replaces `vault` when the walk ends
  generation = 0,   -- bumped by every index run so a superseded walk stops
  active = nil,     -- absolute path of the active file
  status_shown = false,
}
local sidebar_panel = nil -- captured on first render so async work can redraw

-- Paths --------------------------------------------------------------------

local function normalize(path)
  return (path:gsub("\\", "/"))
end

local function is_absolute(path)
  return path:sub(1, 1) == "/" or path:match("^%a:[/\\]") ~= nil
end

local function dirname(path)
  return path:match("^(.*)/[^/]*$")
end

local function basename(path)
  return path:match("([^/]+)$") or path
end

local function trim(s)
  return s:match("^%s*(.-)%s*$")
end

-- Lowercase key a link uses to reach `path`: notes drop `.md`, attachments
-- keep their extension. Also returns whether the path is a note.
local function link_key(path)
  local lower = path:lower()
  if lower:sub(-3) == ".md" then
    return lower:sub(1, -4), true
  end
  return lower, false
end

-- Kind of the first ROOT_MARKERS entry present in `dir`, or nil.
local function marker_kind(dir)
  for _, marker in ipairs(ROOT_MARKERS) do
    local path = dir .. "/" .. marker.path
    if fs.exists(path) then
      if not marker.contains then
        return marker.kind
      end
      local text = fs.read(path)
      if text and text:find(marker.contains, 1, true) then
        return marker.kind
      end
    end
  end
  return nil
end

-- Root folder and kind of the vault holding `file`, or nil.
local function find_vault_root(file)
  local dir = dirname(file)
  while dir and dir ~= "" do
    local kind = marker_kind(dir)
    if kind then
      return dir, kind
    end
    dir = dirname(dir)
  end
  return nil
end

-- Resolves `.` and `..` segments of a vault-relative path; nil when it climbs
-- out of the vault.
local function clean_path(path)
  local parts = {}
  for part in path:gmatch("[^/]+") do
    if part == ".." then
      if #parts == 0 then
        return nil
      end
      parts[#parts] = nil
    elseif part ~= "." then
      parts[#parts + 1] = part
    end
  end
  return table.concat(parts, "/")
end

local function inside(root, path)
  return path:sub(1, #root + 1) == root .. "/"
end

-- Vault-relative path of `path`, or nil when it is outside `v`.
local function relative(v, path)
  if v and path and inside(v.root, path) then
    return path:sub(#v.root + 2)
  end
  return nil
end

local function is_hidden(rel)
  return rel:sub(1, 1) == "." or rel:find("/.", 1, true) ~= nil
end

-- Parsing ------------------------------------------------------------------

-- Splits the text between `[[` and `]]` (`target#subpath|alias`).
local function parse_link(inner)
  local body = inner:match("^([^|]*)")
  local target, subpath = body:match("^([^#]*)#?(.*)$")
  return trim(target), trim(subpath)
end

local function percent_decode(s)
  return (s:gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

-- GitHub-style heading anchor, as Foam's Markdown links use: lowercase, ASCII
-- punctuation other than `-` and `_` dropped, whitespace turned into `-`.
local function heading_slug(text)
  local slug = text:lower():gsub("%p", function(c)
    return (c == "-" or c == "_") and c or ""
  end)
  return (slug:gsub("%s", "-"))
end

-- Path and fragment of a Markdown link destination (`path#fragment "title"`,
-- the path optionally in angle brackets), percent-decoded. Nil for URLs with
-- a scheme (`https:`, `mailto:`) or a host (`//cdn`).
local function parse_destination(raw)
  local dest = raw:match("^%s*<([^>]*)>") or raw:match("^%s*(%S*)")
  if dest == "" or dest:match("^%a[%w+.%-]*:") or dest:sub(1, 2) == "//" then
    return nil
  end
  local path, fragment = dest:match("^([^#]*)#?(.*)$")
  return percent_decode(path), percent_decode(fragment)
end

-- Label and destination of a reference definition line (`[label]: dest`).
-- Footnote definitions (`[^1]: text`) are not link definitions.
local function parse_definition(line)
  local label, dest = line:match("^ ? ? ?%[([^%]]+)%]:(.*)$")
  if label and label:sub(1, 1) ~= "^" then
    return label, dest
  end
  return nil
end

local function normalize_label(label)
  return (trim(label):lower():gsub("%s+", " "))
end

local function masked(s)
  return string.rep("\1", #s)
end

-- Links on one line, each { target, subpath, markdown, start, stop } with the
-- byte span it covers. `defs` maps normalized labels to definition
-- destinations for reference links. Recognised, in order, each masked out of
-- the line before the next is looked for: code spans (no links), `[[wikilinks]]`
-- and `![[embeds]]`, inline `[text](dest)` and `![alt](dest)`, full and
-- collapsed references `[text][label]` and `[label][]`, and shortcut references
-- `[label]`. Masking wikilinks keeps Foam's generated definitions for them
-- from counting twice.
local function scan_line(line, defs)
  local links = {}
  local function add_markdown(dest, start, stop)
    local target, subpath = parse_destination(dest)
    if target then
      links[#links + 1] =
        { target = target, subpath = subpath, markdown = true, start = start, stop = stop }
    end
  end

  local text = line:gsub("((`+).-%2)", masked)

  for start, inner, stop in text:gmatch("()%[%[(.-)%]%]()") do
    local target, subpath = parse_link(inner)
    links[#links + 1] = { target = target, subpath = subpath, start = start, stop = stop }
  end
  text = text:gsub("%[%[.-%]%]", masked)

  for close, parens, stop in text:gmatch("()%](%b())()") do
    add_markdown(parens:sub(2, -2), text:sub(1, close):match(".*()%[") or close, stop)
  end
  text = text:gsub("%](%b())", function(parens)
    return "]" .. masked(parens)
  end)

  for start, first, second, stop in text:gmatch("()%[([^%[%]]*)%]%[([^%[%]]*)%]()") do
    local dest = defs[normalize_label(second ~= "" and second or first)]
    if dest then
      add_markdown(dest, start, stop)
    end
  end
  text = text:gsub("%[[^%[%]]*%]%[[^%[%]]*%]", masked)

  for start, label, stop in text:gmatch("()%[([^%[%]]+)%]()") do
    -- Followed by `:` it is a definition; by a masked `(...)`, an inline link.
    local after = text:sub(stop, stop)
    local dest = after ~= ":" and after ~= "\1" and defs[normalize_label(label)]
    if dest then
      add_markdown(dest, start, stop)
    end
  end
  return links
end

local function definitions(lines)
  local defs = {}
  for _, line in ipairs(lines) do
    local label, dest = parse_definition(line)
    if label then
      defs[normalize_label(label)] = defs[normalize_label(label)] or dest
    end
  end
  return defs
end

-- Returns the note's links (see scan_line), its headings by lowercase text and
-- by slug, and its block ids. Fenced code blocks are skipped; links in
-- frontmatter count, as in Obsidian.
local function parse_note(text)
  local links, headings, blocks = {}, {}, {}
  local lines, numbers = {}, {}
  local fence = nil
  local line_number = 0
  for raw in (text .. "\n"):gmatch("([^\n]*)\n") do
    line_number = line_number + 1
    local line = raw:gsub("\r$", "")
    local marker = line:match("^%s*(```+)") or line:match("^%s*(~~~+)")
    if fence then
      if marker and marker:sub(1, 1) == fence:sub(1, 1) and #marker >= #fence then
        fence = nil
      end
    elseif marker then
      fence = marker
    else
      lines[#lines + 1] = line
      numbers[#lines] = line_number
      local heading = line:match("^#+%s+(.-)%s*$")
      if heading then
        local key = heading:lower()
        headings[key] = headings[key] or line_number
        local slug = heading_slug(heading)
        headings[slug] = headings[slug] or line_number
      end
      -- `text ^id`, or `^id` alone on the line after a list, quote or table.
      local block = line:match("%s%^([%w%-]+)%s*$") or line:match("^%^([%w%-]+)%s*$")
      if block then
        blocks[block:lower()] = line_number
      end
    end
  end
  local defs = definitions(lines)
  for i, line in ipairs(lines) do
    for _, link in ipairs(scan_line(line, defs)) do
      if link.target ~= "" then
        link.line = numbers[i]
        links[#links + 1] = link
      end
    end
  end
  return links, headings, blocks
end

-- Index --------------------------------------------------------------------

local function new_vault(root, kind)
  return {
    root = root,
    kind = kind,      -- "obsidian", "foam" or "markdown"
    name = basename(root),
    files = {},       -- rel path -> { rel, is_note, links?, headings?, blocks? }
    by_name = {},     -- link key basename -> array of rel paths
    by_path = {},     -- full link key -> rel path
    note_count = 0,
    backlinks = {},   -- rel path -> array of { source, line }
    unresolved = {},  -- array of { target, refs = array of { source, line } }
  }
end

local function add_file(v, rel)
  local file = v.files[rel]
  if file then
    return file
  end
  local key, is_note = link_key(rel)
  file = { rel = rel, is_note = is_note }
  v.files[rel] = file
  v.by_path[key] = rel
  local name = basename(key)
  local same_name = v.by_name[name]
  if not same_name then
    same_name = {}
    v.by_name[name] = same_name
  end
  same_name[#same_name + 1] = rel
  if is_note then
    v.note_count = v.note_count + 1
  end
  return file
end

local function index_file(v, rel)
  local file = add_file(v, rel)
  if not file.is_note then
    return
  end
  local text, err = fs.read(v.root .. "/" .. rel)
  if not text then
    ttt.log("warn", "cannot read " .. rel .. ": " .. tostring(err))
    text = ""
  end
  file.links, file.headings, file.blocks = parse_note(text)
end

-- True when `a` is a better destination than `b` for a link written in
-- `source_dir`. Foam picks the first path alphabetically; otherwise the same
-- folder wins, then the shorter path, then the name.
local function prefer(a, b, source_dir, kind)
  if not b then
    return true
  end
  if kind == "foam" then
    return a < b
  end
  local a_local = (dirname(a) or "") == source_dir
  local b_local = (dirname(b) or "") == source_dir
  if a_local ~= b_local then
    return a_local
  end
  if #a ~= #b then
    return #a < #b
  end
  return a < b
end

-- Vault-relative path of the file `target` names, or nil. `/path` starts at
-- the vault root and `./path` or `../path` at the linking note's folder; any
-- other target with folders matches the end of a path (`[[Projects/Alpha]]`).
local function resolve_file(v, target, source_rel)
  local key = link_key(target)
  local source_dir = dirname(source_rel) or ""
  local first = key:sub(1, 1)
  if first == "/" or first == "." then
    local path = clean_path(first == "/" and key or (source_dir .. "/" .. key))
    return path and v.by_path[path]
  end
  if key:find("/", 1, true) and v.by_path[key] then
    return v.by_path[key]
  end
  local suffix = "/" .. key
  local best = nil
  for _, rel in ipairs(v.by_name[basename(key)] or {}) do
    local candidate = link_key(rel)
    if candidate == key or candidate:sub(-#suffix) == suffix then
      if prefer(rel, best, source_dir, v.kind) then
        best = rel
      end
    end
  end
  return best
end

-- Vault-relative path a `[[target]]` written in `source_rel` points to, or nil.
-- In Foam a link to a folder with no note of its own opens the folder's
-- `index.md`, else its `README.md`.
local function resolve(v, target, source_rel)
  local found = resolve_file(v, target, source_rel)
  if found or v.kind ~= "foam" then
    return found
  end
  local folder = target:gsub("/+$", "")
  return resolve_file(v, folder .. "/index", source_rel)
    or resolve_file(v, folder .. "/README", source_rel)
end

-- Target of a link from scan_line as resolve reads it. Foam reads a Markdown
-- link's destination as a path from the linking note's folder (from the root
-- with a leading `/`); Obsidian reads it like a wikilink.
local function link_target(v, link)
  local target = link.target
  if link.markdown and v.kind == "foam" then
    local first = target:sub(1, 1)
    if first ~= "/" and first ~= "." then
      return "./" .. target
    end
  end
  return target
end

-- Vault-relative path a link from scan_line in `source_rel` points to, or nil.
local function resolve_link(v, link, source_rel)
  return resolve(v, link_target(v, link), source_rel)
end

local function by_location(a, b)
  if a.source ~= b.source then
    return a.source < b.source
  end
  return a.line < b.line
end

-- Sorts refs and keeps one per line, so a line linking twice lists once.
local function sort_refs(refs)
  table.sort(refs, by_location)
  local kept = {}
  for _, ref in ipairs(refs) do
    local last = kept[#kept]
    if not (last and last.source == ref.source and last.line == ref.line) then
      kept[#kept + 1] = ref
    end
  end
  return kept
end

local function rebuild_links(v)
  local backlinks, missing, unresolved = {}, {}, {}
  for rel, file in pairs(v.files) do
    for _, link in ipairs(file.links or {}) do
      local ref = { source = rel, line = link.line }
      local dest = resolve_link(v, link, rel)
      if dest then
        if dest ~= rel then
          local refs = backlinks[dest]
          if not refs then
            refs = {}
            backlinks[dest] = refs
          end
          refs[#refs + 1] = ref
        end
      else
        local key = link_key(link.target)
        local entry = missing[key]
        if not entry then
          entry = { target = link.target, refs = {} }
          missing[key] = entry
          unresolved[#unresolved + 1] = entry
        end
        entry.refs[#entry.refs + 1] = ref
      end
    end
  end
  for dest, refs in pairs(backlinks) do
    backlinks[dest] = sort_refs(refs)
  end
  for _, entry in ipairs(unresolved) do
    entry.refs = sort_refs(entry.refs)
  end
  table.sort(unresolved, function(a, b)
    return a.target:lower() < b.target:lower()
  end)
  v.backlinks, v.unresolved = backlinks, unresolved
end

-- UI -----------------------------------------------------------------------

local function refresh()
  local v = state.pending or state.vault
  if v then
    local text = KIND_LABELS[v.kind] .. " " .. v.name .. " · " .. v.note_count .. " notes"
    if state.pending then
      text = text .. " (indexing)"
    end
    ttt.set_status_item("right", STATUS_ID, text, {
      on_click = function()
        ttt.show_panel("sidebar")
      end,
    })
    state.status_shown = true
  elseif state.status_shown then
    ttt.remove_status_item(STATUS_ID)
    state.status_shown = false
  end
  if sidebar_panel then
    sidebar_panel:redraw()
  end
end

local function index_vault(root, kind)
  state.generation = state.generation + 1
  local generation = state.generation
  local v = new_vault(root, kind)
  local excluded = kind == "foam" and FOAM_EXCLUDED_DIRS or {}
  state.pending = v
  local dirs, files = { "" }, {}

  local function step()
    if generation ~= state.generation then
      return
    end
    for _ = 1, BATCH_SIZE do
      local rel = table.remove(files)
      if rel then
        index_file(v, rel)
      else
        local dir = table.remove(dirs)
        if not dir then
          rebuild_links(v)
          state.vault, state.pending = v, nil
          ttt.log("indexed " .. v.note_count .. " notes in " .. root)
          refresh()
          return
        end
        local entries, err = fs.list(dir == "" and root or (root .. "/" .. dir))
        if entries then
          for _, entry in ipairs(entries) do
            -- Obsidian and Foam ignore dot-folders and dotfiles (.obsidian, .foam, .git).
            if entry.name:sub(1, 1) ~= "." then
              local child = dir == "" and entry.name or (dir .. "/" .. entry.name)
              if entry.is_dir then
                if not (excluded[entry.name] or excluded[basename(dir) .. "/" .. entry.name]) then
                  dirs[#dirs + 1] = child
                end
              else
                files[#files + 1] = child
              end
            end
          end
        else
          ttt.log("warn", "cannot list " .. (dir == "" and root or dir) .. ": " .. tostring(err))
        end
      end
    end
    refresh()
    ttt.set_timeout(1, step)
  end

  step()
end

local function on_active(value)
  if type(value) ~= "string" or not is_absolute(value) then
    state.active = nil
    refresh()
    return
  end
  local path = normalize(value)
  state.active = path
  local current = state.pending or state.vault
  if not (current and inside(current.root, path)) then
    local root, kind = find_vault_root(path)
    if root then
      index_vault(root, kind)
    end
  end
  refresh()
end

-- Reindexes the file at absolute `value` if it belongs to the vault.
local function reindex_path(value)
  local path = normalize(value)
  local v = state.pending or state.vault
  local rel = relative(v, path)
  if not rel or is_hidden(rel) then
    return
  end
  index_file(v, rel)
  -- A running walk rebuilds the links when it finishes.
  if not state.pending then
    rebuild_links(v)
  end
  refresh()
end

local function open_location(v, rel, line)
  if line then
    ttt.open_file(v.root .. "/" .. rel, line)
  else
    ttt.open_file(v.root .. "/" .. rel)
  end
end

local function display_name(rel)
  return (rel:gsub("%.[mM][dD]$", ""))
end

local function render(panel)
  sidebar_panel = panel
  local v = state.vault
  if not v then
    if state.pending then
      panel:label({ text = "Indexing " .. state.pending.name .. "…", style = "muted" })
    else
      panel:label({ text = "No vault open.", style = "muted" })
      panel:label({ text = "Open a note in an Obsidian", style = "muted" })
      panel:label({ text = "vault or a Foam workspace.", style = "muted" })
    end
    return
  end

  panel:label({
    text = v.name,
    badge = KIND_LABELS[v.kind] .. " · " .. v.note_count .. " notes",
    margin_bottom = 1,
  })

  local refs = {} -- node id -> { rel, line }
  local backlink_nodes = {}
  local active = relative(v, state.active)
  local active_file = active and v.files[active]
  if active_file and active_file.is_note then
    for _, ref in ipairs(v.backlinks[active] or {}) do
      local id = "backlink:" .. ref.source .. ":" .. ref.line
      refs[id] = ref
      backlink_nodes[#backlink_nodes + 1] = {
        id = id,
        label = display_name(ref.source),
        badge = "L" .. ref.line,
      }
    end
  end

  local unresolved_nodes = {}
  for _, entry in ipairs(v.unresolved) do
    local children = {}
    for _, ref in ipairs(entry.refs) do
      local id = "unresolved:" .. entry.target .. ":" .. ref.source .. ":" .. ref.line
      refs[id] = ref
      children[#children + 1] = {
        id = id,
        label = display_name(ref.source),
        badge = "L" .. ref.line,
      }
    end
    unresolved_nodes[#unresolved_nodes + 1] = {
      id = "unresolved:" .. entry.target,
      label = entry.target,
      badge = tostring(#entry.refs),
      children = children,
    }
  end

  panel:tree({
    items = {
      {
        id = "backlinks",
        label = active_file and active_file.is_note and ("Backlinks: " .. display_name(active)) or "Backlinks",
        badge = tostring(#backlink_nodes),
        expanded = true,
        children = backlink_nodes,
      },
      {
        id = "unresolved",
        label = "Unresolved links",
        badge = tostring(#unresolved_nodes),
        expanded = true,
        children = unresolved_nodes,
      },
    },
    on_command = function(command, node)
      local ref = command == "activate" and refs[node.id]
      if ref then
        open_location(v, ref.source, ref.line)
      end
    end,
  })
end

-- Commands -----------------------------------------------------------------

-- Folder for a note created from `source_rel`: Obsidian's "Default location
-- for new notes" (`newFileLocation` in .obsidian/app.json), else the vault
-- root, where Foam creates notes for placeholders.
local function new_note_folder(v, source_rel)
  if v.kind ~= "obsidian" then
    return ""
  end
  local text = fs.read(v.root .. "/.obsidian/app.json")
  local config = text and json.decode(text)
  local location = type(config) == "table" and config.newFileLocation
  if location == "current" then
    return dirname(source_rel) or ""
  elseif location == "folder" and type(config.newFileFolderPath) == "string" then
    return clean_path(config.newFileFolderPath) or ""
  end
  return ""
end

-- Vault-relative path of the note following the unresolved `link` from
-- `source_rel` creates, chosen so the link resolves to it: `/`, `./` and `../`
-- paths (and Foam's Markdown links) where they point, `[[Folder/Name]]` from
-- the vault root, a bare name in new_note_folder. Nil for attachments and for
-- paths that leave the vault.
local function new_note_path(v, link, source_rel)
  local target = link_target(v, link)
  local extension = basename(target):match("%.([^.]+)$")
  if extension and ATTACHMENT_EXTENSIONS[extension:lower()] then
    return nil
  end
  local first = target:sub(1, 1)
  local path
  if first == "." then
    path = clean_path((dirname(source_rel) or "") .. "/" .. target)
  elseif first == "/" or target:find("/", 1, true) then
    path = clean_path(target)
  else
    local folder = new_note_folder(v, source_rel)
    path = folder == "" and target or (folder .. "/" .. target)
  end
  if not path or path == "" then
    return nil
  end
  if path:sub(-3):lower() ~= ".md" then
    path = path .. ".md"
  end
  return path
end

-- Creates the note at vault-relative `rel` and indexes it. A file already
-- there (one the index skips, say) is left as it is. Foam notes start with the
-- title heading of Foam's default template; Obsidian notes start empty.
local function create_note(v, rel)
  local path = v.root .. "/" .. rel
  if not fs.exists(path) then
    local content = v.kind == "foam" and ("# " .. basename(rel):sub(1, -4) .. "\n\n") or ""
    local ok, err = fs.write(path, content)
    if not ok then
      ttt.notify("VaulTTT: cannot create " .. rel .. ": " .. tostring(err), "error")
      return false
    end
    ttt.notify("VaulTTT: created " .. rel)
  end
  reindex_path(path)
  return true
end

-- The link (see scan_line) under the cursor, or nil.
local function link_at_cursor()
  local line = editor.current_line()
  local byte = editor.col_to_byte(line, editor.cursor().col)
  for _, link in ipairs(scan_line(line, definitions(editor.buffer_lines()))) do
    if byte >= link.start and byte < link.stop then
      return link
    end
  end
  return nil
end

local function follow_link()
  local v = state.vault
  local source = relative(v, normalize(editor.file_path()))
  if not source then
    ttt.notify("VaulTTT: the active file is not in an indexed vault", "warn")
    return
  end
  local link = link_at_cursor()
  if not link then
    ttt.notify("VaulTTT: no link under the cursor", "warn")
    return
  end
  local dest = link.target == "" and source or resolve_link(v, link, source)
  if not dest then
    dest = new_note_path(v, link, source)
    if not dest then
      ttt.notify("VaulTTT: no file named " .. link.target, "warn")
      return
    end
    if not create_note(v, dest) then
      return
    end
  end
  -- Unindexed when hidden, or created while a walk is still running.
  local file = v.files[dest]
  local line = nil
  local anchor = link.subpath:match("([^#]*)$")
  if anchor ~= "" and file and file.is_note then
    if anchor:sub(1, 1) == "^" then
      line = file.blocks[anchor:sub(2):lower()]
    else
      line = file.headings[trim(anchor):lower()]
    end
  end
  open_location(v, dest, line)
end

local function reindex()
  local v = state.pending or state.vault
  if not v then
    ttt.notify("VaulTTT: open a note inside a vault first", "warn")
    return
  end
  index_vault(v.root, v.kind)
end

local function show_panel()
  ttt.focus_panel("sidebar")
end

ttt.register({
  sidebar = {
    title = "Vault",
    render = render,
    actions = {
      { label = "Reindex Vault", command = "reindex" },
    },
    on_action = function(command)
      if command == "reindex" then
        reindex()
      end
    end,
  },
  commands = {
    { id = "vaulttt.followLink", title = "Follow Link", handler = follow_link },
    { id = "vaulttt.showPanel", title = "Show Vault Panel", handler = show_panel },
    { id = "vaulttt.reindex", title = "Reindex Vault", handler = reindex },
  },
  keybindings = {
    { key = "ctrl+k g", command = "vaulttt.followLink" },
    { key = "ctrl+k v", command = "vaulttt.showPanel" },
  },
})

events.on("tab.change", on_active)
events.on("file.save", reindex_path)

-- tab.change does not fire again after Plugins: Reload, so pick up the
-- active file directly.
on_active(editor.file_path())
