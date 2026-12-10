--- Result status passed to the completion callback.
---@alias url-open.confirm.Status "ok"|"cancelled"|"error"

--- Completion callback for `M.open()`.
---@alias url-open.confirm.DoneCallback fun(status: url-open.confirm.Status, message: string)

--- Filesystem snapshot used to detect changes between validation and open.
---@class url-open.confirm.FileSnapshot
---@field dev? number Device id from `uv.fs_stat()`.
---@field ino? number Inode/file id from `uv.fs_stat()`.
---@field size? number File size in bytes.
---@field mode? integer File mode bits.
---@field mtime_sec? number Modification time seconds.
---@field mtime_nsec? number Modification time nanoseconds.
---@field ctime_sec? number Status-change time seconds.
---@field ctime_nsec? number Status-change time nanoseconds.

--- Prompt content shown in the confirmation window.
---@class url-open.confirm.Prompt
---@field text string Main prompt body.
---@field host? string URL host to highlight, when applicable.
---@field target? string Target/path to highlight in the body.
---@field title? string Window title.
---@field warning? boolean Show warning styling.
---@field unsafe_file? boolean Offer the "open with default app" action for a risky file.
---@field default_yes boolean Default choice when Enter is pressed.

--- Common fields shared by all plan variants.
---@class url-open.confirm.PlanBase
---@field target? string URL/path the plan applies to.
---@field size? number File size in bytes, when known.
---@field reason? string Human-readable reason for the chosen action.
---@field source_kind? "url"|"file"|"directory" Kind of input being handled.
---@field identity? url-open.confirm.FileSnapshot Filesystem snapshot for revalidation.
---@field fingerprint? string Content fingerprint for revalidation.
---@field unsafe? boolean Whether the target is considered risky.
---@field binary? boolean Whether the file content is binary.
---@field prompt? url-open.confirm.Prompt Confirmation prompt to display.
---@field revalidate? fun(): url-open.confirm.Plan Recompute the plan before executing it.

--- Plan for a target that was cancelled/rejected before execution.
---@class url-open.confirm.CancelledPlan: url-open.confirm.PlanBase
---@field action "cancelled" Plan action.

--- Plan for a target that cannot be opened (invalid/unsupported/blocked).
---@class url-open.confirm.BlockedPlan: url-open.confirm.PlanBase
---@field action "blocked" Plan action.
---@field text string Text content/reason context.

--- Plan for opening a file in Neovim.
---@class url-open.confirm.BufferPlan: url-open.confirm.PlanBase
---@field action "view" Plan action.
---@field target string Local file path to open.
---@field size? number File size in bytes, when known.

--- Plan for opening a target with the system handler.
---@class url-open.confirm.SystemPlan: url-open.confirm.PlanBase
---@field action "os" Plan action.
---@field target string URL/path to pass to the system opener.
---@field source_kind "url"|"file"|"directory" Kind of target being opened.
---@field prompt url-open.confirm.Prompt Confirmation prompt to display.
---@field fallback? fun(): url-open.confirm.Plan Fallback plan when the system opener fails.

--- Union of all confirm-module plan variants.
---@alias url-open.confirm.Plan url-open.confirm.SystemPlan|url-open.confirm.BufferPlan|url-open.confirm.BlockedPlan|url-open.confirm.CancelledPlan
