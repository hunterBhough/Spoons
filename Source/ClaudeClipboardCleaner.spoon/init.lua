--- === ClaudeClipboardCleaner ===
---
--- Fixes Claude Code copy/paste: when iTerm2 (or any terminal) soft-wraps long
--- lines, copying inserts hard newlines at wrap boundaries. This Spoon cleans
--- clipboard text by joining those spurious newlines while preserving
--- intentional structure (lists, paragraphs, code blocks, Claude Code tool
--- output, etc.).
---
--- Download: https://github.com/Hammerspoon/Spoons/raw/master/Spoons/ClaudeClipboardCleaner.spoon.zip

local obj = {}
obj.__index = obj

-- Metadata
obj.name = "ClaudeClipboardCleaner"
obj.version = "1.0.0"
obj.author = "Hunter Hough <hunter@hough.ink>"
obj.license = "MIT"
obj.homepage = "https://github.com/hunterBhough/ClaudeClipboardCleaner.spoon"

--- ClaudeClipboardCleaner.preset
--- Variable
--- Active rule preset. "claudeCode" (default) or "general".
obj.preset = "claudeCode"

--- ClaudeClipboardCleaner.debug
--- Variable
--- When true, write dirty/cleaned text to debugPath. Default false.
obj.debug = false

--- ClaudeClipboardCleaner.debugPath
--- Variable
--- Directory for debug output. Default "~/clipboard_debug".
obj.debugPath = "~/clipboard_debug"

--- ClaudeClipboardCleaner.extraRules
--- Variable
--- Additional rules appended after preset rules. Default {}.
obj.extraRules = {}

--------------------------------------------------------------------------------
-- Box-drawing character sets
--------------------------------------------------------------------------------

local BOX_CHARS = {
    "─", "═", "┬", "┴", "┼", "┤", "├",
    "╔", "╗", "╚", "╝", "╠", "╣", "╦", "╩", "╬",
    "╭", "╮", "╰", "╯", "┌", "┐", "└", "┘", "│", "║",
}

--------------------------------------------------------------------------------
-- Stage 1: strip(text) → lines[], metadata[]
--
-- Remove terminal padding and box-drawing chrome. Track whether each line
-- was inside a box region so the join stage can preserve structure.
--------------------------------------------------------------------------------

local function strip(text)
    text = text:gsub("[ \t]+\n", "\n"):gsub("[ \t]+$", "")

    local raw_lines = {}
    for line in (text .. "\n"):gmatch("(.-)\n") do
        table.insert(raw_lines, line)
    end

    local lines = {}
    local metadata = {}
    local in_box = false

    for _, line in ipairs(raw_lines) do
        local l = line

        local is_top = l:match("^%s*╭") or l:match("^%s*┌") or l:match("^%s*╔")
        local is_bottom = l:match("^%s*╰") or l:match("^%s*└") or l:match("^%s*╚")
        if is_top then in_box = true end

        -- Strip leading/trailing box-drawing borders
        l = l:gsub("%s*│%s*$", "")
        l = l:gsub("%s*║%s*$", "")
        l = l:gsub("^│ ?", "")
        l = l:gsub("^║ ?", "")
        l = l:gsub("%s+$", "")

        -- Check if line is border-only (nothing left after removing box chars)
        local test = l
        for _, ch in ipairs(BOX_CHARS) do
            test = test:gsub(ch, "")
        end
        test = test:gsub(" ", "")

        if test == "" and l ~= "" then
            -- Silently drop border-only lines
        else
            -- Convert remaining interior │ to pipe separators, then
            -- trim outer pipes left over from border conversion
            l = l:gsub("%s*│%s*", " | ")
            l = l:gsub("^%s*|%s*", "")
            l = l:gsub("%s*|%s*$", "")
            table.insert(lines, l)
            table.insert(metadata, { in_box = in_box })
        end

        if is_bottom then in_box = false end
    end

    return lines, metadata
end

--------------------------------------------------------------------------------
-- Stage 2: annotate(lines, metadata) → metadata[]
--
-- Walk lines and enrich metadata with region state.
-- Currently tracks Claude Code tool-output blocks (⎿ ... ● / blank).
--------------------------------------------------------------------------------

local function annotate(lines, metadata)
    local in_tool_output = false

    for i, line in ipairs(lines) do
        if line:match("^%s*⎿") then
            in_tool_output = true
        elseif line:match("^%s*●") or line == "" then
            in_tool_output = false
        end
        metadata[i].in_tool_output = in_tool_output
    end

    return metadata
end

--------------------------------------------------------------------------------
-- Rule definitions
--
-- Each rule has a name (for debugging) and a match(ctx) predicate.
-- ctx fields: line, next, meta, next_meta
-- First matching rule → keep newline. No match → join with space.
--------------------------------------------------------------------------------

