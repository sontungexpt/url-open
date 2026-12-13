--- Ruby gem declarations in Gemfile / gems.rb.
---
--- Recognizes:
---   * `gem 'rails'`
---   * `gem "rails", "~> 8.0"`
---   * `gem("rails")`
---   * `gem ("rails", require: false)`
---   * Indented declarations inside group/source blocks.
---
--- Gem names allow ASCII letters, digits, periods, hyphens and underscores.
--- At least one ASCII letter is required.
--- Dynamic names, interpolated strings, and multiline declarations are skipped.

local GEM_URL = "https://rubygems.org/gems/"

-- At least one ASCII letter, surrounded by allowed gem-name characters.
local GEM_NAME_PATTERN = "([A-Za-z0-9._%-]*[A-Za-z][A-Za-z0-9._%-]*)"

-- Captures:
--   1. Opening quote
--   2. 1-based byte position of the name
--   3. Gem name
--
-- `%1` requires the closing quote to match the opening quote.
local GEM_PATTERN = "^[ \t]*gem[ \t]+([\"'])()" .. GEM_NAME_PATTERN .. "%1"

-- Parenthesized form: gem("rails")
local PAREN_GEM_PATTERN =
    "^[ \t]*gem[ \t]*%([ \t]*([\"'])()" .. GEM_NAME_PATTERN .. "%1"

---@type url-open.Parser
return {
    pattern = {
        GEM_PATTERN,
        PAREN_GEM_PATTERN,
    },

    resolve = function(_, match)
        local pos = match.captures[2]
        local name = match.captures[3]

        --- @cast pos integer
        --- @cast name string

        local col_start = pos - 1

        return {
            col_start = col_start,
            col_end = col_start + #name,
            target = GEM_URL .. name,
            kind = "url",
        }
    end,
}
