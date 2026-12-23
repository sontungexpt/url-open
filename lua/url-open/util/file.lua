local uv = vim.uv or vim.loop

local M = {}

local DEFAULT_STAT_INTERVAL_MS = 200
local NS_PER_MS = 1e6
local FILE_MODE = 438 -- 0o666

---@class witch-colors.file.CacheEntry
---@field dev? integer Device ID.
---@field ino? integer Inode number.
---@field mtime_sec? integer Modification time in seconds.
---@field mtime_nsec? integer Modification time in nanoseconds.
---@field ctime_sec? integer Status-change time in seconds.
---@field ctime_nsec? integer Status-change time in nanoseconds.
---@field size? integer File size in bytes.
---@field stat_checked_at integer Last successful filesystem-state verification time.
---@field text string|nil Cached file content. Nil for a missing file.
---@field err string|nil Cached filesystem error. Set for negative entries.
---@field missing boolean Whether the entry represents a confirmed missing file.

---@alias witch-colors.file.ReadCallback fun(err: string|nil, text: string|nil)
---@alias witch-colors.file.RawReadCallback fun(err: string|nil, text: string|nil, stat: table|nil)

---@class witch-colors.file.ReadOptions
---@field force? boolean Bypass completed cache; an in-flight read may still be reused.
---@field single? string Deduplicate pending callbacks by caller key.
---@field stat_interval? integer Minimum interval between filesystem stat checks, in milliseconds.

---@class witch-colors.file.Waiters
---@field callbacks witch-colors.file.ReadCallback[]
---@field single table<string, boolean>

-- -----------------------------------------------------------------------------
-- State
-- -----------------------------------------------------------------------------

-- Completed filesystem reads, keyed by path.
--
-- Entries represent either:
--   - A successfully read file, including its content and stat identity.
--   - A confirmed missing file (ENOENT), represented by a negative-cache entry.
--
-- Keeping missing files here avoids repeatedly attempting to open files that
-- do not exist. Their existence is checked again after stat_interval expires.
---@type table<string, witch-colors.file.CacheEntry>
local cache = {}

-- Filesystem reads currently in progress, keyed by path.
--
-- Multiple callers requesting the same path share one filesystem operation.
-- Their callbacks are collected in a Waiters object and notified when the
-- operation completes.
---@type table<string, witch-colors.file.Waiters>
local pending = {}

-- Path-keyed caches containing data derived from file contents.
--
-- These stores are registered by consumers such as Tailwind parsers. When a
-- file's cached state changes, its corresponding entries are cleared so
-- consumers can rebuild their parsed data on the next request.
---@type table<integer, table<string, any>>
local derived_stores = {}

-- -----------------------------------------------------------------------------
-- Stat identity
-- -----------------------------------------------------------------------------

---Compare cached filesystem identity with a fresh stat result.
---
---File contents are deliberately not compared or hashed. Instead, metadata
---provides a lightweight way to determine whether the cached content may be
---outdated.
---
---The comparison includes:
--- - dev/ino: distinguish different filesystem objects.
--- - size: detect changes in file length.
--- - mtime: detect content modifications.
--- - ctime: detect filesystem metadata changes.
---
---Both timestamps include nanoseconds to reduce the chance of missing rapid
---successive modifications.
---@param entry witch-colors.file.CacheEntry
---@param stat table
---@return boolean
local function same_identity(entry, stat)
    local mtime = stat.mtime
    local ctime = stat.ctime

    return entry.dev == (stat.dev or 0)
        and entry.ino == (stat.ino or 0)
        and entry.size == stat.size
        and entry.mtime_sec == (mtime and mtime.sec or 0)
        and entry.mtime_nsec == (mtime and mtime.nsec or 0)
        and entry.ctime_sec == (ctime and ctime.sec or 0)
        and entry.ctime_nsec == (ctime and ctime.nsec or 0)
end

---Create a positive-cache entry from file content and its stat identity.
---
---The stat information must come from the same opened file descriptor used
---to read the content. This keeps the cached content and identity associated
---with the same filesystem object.
---@param text string
---@param stat table
---@return witch-colors.file.CacheEntry
local function make_entry(text, stat)
    local mtime = stat.mtime
    local ctime = stat.ctime

    return {
        dev = stat.dev or 0,
        ino = stat.ino or 0,
        size = stat.size,
        mtime_sec = mtime and mtime.sec or 0,
        mtime_nsec = mtime and mtime.nsec or 0,
        ctime_sec = ctime and ctime.sec or 0,
        ctime_nsec = ctime and ctime.nsec or 0,
        stat_checked_at = uv.hrtime(),
        text = text,
        missing = false,
    }
end