local CORE = {
    { name = "blank",
      match = function(ctx) return ctx.line == "" or ctx.next == "" end },
    { name = "in_box",
      match = function(ctx) return ctx.meta.in_box and ctx.next_meta.in_box end },
    { name = "indented",
      match = function(ctx) return ctx.line:match("^  ") and ctx.next:match("^  ") end },
    { name = "table_row",
      match = function(ctx) return ctx.line:find("|") or ctx.next:find("|") end },
    { name = "separator",
      match = function(ctx) return ctx.line:match("^%-%-%-") or ctx.next:match("^%-%-%-") end },
    { name = "sentence_end",
      match = function(ctx) return ctx.line:match("[.!?]%s*$") end },
    { name = "colon_end",
      match = function(ctx) return ctx.line:match(":%s*$") end },
}

local MARKDOWN = {
    { name = "list_item",
      match = function(ctx) return ctx.next:match("^%s*[-*+•]%s") or ctx.next:match("^%s*%d+[.)]%s") end },
    { name = "heading",
      match = function(ctx) return ctx.line:match("^#") or ctx.next:match("^#") end },
    { name = "code_fence",
      match = function(ctx) return ctx.line:match("```") or ctx.next:match("^%s*```") end },
    { name = "blockquote",
      match = function(ctx) return ctx.next:match("^%s*>") end },
}

local CLAUDE_CODE = {
    { name = "tool_call",
      match = function(ctx) return ctx.line:match("^%s*●") end },
    { name = "tool_output_start",
      match = function(ctx) return ctx.next:match("^%s*⎿") end },
    { name = "in_tool_output",
      match = function(ctx) return ctx.meta.in_tool_output end },
}

local presets = {
    general    = { CORE, MARKDOWN },
    claudeCode = { CORE, MARKDOWN, CLAUDE_CODE },
}

--------------------------------------------------------------------------------
-- Stage 3: join(lines, metadata, rules) → string
--
-- Walk consecutive line pairs. First matching rule keeps the newline;
-- no match joins with a space. Final pass collapses double-spaces from joins.
--------------------------------------------------------------------------------

local function join(lines, metadata, rules)
    local result = {}

    for i, line in ipairs(lines) do
        table.insert(result, line)

        if i < #lines then
            local ctx = {
                line = line,
                next = lines[i + 1],
                meta = metadata[i],
                next_meta = metadata[i + 1],
            }

            local keep = false
            for _, rule in ipairs(rules) do
                if rule.match(ctx) then
                    keep = true
                    break
                end
            end

            table.insert(result, keep and "\n" or " ")
        end
    end

    local out = table.concat(result)
    out = out:gsub("(%S)  +", "%1 ")
    return out
end

--------------------------------------------------------------------------------
-- Build flat rule list from preset + extras
--------------------------------------------------------------------------------

local function build_rules(preset_name, extra)
    local groups = presets[preset_name] or presets.claudeCode
    local rules = {}
    for _, group in ipairs(groups) do
        for _, rule in ipairs(group) do
            table.insert(rules, rule)
        end
    end
    if extra then
        for _, rule in ipairs(extra) do
            table.insert(rules, rule)
        end
    end
    return rules
end

--------------------------------------------------------------------------------
-- Public API
--------------------------------------------------------------------------------

--- ClaudeClipboardCleaner:clean(text) → string
--- Method
--- Pure function: cleans text by joining spurious newlines.
--- Returns cleaned string. No side effects.
function obj:clean(text)
    if not text or text == "" then return text end
    local lines, metadata = strip(text)
    metadata = annotate(lines, metadata)
    local rules = build_rules(self.preset, self.extraRules)
    return join(lines, metadata, rules)
end

--- ClaudeClipboardCleaner:cleanClipboard()
--- Method
--- Read clipboard, clean it, write it back, show alert.
function obj:cleanClipboard()
    local text = hs.pasteboard.getContents()
    if not text then
        hs.alert.show("Clipboard empty")
        return
    end

    if self.debug then
        local dir = self.debugPath:gsub("^~", os.getenv("HOME"))
        os.execute("mkdir -p " .. dir)
        local f = io.open(dir .. "/dirty.txt", "w")
        if f then f:write((text:gsub("\n", "⏎\n"))); f:close() end
    end

    local cleaned = self:clean(text)

    if self.debug then
        local dir = self.debugPath:gsub("^~", os.getenv("HOME"))
        local f = io.open(dir .. "/cleaned.txt", "w")
        if f then f:write(cleaned); f:close() end
    end

    hs.pasteboard.setContents(cleaned)
    hs.alert.show("Clipboard cleaned")
end

--- ClaudeClipboardCleaner:bindHotkeys(mapping)
--- Method
--- Bind hotkeys per standard Spoon convention.
--- Example: `spoon.ClaudeClipboardCleaner:bindHotkeys({ clean = {{"cmd", "alt"}, "v"} })`
function obj:bindHotkeys(mapping)
    if mapping.clean then
        hs.hotkey.bind(mapping.clean[1], mapping.clean[2], function()
            self:cleanClipboard()
        end)
    end
    return self
end

return obj
