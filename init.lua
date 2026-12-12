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

-- Settings -------------------------------------------------------------------

-- A JSON settings file in the vault (`.obsidian/app.json`, say) as a table;
-- empty when missing or invalid.
local function json_settings(v, rel)
  local text = fs.read(v.root .. "/" .. rel)
  local settings = text and json.decode(text)
  return type(settings) == "table" and settings or {}
end

-- String value of `key` in the vault's .vscode/settings.json, where Foam's
-- settings live, or nil. VS Code allows comments there, so the value is found
-- rather than decoded.
local function vscode_setting(v, key)
  local settings = fs.read(v.root .. "/.vscode/settings.json")
  return settings and settings:match('"' .. (key:gsub("%.", "%%.")) .. '"%s*:%s*"([^"]*)"')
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

-- Links on one line, each { target, subpath, markdown, reference, start, stop }
-- with the byte span it covers. `defs` maps normalized labels to definition
-- destinations for reference links. Recognised, in order, each masked out of
-- the line before the next is looked for: code spans (no links), `[[wikilinks]]`
-- and `![[embeds]]`, inline `[text](dest)` and `![alt](dest)`, full and
-- collapsed references `[text][label]` and `[label][]`, and shortcut references
-- `[label]`. Masking wikilinks keeps Foam's generated definitions for them
-- from counting twice.
local function scan_line(line, defs)
  local links = {}
  local function add_markdown(dest, start, stop, reference)
    local target, subpath = parse_destination(dest)
    if target then
      links[#links + 1] = {
        target = target,
        subpath = subpath,
        markdown = true,
        reference = reference,
        start = start,
        stop = stop,
      }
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
      add_markdown(dest, start, stop, true)
    end
  end
  text = text:gsub("%[[^%[%]]*%]%[[^%[%]]*%]", masked)

  for start, label, stop in text:gmatch("()%[([^%[%]]+)%]()") do
    -- Followed by `:` it is a definition; by a masked `(...)`, an inline link.
    local after = text:sub(stop, stop)
    local dest = after ~= ":" and after ~= "\1" and defs[normalize_label(label)]
    if dest then
      add_markdown(dest, start, stop, true)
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

