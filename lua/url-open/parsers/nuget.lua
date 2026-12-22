--- NuGet parser: finds package references in MSBuild/XML project files.
---
--- Supported formats (examples):
---   <PackageReference Include="Newtonsoft.Json" Version="..." />
---   <PackageVersion Include="Newtonsoft.Json" Version="..." />
---   <PackageReference Update="Newtonsoft.Json" />
---   <package id="Newtonsoft.Json" version="..." />
---
--- Behavior:
---   - Matches package IDs in PackageReference/PackageVersion/packages.config entries.
---   - Returns the NuGet package URL.
---
--- API:
---   pattern = { ... }
---   resolve(parser, match) -> url-open.Link|nil
---
--- @module 'url-open.parsers.nuget'

local NUGET_URL = "https://www.nuget.org/packages/"

local PATTERNS = {
    '<[Pp]ackage[Rr]eference%s+[Ii]nclude="()([%w%.%-_]+)"',
    '<[Pp]ackage[Rr]eference%s+[Uu]pdate="()([%w%.%-_]+)"',
    '<[Pp]ackage[Vv]ersion%s+[Ii]nclude="()([%w%.%-_]+)"',
    '<[Pp]ackage%s+[Ii]d="()([%w%.%-_]+)"',
}

--- @type url-open.Parser
return {
    pattern = PATTERNS,

    resolve = function(_, match, line)
        local pos = match.captures[1]
        --- @cast pos integer

        local name = match.captures[2]
        --- @cast name string

        local col = pos - 1

        return {
            col_start = col,
            col_end = col + #name,
            target = NUGET_URL .. name .. "/",
            kind = "url",
        }
    end,
}