---Check whether an error indicates that the file does not exist.
---
---Only ENOENT is negative-cached. Other errors, such as permission failures,
---may be temporary and should not be treated as proof that the path is absent.
---@param err string|nil
---@return boolean
local function is_not_found(err)
    return err ~= nil and err:find("ENOENT", 1, true) ~= nil
end

---Create a negative-cache entry for a confirmed missing file.
---
---There is no filesystem identity to store for a missing path. Instead,
---stat_checked_at records when the absence was last verified.
---
---The cached error is returned to callers until the next filesystem check.
---@param err string
---@return witch-colors.file.CacheEntry
local function make_missing_entry(err)
    return {
        stat_checked_at = uv.hrtime(),
        text = nil,
        err = err,
        missing = true,
    }
end

---Get filesystem stat information.
---@param path string
---@return table|nil stat
---@return string|nil err
function M.stat(path)
    return uv.fs_stat(path)
end

-- -----------------------------------------------------------------------------
-- Derived caches
-- -----------------------------------------------------------------------------

---Register a path-keyed cache derived from filesystem content.
---
---Consumers own the values stored in these tables. This module only manages
---their invalidation when the corresponding filesystem path changes.
---
---For example, a Tailwind backend can register its parsed configuration cache:
---
---    local config_cache = {}
---    file.register_derived(config_cache)
---
---When the file module detects that a configuration file has changed,
---config_cache[path] is cleared automatically.
---@generic T
---@param store table<string, T>
---@return table<string, T>
function M.register_derived(store)
    derived_stores[#derived_stores + 1] = store
    return store
end

---Invalidate every registered derived cache for a filesystem path.
---
---Only the affected path is cleared. Other cached files and their derived
---results remain untouched.
---@param path string
local function invalidate_derived(path)
    for i = 1, #derived_stores do
        derived_stores[i][path] = nil
    end
end

-- -----------------------------------------------------------------------------
-- Cache operations
-- -----------------------------------------------------------------------------

---Update the completed cache after a filesystem read.
---
---There are three possible outcomes:
---
---1. Successful read:
---   Store the content and its filesystem identity.
---
---2. Confirmed missing file (ENOENT):
---   Store a negative-cache entry so repeated requests do not repeatedly
---   attempt to open a path that does not exist.
---
---3. Other failure:
---   Remove the completed entry. Errors other than ENOENT are not considered
---   reliable evidence that a file is permanently absent.
---
---Derived caches are invalidated only when the previously cached filesystem
---state has changed:
---
--- - First successful read or first confirmed missing result.
--- - Missing file becomes available.
--- - Existing file becomes missing.
--- - Existing file receives a different stat identity.
--- - A previously cached state becomes unreadable.
---
---Repeated ENOENT results do not repeatedly invalidate derived caches.
---@param path string
---@param text string|nil
---@param stat table|nil
---@param err string|nil
local function settle(path, text, stat, err)
    local previous = cache[path]
    local changed

    if text ~= nil and stat ~= nil then
        -- A successful read either introduces a file, replaces a negative
        -- entry, or updates an existing file's cached identity.
        if previous == nil or previous.missing then
            changed = true
        else
            changed = not same_identity(previous, stat)
        end

        cache[path] = make_entry(text, stat)
    elseif err ~= nil and is_not_found(err) then
        -- A missing entry is invalidated only when the path transitions from
        -- another state. Repeated checks of the same missing path are stable.
        changed = previous == nil or not previous.missing
        cache[path] = make_missing_entry(err)
    else
        -- Other errors do not establish that the path is missing. Discard
        -- the completed entry so a later request can try the filesystem again.
        changed = previous ~= nil
        cache[path] = nil
    end

    if changed then
        invalidate_derived(path)
    end
end

---Return a cached entry when its filesystem state is still trusted.
---
---A cached result is trusted until stat_interval expires. This avoids issuing
---a filesystem stat operation on every lookup.
---
---When verification is due:
---
--- - An unchanged existing file keeps its cached content.
--- - A still-missing file keeps its negative-cache entry.
--- - A newly created, deleted, or modified file invalidates the old entry.
---
---Returning nil means the caller must perform a fresh read.
---@param path string
---@param stat_interval integer Interval in nanoseconds.
---@return witch-colors.file.CacheEntry|nil
local function lookup(path, stat_interval)
    local entry = cache[path]
    if not entry then
        return
    end

    local now = uv.hrtime()

    -- Avoid a filesystem stat operation while the cached state is still
    -- within its trusted interval.
    if now - entry.stat_checked_at < stat_interval then
        return entry
    end

    local stat, err = uv.fs_stat(path)

    if entry.missing then
        -- A negative entry stays valid while the path still does not exist.
        -- Refresh its verification time instead of reopening the same missing
        -- path on every lookup.
        if not stat and is_not_found(err) then
            entry.stat_checked_at = now
            entry.err = err
            return entry
        end

        -- The path appeared or its state could no longer be verified.
        -- Remove the old entry so the caller can attempt a fresh read.
        settle(path, nil, stat, err)
        return
    end

    -- The existing file still has the same identity. Its cached content
    -- remains valid, so only the verification timestamp needs updating.
    if stat and same_identity(entry, stat) then
        entry.stat_checked_at = now
        return entry
    end

    -- The file disappeared or its identity changed.
    -- settle() either creates a negative entry or removes the stale entry.
    settle(path, nil, stat, err)

    -- If it disappeared, return the newly created negative entry immediately.
    -- Otherwise return nil so the caller reads the changed file.
    local updated = cache[path]
    if updated and updated.missing then
        return updated
    end
end

-- -----------------------------------------------------------------------------
-- Raw reads
-- -----------------------------------------------------------------------------

---Read a file synchronously using its opened file descriptor.
---
---The operation follows:
---
--- 1. Open the path.
--- 2. Get the identity and size of the opened file.
--- 3. Read exactly the reported file size.
--- 4. Close the descriptor.
---
---Using fstat() rather than stat(path) associates the metadata with the file
---that was actually opened, avoiding a path replacement between stat and open.
---
---A short read is treated as a failure because the file may have changed
---between fstat() and read().
---@param path string
---@return string|nil text
---@return string|nil err
---@return table|nil stat
local function read_sync(path)
    local fd, err = uv.fs_open(path, "r", FILE_MODE)

    if not fd then
        return nil, err, nil
    end

    local stat
    stat, err = uv.fs_fstat(fd)

    if not stat then
        local _, close_err = uv.fs_close(fd)
        return nil, err or close_err, nil
    end

    local text

    if stat.size == 0 then
        -- An empty file is a successful read, not a missing result.
        text = ""
    elseif stat.size > 0 then
        text, err = uv.fs_read(fd, stat.size, 0)

        -- The file may have been truncated after fstat().
        -- Never cache incomplete content as a successful read.
        if not err and type(text) == "string" and #text ~= stat.size then
            err = "Short read"
            text = nil
        end
    else
        err = "Invalid file size"
    end

    local _, close_err = uv.fs_close(fd)

    if err or close_err or type(text) ~= "string" then
        return nil, err or close_err or "Unable to read file", stat
    end

    return text, nil, stat
end

---Read a file asynchronously using open -> fstat -> read -> close.
---
---The descriptor is always closed before the completion callback is invoked.
---This ensures callers never receive a completed result while the file
---descriptor is still being used by this operation.
---
---The callback receives the stat result from the opened descriptor so the
---completed cache can associate the content with the correct file identity.
---@param path string
---@param done witch-colors.file.RawReadCallback
local function read_async_raw(path, done)
    uv.fs_open(path, "r", FILE_MODE, function(err, fd)
        if err or not fd then
            return done(err or "Unable to open file", nil, nil)
        end

        uv.fs_fstat(fd, function(stat_err, stat)
            ---Close the descriptor and report the final result.
            ---
            ---A read/fstat error takes precedence over a close error. If reading
            ---succeeded but closing failed, the operation is still reported as
            ---a failure rather than caching potentially incomplete state.
            ---@param read_err string|nil
            ---@param text string|nil
            local function finish(read_err, text)
                uv.fs_close(fd, function(close_err)
                    local final_err = read_err or close_err

                    if final_err or type(text) ~= "string" then
                        done(final_err or "Unable to read file", nil, stat)
                    else
                        done(nil, text, stat)
                    end
                end)
            end

            if stat_err or not stat then
                return finish(stat_err or "Unable to stat file", nil)
            end

            if stat.size < 0 then
                return finish("Invalid file size", nil)
            end

            if stat.size == 0 then
                -- Still go through finish() so the descriptor is closed.
                return finish(nil, "")
            end

            uv.fs_read(fd, stat.size, 0, function(read_err, text)
                if read_err or type(text) ~= "string" then
                    return finish(read_err or "Unable to read file", nil)
                end

                -- Detect truncation between fstat() and read().
                if #text ~= stat.size then
                    return finish("Short read", nil)
                end

                finish(nil, text)
            end)
        end)
    end)
end

-- -----------------------------------------------------------------------------
-- Waiters
-- -----------------------------------------------------------------------------

---Add a callback to an in-flight read.
---
---Callbacks without a key are always appended.
---
---When a key is supplied, only the first callback registered with that key
---is retained. This lets a consumer deduplicate its own requests without
---preventing other consumers from waiting for the same filesystem read.
---@param waiters witch-colors.file.Waiters
---@param cb witch-colors.file.ReadCallback
---@param key string|nil
---@return boolean added
local function add_waiter(waiters, cb, key)
    if key ~= nil then
        if waiters.single[key] then
            return false
        end

        waiters.single[key] = true
    end

    local callbacks = waiters.callbacks
    callbacks[#callbacks + 1] = cb

    return true
end

---Notify all callbacks after a shared filesystem read completes.
---
---Each callback is protected independently so one consumer's error cannot
---prevent the remaining consumers from receiving their results.
---@param waiters witch-colors.file.Waiters
---@param err string|nil
---@param text string|nil
local function notify_waiters(waiters, err, text)
    local callbacks = waiters.callbacks

    for i = 1, #callbacks do
        pcall(callbacks[i], err, text)
    end
end

-- -----------------------------------------------------------------------------
-- Options
-- -----------------------------------------------------------------------------

---Validate read options and convert the stat interval to nanoseconds.
---
---The public option is expressed in milliseconds for convenience, while
---uv.hrtime() uses nanoseconds.
---
---A zero interval forces a filesystem stat check on every completed-cache
---lookup. The default interval avoids repeatedly querying filesystem metadata.
---@param opts? witch-colors.file.ReadOptions
---@return integer
local function get_stat_interval(opts)
    assert(opts == nil or type(opts) == "table", "file: opts must be a table")

    local interval = opts and opts.stat_interval

    if interval == nil then
        interval = DEFAULT_STAT_INTERVAL_MS
    end

    assert(
        type(interval) == "number"
            and interval >= 0
            and interval % 1 == 0
            and interval < math.huge,
        "file: stat_interval must be a non-negative integer"
    )

    return interval * NS_PER_MS
end

-- -----------------------------------------------------------------------------
-- Public reads
-- -----------------------------------------------------------------------------

---Read a file synchronously.
---
---The completed cache is checked first unless force=true.
---
---A cached entry is returned without filesystem I/O while its stat identity
---remains within the configured stat interval.
---
---Missing files are negative-cached only when the filesystem reports ENOENT.
---Their existence is checked again after the stat interval expires.
---
---Options:
--- - force=true: bypass the completed cache and read the filesystem again.
--- - stat_interval: minimum time between filesystem metadata checks.
---
---Returns the file content and nil on success, or nil and an error on failure.
---@param path string
---@param opts? witch-colors.file.ReadOptions
---@return string|nil text
---@return string|nil err
function M.read(path, opts)
    local stat_interval = get_stat_interval(opts)

    if not (opts and opts.force) then
        local hit = lookup(path, stat_interval)

        if hit then
            return hit.text, hit.err
        end
    end

    local text, err, stat = read_sync(path)

    -- Store the result and invalidate dependent parsed data if filesystem
    -- state changed during this read.
    settle(path, text, stat, err)

    return text, err
end

---Read a file asynchronously with caching and request deduplication.
---
---The completed cache is checked first unless force=true.
---
---When no completed result can be used, the function checks whether another
---read of the same path is already in progress:
---
--- - If one exists, the callback joins that read.
--- - Otherwise, a new read is started and registered in pending[path].
---
---The force option bypasses the completed cache, but intentionally does not
---start a competing read when the same path is already being read.
---
---This preserves the one-in-flight-read-per-path invariant and prevents
---overlapping operations from completing out of order and overwriting each
---other's cached result.
---
---The single option deduplicates callbacks within the shared pending request.
---Callbacks without a key are always appended.
---
---Returns true when a new filesystem read is started, or false when the
---completed cache or an existing in-flight read is reused.
---@param path string
---@param cb witch-colors.file.ReadCallback
---@param opts? witch-colors.file.ReadOptions
---@return boolean started_new_read
function M.read_async(path, cb, opts)
    local stat_interval = get_stat_interval(opts)

    -- force bypasses completed results, but not an existing in-flight read.
    if not (opts and opts.force) then
        local hit = lookup(path, stat_interval)

        if hit then
            cb(hit.err, hit.text)
            return false
        end
    end

    local key = opts and opts.single

    -- Reuse an existing filesystem operation instead of starting a second one.
    -- This also applies to forced reads: force bypasses the completed cache,
    -- not the pending-read deduplication mechanism.
    local waiters = pending[path]

    if waiters then
        add_waiter(waiters, cb, key)
        return false
    end

    -- No read is currently running for this path. Create a waiter group before
    -- starting the operation so subsequent callers can join it.
    waiters = {
        callbacks = {},
        single = {},
    }

    add_waiter(waiters, cb, key)
    pending[path] = waiters

    read_async_raw(path, function(err, text, stat)
        -- Release the pending slot before notifying consumers. A callback may
        -- immediately request this path again and should see the completed
        -- cache rather than join an already finished operation.
        pending[path] = nil

        -- Update the filesystem cache before invoking callbacks so consumers
        -- observe the new state when they request the same path.
        settle(path, text, stat, err)

        notify_waiters(waiters, err, text)
    end)

    return true
end

return M