-- Foam's identifier for `rel`: the fewest trailing path segments, without
-- `.md`, that no other file ends with.
local function identifier(v, rel)
  local name = rel:gsub("%.[mM][dD]$", "")
  local segments = {}
  for segment in name:gmatch("[^/]+") do
    segments[#segments + 1] = segment
  end
  local others = v.by_name[basename(link_key(rel))] or {}
  for count = 1, #segments do
    local candidate = table.concat(segments, "/", #segments - count + 1)
    local key = candidate:lower()
    local suffix = "/" .. key
    local shared = false
    for _, other in ipairs(others) do
      local other_key = link_key(other)
      if other ~= rel and (other_key == key or other_key:sub(-#suffix) == suffix) then
        shared = true
        break
      end
    end
    if not shared then
      return candidate
    end
  end
  return name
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

-- Foam templates -----------------------------------------------------------

-- Foam's built-in template, used when the workspace has no new-note.md.
local NEW_NOTE_TEMPLATE = "# ${FOAM_TITLE}\n\n${FOAM_SELECTED_TEXT}"
local DEFAULT_DATE_FORMAT = "YYYY-MM-DDTHH:mm:ssZ"
local DAY_NAMES = { "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" }
local MONTH_NAMES = {
  "January", "February", "March", "April", "May", "June",
  "July", "August", "September", "October", "November", "December",
}

-- Days from 1970-01-01 to a Gregorian date (Howard Hinnant's days_from_civil).
local function days_from_civil(year, month, day)
  if month <= 2 then
    year = year - 1
  end
  local era = math.floor(year / 400)
  local year_of_era = year - era * 400
  local day_of_year = math.floor((153 * ((month + 9) % 12) + 2) / 5) + day - 1
  local day_of_era = year_of_era * 365 + math.floor(year_of_era / 4)
    - math.floor(year_of_era / 100) + day_of_year
  return era * 146097 + day_of_era - 719468
end

-- Year, month and day of a count of days from 1970-01-01 (Hinnant's
-- civil_from_days).
local function civil_from_days(days)
  days = days + 719468
  local era = math.floor(days / 146097)
  local day_of_era = days - era * 146097
  local year_of_era = math.floor((day_of_era - math.floor(day_of_era / 1460)
    + math.floor(day_of_era / 36524) - math.floor(day_of_era / 146096)) / 365)
  local day_of_year = day_of_era
    - (365 * year_of_era + math.floor(year_of_era / 4) - math.floor(year_of_era / 100))
  local shifted_month = math.floor((5 * day_of_year + 2) / 153)
  local day = day_of_year - math.floor((153 * shifted_month + 2) / 5) + 1
  local month = shifted_month < 10 and shifted_month + 3 or shifted_month - 9
  local year = year_of_era + era * 400 + (month <= 2 and 1 or 0)
  return year, month, day
end

-- A local time `seconds` after 1970-01-01 00:00 local time, at a UTC offset
-- of `offset` minutes.
local function time_at(seconds, offset)
  local days = math.floor(seconds / 86400)
  local of_day = seconds - days * 86400
  local year, month, day = civil_from_days(days)
  return {
    unix = seconds - offset * 60,
    year = year, month = month, day = day,
    hour = math.floor(of_day / 3600),
    minute = math.floor(of_day % 3600 / 60),
    second = of_day % 60,
    days = days,
    weekday = (days + 4) % 7, -- 0 is Sunday; 1970-01-01 was a Thursday
    offset = offset,
  }
end

local function local_seconds(t)
  return t.days * 86400 + t.hour * 3600 + t.minute * 60 + t.second
end

-- The local date and time, read once so every variable in a note agrees. The
-- sandbox's os.date has no weekday number or UTC offset, so both are derived.
local function local_time()
  local unix = os.time()
  local fields = {}
  for n in os.date("%Y %m %d %H %M %S"):gmatch("%d+") do
    fields[#fields + 1] = tonumber(n)
  end
  local year, month, day, hour, minute, second = unpack(fields)
  local seconds = days_from_civil(year, month, day) * 86400 + hour * 3600 + minute * 60 + second
  return time_at(seconds, math.floor((seconds - unix) / 60 + 0.5))
end

-- `t` moved by `amount` of `unit`: "y", "q", "M" (months, clamping the day to
-- the month's length), "w", "d", "h", "m" (minutes) or "s". The UTC offset
-- stays as it is.
local function shift_time(t, amount, unit)
  if unit == "y" or unit == "q" or unit == "M" then
    local months = t.year * 12 + t.month - 1 + amount * (unit == "y" and 12 or unit == "q" and 3 or 1)
    local year, month = math.floor(months / 12), months % 12 + 1
    local next_year, next_month = math.floor((months + 1) / 12), (months + 1) % 12 + 1
    local length = days_from_civil(next_year, next_month, 1) - days_from_civil(year, month, 1)
    local days = days_from_civil(year, month, math.min(t.day, length))
    return time_at(days * 86400 + local_seconds(t) - t.days * 86400, t.offset)
  end
  local seconds = ({ w = 604800, d = 86400, h = 3600, m = 60, s = 1 })[unit]
  return time_at(local_seconds(t) + amount * seconds, t.offset)
end

-- ISO 8601 week number and week-numbering year: the week of the Thursday in
-- the same Monday-to-Sunday week.
local function iso_week(t)
  local thursday = t.days + 3 - (t.weekday + 6) % 7
  local year = t.year
  if thursday < days_from_civil(year, 1, 1) then
    year = year - 1
  elseif thursday >= days_from_civil(year + 1, 1, 1) then
    year = year + 1
  end
  return math.floor((thursday - days_from_civil(year, 1, 1)) / 7) + 1, year
end

local function format_offset(minutes, separator)
  local sign = minutes < 0 and "-" or "+"
  minutes = math.abs(minutes)
  return string.format("%s%02d%s%02d", sign, math.floor(minutes / 60), separator, minutes % 60)
end

-- dayjs format tokens FOAM_DATE_FORMAT understands, longer ones first.
local DAYJS_TOKENS = {
  "YYYY", "YY", "MMMM", "MMM", "MM", "M", "DD", "Do", "D", "dddd", "ddd", "dd", "d",
  "HH", "H", "hh", "h", "mm", "m", "ss", "s", "SSS", "A", "a", "ZZ", "Z", "X", "x",
  "WW", "W", "Q",
}

local function ordinal(n)
  local tens, ones = n % 100, n % 10
  local suffix = (tens >= 11 and tens <= 13) and "th"
    or ({ "st", "nd", "rd" })[ones] or "th"
  return n .. suffix
end

-- Formats `t` with a dayjs format string; `[text]` is copied as is.
local function dayjs_format(format, t)
  local hour12 = (t.hour + 11) % 12 + 1
  local week = iso_week(t)
  local day_name = DAY_NAMES[t.weekday + 1]
  local values = {
    YYYY = tostring(t.year), YY = string.format("%02d", t.year % 100),
    MMMM = MONTH_NAMES[t.month], MMM = MONTH_NAMES[t.month]:sub(1, 3),
    MM = string.format("%02d", t.month), M = tostring(t.month),
    DD = string.format("%02d", t.day), Do = ordinal(t.day), D = tostring(t.day),
    dddd = day_name, ddd = day_name:sub(1, 3), dd = day_name:sub(1, 2), d = tostring(t.weekday),
    HH = string.format("%02d", t.hour), H = tostring(t.hour),
    hh = string.format("%02d", hour12), h = tostring(hour12),
    mm = string.format("%02d", t.minute), m = tostring(t.minute),
    ss = string.format("%02d", t.second), s = tostring(t.second), SSS = "000",
    A = t.hour < 12 and "AM" or "PM", a = t.hour < 12 and "am" or "pm",
    ZZ = format_offset(t.offset, ""), Z = format_offset(t.offset, ":"),
    X = tostring(t.unix), x = tostring(t.unix) .. "000",
    WW = string.format("%02d", week), W = tostring(week),
    Q = tostring(math.floor((t.month - 1) / 3) + 1),
  }
  local out, pos = {}, 1
  while pos <= #format do
    local literal = format:match("^%[([^%]]*)%]", pos)
    if literal then
      out[#out + 1] = literal
      pos = pos + #literal + 2
    else
      local token = nil
      for _, candidate in ipairs(DAYJS_TOKENS) do
        if format:sub(pos, pos + #candidate - 1) == candidate then
          token = candidate
          break
        end
      end
      out[#out + 1] = token and values[token] or format:sub(pos, pos)
      pos = pos + (token and #token or 1)
    end
  end
  return table.concat(out)
end

-- Renders VS Code snippet syntax, as Foam does by inserting a template as a
-- snippet: `$name`, `${name}` and `${name:default}` through `lookup(name,
-- default)`, which returns nil for unknown names; `${1:text}` as its text,
-- `${1|a,b|}` as its first choice, and `$1`, `${1}` and transforms
-- (`${name/re/fmt/}`, rendered as the plain value) without one. An unknown
-- variable renders as its default, else its name; an empty one as its default.
-- `\$`, `\}` and `\\` escape.
local function render_snippet(text, lookup)
  local pos = 1
  local render

  local function variable(name, default)
    local value = lookup(name, default)
    if value == nil then
      return default or name
    elseif value == "" and default then
      return default
    end
    return value
  end

  -- `${` was just read; returns the rendered construct, or nil to read the
  -- `$` as text.
  local function braced()
    local number = text:match("^%d+", pos)
    local name = not number and text:match("^[_%a][_%w]*", pos)
    if not (number or name) then
      return nil
    end
    pos = pos + #(number or name)
    local c = text:sub(pos, pos)
    if c == "}" then
      pos = pos + 1
      return number and "" or variable(name)
    elseif c == ":" then
      pos = pos + 1
      local default, closed = render(true)
      if not closed then
        return nil
      end
      pos = pos + 1
      return number and default or variable(name, default)
    elseif c == "|" and number then
      local choices = text:match("^|(.-[^\\])|}", pos)
      if not choices then
        return nil
      end
      pos = pos + #choices + 3
      return ((choices:match("^(.-[^\\]),") or choices):gsub("\\(.)", "%1"))
    elseif c == "/" and name then
      local close = text:find("}", pos, true)
      if not close then
        return nil
      end
      pos = close + 1
      return variable(name)
    end
    return nil
  end

  -- Renders until the end of the text, or with `in_braces` until an
  -- unescaped `}`; returns the text and whether it stopped at a `}`.
  render = function(in_braces)
    local out = {}
    while pos <= #text do
      local c = text:sub(pos, pos)
      if c == "\\" and text:sub(pos + 1, pos + 1):match("[%$}\\]") then
        out[#out + 1] = text:sub(pos + 1, pos + 1)
        pos = pos + 2
      elseif c == "}" and in_braces then
        return table.concat(out), true
      elseif c == "$" then
        local start = pos
        pos = pos + 1
        local number = text:match("^%d+", pos)
        local name = not number and text:match("^[_%a][_%w]*", pos)
        local rendered = nil
        if number or name then
          pos = pos + #(number or name)
          rendered = number and "" or variable(name)
        elseif text:sub(pos, pos) == "{" then
          pos = pos + 1
          rendered = braced()
        end
        if rendered == nil then
          pos = start + 1
          rendered = "$"
        end
        out[#out + 1] = rendered
      else
        local stop = text:find(in_braces and "[\\%$}]" or "[\\%$]", pos + 1) or (#text + 1)
        out[#out + 1] = text:sub(pos, stop - 1)
        pos = stop
      end
    end
    return table.concat(out), false
  end

  return (render(false))
end

-- Splits Foam's `foam_template` metadata (filepath, name, description) off a
-- rendered template: the whole frontmatter block goes when it holds nothing
-- else, otherwise only the `foam_template` lines. Returns the metadata and
-- the note content.
local function split_foam_template(text)
  local metadata = {}
  local first_break = text:find("\n", 1, true)
  if not (first_break and text:sub(1, first_break):match("^%-%-%-%s*$")) then
    return metadata, text
  end
  local closing, after = nil, nil
  local pos = first_break + 1
  while pos <= #text do
    local line_end = text:find("\n", pos, true) or (#text + 1)
    if text:sub(pos, line_end - 1):match("^%-%-%-%s*$") then
      closing, after = pos, line_end + 1
      break
    end
    pos = line_end + 1
  end
  if not closing then
    return metadata, text
  end

  local kept, keys, found, in_foam = {}, 0, false, false
  for line in text:sub(first_break + 1, closing - 1):gmatch("([^\n]*)\n") do
    local key = line:match("^([%w_%-]+)%s*:")
    if key then
      keys = keys + 1
      in_foam = key == "foam_template"
      found = found or in_foam
    end
    local attribute, value = line:match("^%s+([%w_]+)%s*:%s*(.-)%s*$")
    if in_foam and attribute then
      local single = value:match("^'(.*)'$")
      metadata[attribute] = single and single:gsub("''", "'") or value:match('^"(.*)"$') or value
    elseif not (in_foam and key) then
      in_foam = in_foam and line:match("^%s") ~= nil
      kept[#kept + 1] = line
    end
  end
  if not found then
    return metadata, text
  end
  if keys == 1 then
    local rest = text:sub(after)
    -- Another frontmatter block below loses the blank lines before it.
    if rest:match("^%s*%-%-%-") then
      rest = rest:gsub("^%s+", "")
    end
    return metadata, rest
  end
  return metadata, "---\n" .. table.concat(kept, "\n") .. "\n" .. text:sub(closing)
end

-- Template variables for a note titled `title`, created from `source_rel`
-- (nil for daily notes, which leaves FOAM_CURRENT_DIR unknown, as in Foam)
-- at `rel` (nil while the template's own filepath is worked out): Foam's,
-- and VS Code's that make sense outside an editor. Selection, clipboard and
-- current-line variables are empty. `extra` adds or overrides values.
local function template_lookup(v, title, source_rel, rel, t, extra)
  local source_dir = source_rel and (dirname(source_rel) or "")
  local week, week_year = iso_week(t)
  local day_name = DAY_NAMES[t.weekday + 1]
  local month_name = MONTH_NAMES[t.month]
  local values = {
    FOAM_TITLE = title,
    FOAM_TITLE_SAFE = (title:gsub("[/\\#%%&{}<>?*$!'\":@+`|=]", "-")),
    FOAM_SLUG = heading_slug(title),
    FOAM_SELECTED_TEXT = "",
    FOAM_CURRENT_DIR = source_dir and (source_dir == "" and v.root or (v.root .. "/" .. source_dir)),
    FOAM_DATE_DAY_ISO = tostring((t.weekday + 6) % 7 + 1),
    FOAM_DATE_WEEK = string.format("%02d", week),
    FOAM_DATE_WEEK_YEAR = tostring(week_year),
    CURRENT_TIMEZONE_OFFSET = format_offset(t.offset, ":"),
    WORKSPACE_NAME = v.name,
    WORKSPACE_FOLDER = v.root,
    TM_SELECTED_TEXT = "",
    TM_CURRENT_LINE = "",
    TM_CURRENT_WORD = "",
    TM_LINE_INDEX = "0",
    TM_LINE_NUMBER = "1",
    CLIPBOARD = "",
  }
  for _, prefix in ipairs({ "FOAM_DATE_", "CURRENT_" }) do
    values[prefix .. "YEAR"] = tostring(t.year)
    values[prefix .. "YEAR_SHORT"] = string.format("%02d", t.year % 100)
    values[prefix .. "MONTH"] = string.format("%02d", t.month)
    values[prefix .. "MONTH_NAME"] = month_name
    values[prefix .. "MONTH_NAME_SHORT"] = month_name:sub(1, 3)
    values[prefix .. "DATE"] = string.format("%02d", t.day)
    values[prefix .. "DAY_NAME"] = day_name
    values[prefix .. "DAY_NAME_SHORT"] = day_name:sub(1, 3)
    values[prefix .. "HOUR"] = string.format("%02d", t.hour)
    values[prefix .. "MINUTE"] = string.format("%02d", t.minute)
    values[prefix .. "SECOND"] = string.format("%02d", t.second)
    values[prefix .. "SECONDS_UNIX"] = tostring(t.unix)
  end
  if rel then
    values.TM_FILENAME = basename(rel)
    values.TM_FILENAME_BASE = basename(rel):gsub("%.[^.]*$", "")
    values.TM_DIRECTORY = v.root .. (dirname(rel) and ("/" .. dirname(rel)) or "")
    values.TM_FILEPATH = v.root .. "/" .. rel
    values.RELATIVE_FILEPATH = rel
  end
  for name, value in pairs(extra or {}) do
    values[name] = value
  end
  return function(name, default)
    if name == "FOAM_DATE_FORMAT" then
      return dayjs_format(default or DEFAULT_DATE_FORMAT, t)
    elseif name == "RANDOM" then
      return string.format("%06d", tonumber(crypto.random_bytes(3), 16) % 1000000)
    elseif name == "RANDOM_HEX" then
      return crypto.random_bytes(3)
    elseif name == "UUID" then
      return crypto.uuid()
    end
    return values[name]
  end
end

-- Foam's templates folder: `foam.templates.folder` from .vscode/settings.json,
-- else .foam/templates, from the vault root.
local function foam_templates_dir(v)
  local folder = vscode_setting(v, "foam.templates.folder")
  return v.root .. "/" .. (folder and clean_path(folder) or ".foam/templates")
end

-- Vault-relative path for a template `filepath`. As in Foam, `<>?*"|` become
-- `-`, and an absolute path is kept when inside the vault and otherwise read
-- from the vault root, like a relative one. Nil when it leaves the vault.
local function template_path(v, filepath)
  local path = normalize((filepath:gsub('[<>?*"|]', "-")))
  path = clean_path(relative(v, path) or path)
  if path == "" then
    return nil
  end
  return path
end

-- A note from Foam template `name` (`new-note` or `daily-note`) in the
-- templates folder, else from `builtin`: { rel, content, warning }, or nil and
-- a message. The template's `filepath` gives the path, else `fallback_rel`.
-- `title`, `source_rel`, `t` and `extra` are as for template_lookup.
local function foam_template_note(v, name, builtin, title, source_rel, fallback_rel, t, extra)
  local dir = foam_templates_dir(v)
  local warning = fs.exists(dir .. "/" .. name .. ".js")
    and (name .. ".js templates are not supported") or nil
  local template = fs.read(dir .. "/" .. name .. ".md") or builtin
  local rel = fallback_rel
  local metadata = split_foam_template(render_snippet(template, template_lookup(v, title, source_rel, nil, t, extra)))
  if metadata.filepath and metadata.filepath ~= "" then
    rel = template_path(v, metadata.filepath)
    if not rel then
      return nil, "the template's filepath " .. metadata.filepath .. " is outside the vault"
    end
  end
  local _, content = split_foam_template(render_snippet(template, template_lookup(v, title, source_rel, rel, t, extra)))
  return { rel = rel, content = content, warning = warning }
end

-- The note Foam creates for an unresolved `link`, from new-note.md; its title
-- is `link.title`, else the link target without `.md`. See foam_template_note.
local function foam_note(v, link, source_rel, fallback_rel)
  local title = link.title or link.target:gsub("%.[mM][dD]$", "")
  return foam_template_note(v, "new-note", NEW_NOTE_TEMPLATE, title, source_rel, fallback_rel, local_time())
end

-- Daily notes --------------------------------------------------------------

local DAILY_FORMAT = "YYYY-MM-DD"
-- How far back FOAM_PREVIOUS_DAILY_NOTE looks for an earlier daily note.
local PREVIOUS_DAILY_NOTE_DAYS = 3660

-- Foam's daily note for the day of `t`: from daily-note.md, else a `# date`
-- heading, at the template's `filepath`, else journal/YYYY-MM-DD.md. The
-- title is the date as YYYY-MM-DD. FOAM_PREVIOUS_DAILY_NOTE names the latest
-- earlier daily note, found by working out the template's path for each
-- earlier day, or is empty when there is none.
local function foam_daily_note(v, t)
  local function title_of(day)
    return dayjs_format(DAILY_FORMAT, day)
  end
  local title = title_of(t)
  local extra = nil
  local template = fs.read(foam_templates_dir(v) .. "/daily-note.md")
  if template and template:find("FOAM_PREVIOUS_DAILY_NOTE", 1, true) then
    local filepath = split_foam_template(template).filepath
    local previous = ""
    for back = 1, PREVIOUS_DAILY_NOTE_DAYS do
      local day = shift_time(t, -back, "d")
      local rel = "journal/" .. title_of(day) .. ".md"
      if filepath and filepath ~= "" then
        rel = template_path(v, render_snippet(filepath, template_lookup(v, title_of(day), nil, nil, day)))
      end
      if rel and v.files[rel] then
        previous = identifier(v, rel)
        break
      end
    end
    extra = { FOAM_PREVIOUS_DAILY_NOTE = previous }
  end
  return foam_template_note(v, "daily-note", "# ${FOAM_TITLE}\n", title, nil,
    "journal/" .. title .. ".md", t, extra)
end

-- Renders an Obsidian daily-note template for the day of `t`, as the Daily
-- notes plugin does: `{{date}}` and `{{title}}` become the note's name,
-- `{{time}}` the time as HH:mm, `{{date:FORMAT}}` and `{{time:FORMAT}}` the
-- day with the current time in a Moment format, optionally moved first
-- (`{{date+1d:FORMAT}}`), and `{{yesterday}}` and `{{tomorrow}}` those days'
-- names. Unknown `{{...}}` stay as they are.
local function render_obsidian_template(text, name, format, t)
  return (text:gsub("{{(.-)}}", function(inner)
    local word = trim(inner):lower()
    if word == "date" or word == "title" then
      return name
    elseif word == "time" then
      return dayjs_format("HH:mm", t)
    elseif word == "yesterday" then
      return dayjs_format(format, shift_time(t, -1, "d"))
    elseif word == "tomorrow" then
      return dayjs_format(format, shift_time(t, 1, "d"))
    end
    local kind, rest = inner:match("^%s*(%a%a%a%a)(.*)$")
    if not (kind and (kind:lower() == "date" or kind:lower() == "time")) then
      return nil
    end
    local when = t
    local amount, unit, after = rest:match("^%s*([+-]%d+)([yqmwdhsYQMWDHS])(.*)$")
    if amount then
      -- As in Moment, `M` is months and `m` minutes.
      when = shift_time(t, tonumber(amount), unit == "M" and "M" or unit:lower())
      rest = after
    end
    local custom = rest:match("^%s*:(.+)$")
    if custom then
      return dayjs_format(trim(custom), when)
    elseif trim(rest) == "" then
      return dayjs_format(format, when)
    end
    return nil
  end))
end

-- Obsidian's daily note for the day of `t`, from the Daily notes settings in
-- .obsidian/daily-notes.json: named in `format` (a Moment format, default
-- YYYY-MM-DD; slashes make folders) inside `folder`, with the note at
-- `template` (found like a link) as its content. Empty without a template.
local function obsidian_daily_note(v, t)
  local config = json_settings(v, ".obsidian/daily-notes.json")
  local format = type(config.format) == "string" and trim(config.format) ~= "" and trim(config.format) or DAILY_FORMAT
  local folder = type(config.folder) == "string" and trim(config.folder) or ""
  local name = dayjs_format(format, t)
  local rel = clean_path(folder .. "/" .. name)
  if not rel or rel == "" then
    return nil, "the daily note folder " .. folder .. " is outside the vault"
  end
  if rel:sub(-3) ~= ".md" then
    rel = rel .. ".md"
  end
  local template = type(config.template) == "string" and trim(config.template) or ""
  if template == "" then
    return { rel = rel, content = "" }
  end
  local template_rel = resolve(v, template, "")
  local content = template_rel and fs.read(v.root .. "/" .. template_rel)
  if not content then
    return { rel = rel, content = "", warning = "template " .. template .. " not found" }
  end
  return { rel = rel, content = render_obsidian_template(content, name, format, t) }
end

-- Commands -----------------------------------------------------------------

-- Folder for a note created from `source_rel`: Obsidian's "Default location
-- for new notes" (`newFileLocation` in .obsidian/app.json), else the vault
-- root, where Foam creates notes for placeholders.
local function new_note_folder(v, source_rel)
  if v.kind ~= "obsidian" then
    return ""
  end
  local config = json_settings(v, ".obsidian/app.json")
  local location = config.newFileLocation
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

-- The note following the unresolved `link` from `source_rel` creates:
-- { rel, content, warning }, or nil and a message. Foam notes come from Foam's
-- templates; Obsidian notes start empty.
local function planned_note(v, link, source_rel)
  local fallback = new_note_path(v, link, source_rel)
  if not fallback then
    return nil, "no file named " .. link.target
  end
  if v.kind == "foam" then
    return foam_note(v, link, source_rel, fallback)
  end
  return { rel = fallback, content = "" }
end

-- Creates `note` (see planned_note) and indexes it. A file already there (one
-- the index skips, say) is left as it is.
local function create_note(v, note)
  local path = v.root .. "/" .. note.rel
  if not fs.exists(path) then
    local ok, err = fs.write(path, note.content)
    if not ok then
      ttt.notify("VaulTTT: cannot create " .. note.rel .. ": " .. tostring(err), "error")
      return false
    end
    if note.warning then
      ttt.notify("VaulTTT: created " .. note.rel .. "; " .. note.warning, "warn")
    else
      ttt.notify("VaulTTT: created " .. note.rel)
    end
  end
  reindex_path(path)
  return true
end

-- Path from folder `from_dir` to vault-relative `to`, for a Markdown link.
local function relative_path(from_dir, to)
  local from, dest = {}, {}
  for segment in from_dir:gmatch("[^/]+") do
    from[#from + 1] = segment
  end
  for segment in to:gmatch("[^/]+") do
    dest[#dest + 1] = segment
  end
  local common = 0
  while common < #from and common < #dest - 1 and from[common + 1] == dest[common + 1] do
    common = common + 1
  end
  local parts = {}
  for _ = common + 1, #from do
    parts[#parts + 1] = ".."
  end
  for i = common + 1, #dest do
    parts[#parts + 1] = dest[i]
  end
  return table.concat(parts, "/")
end

-- Points `link` (from link_at) at the note created at `rel`, as Foam does
-- when a template's filepath puts a placeholder's note elsewhere: a wikilink
-- gets the note's identifier, an inline Markdown link the path from the
-- linking note. Reference links, defined on another line, are left as they
-- are; returns false for them.
local function retarget_link(v, link, source_rel, rel)
  local line = link.text
  local raw = line:sub(link.start, link.stop - 1)
  local updated
  if not link.markdown then
    local inner = raw:sub(3, -3)
    updated = "[[" .. identifier(v, rel) .. inner:sub(#inner:match("^[^#|]*") + 1) .. "]]"
  elseif link.reference then
    return false
  else
    local head, dest = raw:match("^(.*%]%()(.*)%)$")
    local path = relative_path(dirname(source_rel) or "", rel)
    if dest:match("^%s*<") then
      dest = dest:gsub("^(%s*<)[^>#]*", function(open)
        return open .. path
      end, 1)
    else
      local encoded = path:gsub("%%", "%%25"):gsub(" ", "%%20")
      dest = dest:gsub("^(%s*)[^%s#]*", function(space)
        return space .. encoded
      end, 1)
    end
    updated = head .. dest .. ")"
  end
  editor.replace(link.line_number, editor.byte_to_col(line, link.start), link.line_number,
    editor.byte_to_col(line, link.stop), updated)
  return true
end

-- The link (see scan_line) at 1-based `line_number` and rune column `col` of
-- the active buffer, with its `line_number` and line `text`, or nil.
local function link_at(line_number, col)
  local line = editor.get_line(line_number)
  local byte = editor.col_to_byte(line, col)
  for _, link in ipairs(scan_line(line, definitions(editor.buffer_lines()))) do
    if byte >= link.start and byte < link.stop then
      link.line_number, link.text = line_number, line
      return link
    end
  end
  return nil
end

-- Vault-relative path of the active file, or nil outside the indexed vault.
local function active_source()
  return relative(state.vault, normalize(editor.file_path()))
end

-- Opens what `link` (from link_at in the active file, `source`) points to,
-- creating the note when there is none.
local function follow(link, source)
  local v = state.vault
  local dest = link.target == "" and source or resolve_link(v, link, source)
  if not dest then
    local note, problem = planned_note(v, link, source)
    if not note then
      ttt.notify("VaulTTT: " .. problem, "warn")
      return
    end
    if not create_note(v, note) then
      return
    end
    dest = note.rel
    -- A note the index skips (hidden) cannot be linked to by any name.
    local reachable = v.files[dest] ~= nil
    if reachable and resolve_link(v, link, source) ~= dest and not retarget_link(v, link, source, dest) then
      ttt.notify("VaulTTT: created " .. dest .. "; update the reference definition to link to it", "warn")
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

local function follow_link()
  local source = active_source()
  if not source then
    ttt.notify("VaulTTT: the active file is not in an indexed vault", "warn")
    return
  end
  local cursor = editor.cursor()
  local link = link_at(cursor.line, cursor.col)
  if not link then
    ttt.notify("VaulTTT: no link under the cursor", "warn")
    return
  end
  follow(link, source)
end

-- Right-click menu: Follow Link on a link in a vault note.
local function context_menu(line_number, col)
  local source = active_source()
  local link = source and link_at(line_number, col)
  if not link then
    return {}
  end
  return {
    { label = "Follow Link", on_select = function()
      follow(link, source)
    end },
  }
end

-- Opens the daily note `days` from today, creating it when there is none.
local function open_daily_note(days)
  local v = state.vault
  if not v then
    ttt.notify("VaulTTT: open a note inside a vault first", "warn")
    return
  end
  local t = shift_time(local_time(), days, "d")
  local note, problem
  if v.kind == "foam" then
    note, problem = foam_daily_note(v, t)
  else
    note, problem = obsidian_daily_note(v, t)
  end
  if not note then
    ttt.notify("VaulTTT: " .. problem, "warn")
    return
  end
  if create_note(v, note) then
    open_location(v, note.rel)
  end
end

-- Inserting links ----------------------------------------------------------

local function encode_path(path)
  return (path:gsub("%%", "%%25"):gsub(" ", "%%20"))
end

-- How the vault writes new links: { markdown, style }. Foam reads
-- `foam.completion.linkFormat`; Obsidian vaults "Use [[Wikilinks]]"
-- (`useMarkdownLinks`) and "New link format" (`newLinkFormat`: shortest,
-- relative or absolute) from .obsidian/app.json.
local function link_style(v)
  if v.kind == "foam" then
    return { markdown = vscode_setting(v, "foam.completion.linkFormat") == "link", style = "foam" }
  end
  local config = json_settings(v, ".obsidian/app.json")
  local style = config.newLinkFormat
  if style ~= "relative" and style ~= "absolute" then
    style = "shortest"
  end
  return { markdown = config.useMarkdownLinks == true, style = style }
end

-- The path a new link from `source_rel` names the note at `rel` by, with
-- `.md`: Foam's identifier (the folder's name for an index.md or README.md
-- it opens), the path from the linking note (relative), from the vault root
-- (absolute), or the name alone when no other file has it, else the path from
-- the vault root (shortest). Markdown links in Foam are relative.
local function link_path(v, source_rel, rel, style)
  local source_dir = dirname(source_rel) or ""
  if style.style == "relative" or (style.style == "foam" and style.markdown) then
    return relative_path(source_dir, rel)
  elseif style.style == "absolute" then
    return rel
  elseif style.style == "foam" then
    local folder = dirname(rel)
    local name = basename(rel):lower()
    if folder and (name == "index.md" or name == "readme.md")
      and resolve(v, basename(folder), source_rel) == rel then
      return basename(folder)
    end
    return identifier(v, rel) .. ".md"
  end
  local same_name = v.by_name[basename(link_key(rel))]
  return (same_name and #same_name == 1) and basename(rel) or rel
end

-- Text of a new link from `source_rel` to the note at `rel`, written as the
-- vault writes links (see link_style), with `label` as its text when given.
-- A wikilink only shows `label` (`[[name|label]]`) when it differs from the
-- name. A link that would not resolve to `rel` names it from the vault root.
local function format_link(v, source_rel, rel, label)
  local style = link_style(v)
  local path = link_path(v, source_rel, rel, style)
  local target = style.markdown and path or path:gsub("%.[mM][dD]$", "")
  if resolve_link(v, { target = target, markdown = style.markdown }, source_rel) ~= rel then
    path = "/" .. rel
    target = style.markdown and path or path:gsub("%.[mM][dD]$", "")
  end
  if style.markdown then
    return "[" .. (label or basename(rel):gsub("%.[mM][dD]$", "")) .. "](" .. encode_path(target) .. ")"
  end
  return "[[" .. target .. ((label and label ~= target) and ("|" .. label) or "") .. "]]"
end

-- Puts `text` in place of the selection `selection` (from editor.selection),
-- or at `cursor` without one, and moves the cursor after it.
local function insert_text(text, selection, cursor)
  local line, col = cursor.line, cursor.col
  if selection.active then
    line, col = selection.start_line, selection.start_col
    editor.replace(line, col, selection.end_line, selection.end_col, text)
  else
    editor.insert(line, col, text)
  end
  editor.set_cursor(line, col + editor.byte_to_col(text, #text + 1) - 1)
end

-- Selected text when the selection is on one line: "" without a selection,
-- nil when it spans lines.
local function one_line_selection(selection)
  if not selection.active then
    return ""
  end
  if selection.start_line ~= selection.end_line then
    return nil
  end
  return editor.selection_text()
end

-- How well `rel` matches the lowercase `query`, lower being better, or nil:
-- inside the note's name first, then inside its path, then the query's
-- characters in order anywhere in the path, tighter spans first.
local function match_score(rel, query)
  local path = display_name(rel):lower()
  local at = basename(path):find(query, 1, true)
  if at then
    return at
  end
  at = path:find(query, 1, true)
  if at then
    return 1000 + at
  end
  local first, pos = nil, 0
  for i = 1, #query do
    pos = path:find(query:sub(i, i), pos + 1, true)
    if not pos then
      return nil
    end
    first = first or pos
  end
  return 2000 + pos - first
end

-- Vault notes matching `query` (see match_score), best first, at most `limit`.
local function matching_notes(v, query, limit)
  local query_lower = trim(query):lower()
  local matches = {}
  for rel, file in pairs(v.files) do
    if file.is_note then
      local score = query_lower == "" and 0 or match_score(rel, query_lower)
      if score then
        matches[#matches + 1] = { rel = rel, score = score }
      end
    end
  end
  table.sort(matches, function(a, b)
    if a.score ~= b.score then
      return a.score < b.score
    end
    if #a.rel ~= #b.rel then
      return #a.rel < #b.rel
    end
    return a.rel < b.rel
  end)
  local notes = {}
  for i = 1, math.min(limit, #matches) do
    notes[i] = matches[i].rel
  end
  return notes
end

local PICKER_LIMIT = 100

-- Insert Link: picks a note in a dialog and links to it at the cursor. A
-- selection on one line becomes the link's text. Enter in the search box
-- takes the best match, or with none links to the typed name (following that
-- link creates the note).
local function insert_link()
  local v = state.vault
  local source = active_source()
  if not source then
    ttt.notify("VaulTTT: the active file is not in an indexed vault", "warn")
    return
  end
  local selection, cursor = editor.selection(), editor.cursor()
  local label = one_line_selection(selection)
  if not label then
    ttt.notify("VaulTTT: select text on one line to use it as the link's text", "warn")
    return
  end
  if label == "" then
    label = nil
  end
  local query, matches = "", matching_notes(v, "", PICKER_LIMIT)

  local function choose(rel)
    ttt.close_dialog()
    insert_text(format_link(v, source, rel, label), selection, cursor)
  end

  local function choose_name(name)
    ttt.close_dialog()
    local style = link_style(v)
    local text
    if style.markdown then
      text = "[" .. (label or name) .. "](" .. encode_path(name .. ".md") .. ")"
    else
      text = "[[" .. name .. ((label and label ~= name) and ("|" .. label) or "") .. "]]"
    end
    insert_text(text, selection, cursor)
  end

  ttt.open_dialog({
    title = "Insert Link",
    width = 70,
    height = 16,
    render = function(panel)
      panel:input({
        placeholder = "Search notes",
        autofocus = true,
        on_change = function(text)
          query = text
          matches = matching_notes(v, text, PICKER_LIMIT)
          panel:redraw()
        end,
        on_submit = function()
          if matches[1] then
            choose(matches[1])
          elseif trim(query) ~= "" then
            choose_name(trim(query))
          end
        end,
      })
      local items = {}
      for i, rel in ipairs(matches) do
        items[i] = { id = rel, label = display_name(rel) }
      end
      if #items == 0 and trim(query) ~= "" then
        panel:label({ text = "No note matches; Enter links to \"" .. trim(query) .. "\"", style = "muted" })
      end
      panel:list({
        items = items,
        on_command = function(command, node)
          if command == "activate" then
            choose(node.id)
          end
        end,
      })
    end,
  })
end

-- Characters a note's file name cannot hold, in Obsidian and in links.
local UNSAFE_NAME_CHARACTERS = '[\\/:*?"<>|#%^%[%]]'

-- New Note from Selection: the selected text (on one line) becomes a note's
-- title and is replaced by a link to the note, which is created as following
-- an unresolved link would, or found when one has that name already. The
-- cursor stays in the current note.
local function new_note_from_selection()
  local v = state.vault
  local source = active_source()
  if not source then
    ttt.notify("VaulTTT: the active file is not in an indexed vault", "warn")
    return
  end
  local selection, cursor = editor.selection(), editor.cursor()
  local selected = one_line_selection(selection) or ""
  local title = trim(selected)
  if title == "" then
    ttt.notify("VaulTTT: select the new note's title on one line", "warn")
    return
  end
  local link = { target = (title:gsub(UNSAFE_NAME_CHARACTERS, "-")), subpath = "", title = title }
  local rel = resolve_link(v, link, source)
  if not rel then
    local note, problem = planned_note(v, link, source)
    if not (note and create_note(v, note)) then
      if problem then
        ttt.notify("VaulTTT: " .. problem, "warn")
      end
      return
    end
    rel = note.rel
  end
  -- Spaces selected around the title stay around the link.
  local before, after = selected:match("^(%s*)"), selected:match("(%s*)$")
  insert_text(before .. format_link(v, source, rel, title) .. after, selection, cursor)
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
    { id = "vaulttt.insertLink", title = "Insert Link", handler = insert_link },
    { id = "vaulttt.newNoteFromSelection", title = "New Note from Selection", handler = new_note_from_selection },
    { id = "vaulttt.dailyNote", title = "Open Today's Daily Note", handler = function()
      open_daily_note(0)
    end },
    { id = "vaulttt.dailyNoteYesterday", title = "Open Yesterday's Daily Note", handler = function()
      open_daily_note(-1)
    end },
    { id = "vaulttt.dailyNoteTomorrow", title = "Open Tomorrow's Daily Note", handler = function()
      open_daily_note(1)
    end },
  },
  keybindings = {
    { key = "ctrl+k w", command = "vaulttt.insertLink" },
    { key = "ctrl+k n", command = "vaulttt.newNoteFromSelection" },
    { key = "ctrl+k g", command = "vaulttt.followLink" },
    { key = "ctrl+k v", command = "vaulttt.showPanel" },
    { key = "ctrl+k d", command = "vaulttt.dailyNote" },
  },
})

events.on("tab.change", on_active)
events.on("file.save", reindex_path)
editor.register_context_menu(context_menu)

-- tab.change does not fire again after Plugins: Reload, so pick up the
-- active file directly.
on_active(editor.file_path())
