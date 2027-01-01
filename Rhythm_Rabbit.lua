ardour {
  ["type"] = "EditorAction",
  name = "Rhythm Rabbit (Drum Editor)",
  license = "GPL",
  author = "Joseph K. Lookinland",
  description = [[       This script lets you more efficiently align
  and edit recorded drum audio to the project's tempo map.
  (v1.0 Pre) (2026-12-15?)]]
}

function factory () return function ()

  --------------------------------------------------------------------
  ------------------------- Initial Comments -------------------------
  --------------------------------------------------------------------

  --[[

  MAJOR REQUIREMENTS:

  1. Get superclock_at and grid() bindings (-and maybe more?) available to 'optimized'/regular builds of Ardour.
  2. Get Transient Markers to SAVE after quitting and reopening a session. -> Fixed by Robin! :)
  3. Get Sync Positions to respect tempo changes (static/ramps/etc.).
  4. ?

  ]]

  --------------------------------------------------------------------------------
  ------------------------- Define User/Default Settings -------------------------
  --------------------------------------------------------------------------------

  -- This list here should ultimately contain ALL user-definable values/defaults/settings (-for easiest access):

  -- 'Analyze Transients'-related:
  local near_perf_match_thresh_ms = 0.23 -- A value in ms(!); 0.23ms rounds to 10 samples @ 44100 SR, and 11 samples @ 48000; -too little? -too much? Hmm...

  -- Mark Transients related:
  -- Establish a length of time where if a detected trans. marker is this close to an existing one, we won't create one there...
  -- Also used as the deafult in "duplicate" TM removal:
  local ignore_thresh_ms = 70 -- Value in ms. -50ms too low? Hmm...

  -- Related to ignore_thresh_ms but specific to "duplicate" TM removal, which imo should be lesser(???): ----------------------
  --local remove_thresh_ms = 20

  -- Split into Regions related:
  -- The default amount of time to preserve *before* each TM during spliting and 'crossfade' operations:
  local protect_before_tm_ms = 3 -- Value in ms. -Minimum is 0? --------------------------------------------

  -- *Similar* to protect_before_tm_ms, this will ensure a certain amount of time from the beginning of a region to the onset of its SP:
  local min_before_sp_ms = 5 -- Setting at 1/2 the current crossfade default; feel free to change.

  -- This is the amount of time beyond the next region's SP the script gives to a region's *end*.  So, you'll never immediately hear this audio,
  -- but what it does do is, after a 'Split, Align, & Crossfade' operation, tailor the split regions into a much more convenient
  -- setup. -I.E., every earlier region is guaranteed to extend beyond the next region's SP, so when you're manually tweaking
  -- overlap 'crossfades', you never really have to worry about extending/altering the length of the earlier region:
  local earlier_reg_extra_after_sp_ms = 100 -- 1/10 of a second.

  -- Changes to these are unlikley, but I'll still put them here for potential convenience...
  -- These set the defaults used for the "Primary" and "Secondary" 'alignment target' grids.  If desired,
  -- scroll down to a relevant dd-menu for a complete list of possible options (e.g. "03: 1/8 Note"):
  local grid_lines_primary = "00: The current, visible grid lines"
  local grid_lines_secondary = "00: None"

  -- 'Granular Alignment'-related:
  -- The default percentage used for the "off-ness" value:
  local misalign_percent = 10 -- (-An arbitrary -250 to +250 is the 'acceptable range'.)

  -- Fade/Crossfade related:
  -- ms amount to overlap and 'cross-fade' regions by:
  local crossfade_ms = 10 -- Value in ms.

  -- Either: FadeLinear, FadeConstantPower, FadeSymmetric, FadeSlow, or FadeFast, or in this case...
  -- "1: Linear", "2: Constant Power", "3: Symmetric", "4: Slow", or "5: Fast"...
  -- For now, I'm just going to have one, universal option for fading (-as opposed to trying to differentiate
  -- between situations where the child regions line-up so closely that FadeLinear is preferable):
  local fade_shape = "2: Constant Power"

  --------------------------------------------------------------------------------------------------
  ------------------------- Convert User/Default Settings To Usable Values -------------------------
  --------------------------------------------------------------------------------------------------

  local sample_rate = Session:nominal_sample_rate()

  local function round_samples(value) -- A function to ensure that sample values are *whole numbers*.
    return value >= 0
        and math.floor(value + 0.5)
        or math.ceil(value - 0.5)
  end

  local near_perf_match_thresh_samp = (near_perf_match_thresh_ms / 1000) * sample_rate
  local near_perf_match_thresh_samp_round = round_samples(near_perf_match_thresh_samp)

  local ignore_thresh_samp = (ignore_thresh_ms / 1000) * sample_rate
  local ignore_thresh_samp_round = round_samples(ignore_thresh_samp)

  local protect_before_tm_samp = (protect_before_tm_ms / 1000) * sample_rate -- Establishing now to check against worst_trans_lag during Split, Align, & Cross...
  local protect_before_tm_samp_round = round_samples(protect_before_tm_samp)

  local min_before_sp_samp = (min_before_sp_ms / 1000) * sample_rate
  local min_before_sp_samp_round = round_samples(min_before_sp_samp)

  local earlier_reg_extra_after_sp_samp = (earlier_reg_extra_after_sp_ms / 1000) * sample_rate
  local earlier_reg_extra_after_sp_samp_round = round_samples(earlier_reg_extra_after_sp_samp)

  local prim_gl_code -- These will mutate later to an ardour-usable number "code" for each grid chosen to align to...
  local sec_gl_code

  local misalign_frac = misalign_percent / 100 -- Will mutate later if necessary; max. range = -2.50 to +2.50. ----------- Not really needed up here (-not yet at least).

  local crossfade_samp = (crossfade_ms / 1000) * sample_rate -- Establishing now to check against worst_trans_lag during Split, Align, & Cross...
  local crossfade_samp_round = round_samples(crossfade_samp)

  -------------------------------------------------------------------
  ------------------------- Debug Functions -------------------------
  -------------------------------------------------------------------

  -- Set to true to enable certain pauses between processing "steps":
  local debug_pause = false

  function debug_pause_popup(step) -- Feed it some "step" string to insert some text about the current step that just completed.
    local popup = LuaDialog.Dialog("Interruption Popup...", {
      { type = "label", title = "This processing step has now completed:" },
      { type = "heading", title = tostring(step) } -- Show the step that just completed.
    })

    local result = popup:run()
    if not result then
      return true -- User hit Close; this will stop the script.
    else
      return false -- User hit OK; this will allow the script to continue as normal.
    end
  end

  -------------------------------------------------------------------------------------
  ------------------------- Establish Global Data & Functions -------------------------
  -------------------------------------------------------------------------------------

  -- Function to 'normalize' a given path: ----------------------------------------------------- Need? I don't think so...
  --local function normalize_path(path)
    --return path:gsub("\\", "/"):gsub("/+", "/"):gsub("^%./", ""):gsub("/$", "")
  --end

  local local_snapshot_name = Session:snap_name():gsub("%s", "_") -- :gsub("[%c%p%s]", "_") -Former. -Now just getting rid of spaces.
  local tsv_path = ARDOUR.LuaAPI.build_filename(Session:path(), "RhythmRabbit_IDs_(" .. local_snapshot_name .. ").tsv")

  local sel_regions = Editor:get_selection().regions:regionlist()

  -- A function to split a given TSV line into a table of fields, preserving empty/trailing values: ----------------------------------
  -- Could put directly into get_tsv_entries if it's not going to be used anywhere else? Hmm... --------------------
  local function split_tsv_line(line)
    local fields = {}
    local i = 1
    for field in line:gmatch("([^\t]*)\t?") do
      fields[i] = field
      i = i + 1
      --print("field: " .. field) ------------------------------ debug
    end
    return fields
  end

  local function get_tsv_entries()

    local current_tsv_entries = {}
    local file_read = io.open(tsv_path, "r")

    if file_read then -- Will skip if there's no tsv file.

      for line in file_read:lines() do
        --print("RAW TSV2 LINE: ", string.format("%q", line)) ---------------------- debug!
        if not line:match("^region_type") and not line:match("^%s*$") then -- Skip header and blank lines...

          local fields = split_tsv_line(line)

          local region_type = fields[1]
          local region_id = fields[2] -- Use the region_id as the key.

          table.insert(current_tsv_entries, {
            region_type = fields[1], -- Used for adding gaps between entries in the tsv file...
            region_id = fields[2],
            fields_string = line -- Keep the full, original line/string.
          })
          
        end
      end

      file_read:close()
    end

    return current_tsv_entries
  end

  local function find_tsv_entry(tsv_entries, region_id)
    for _, entry in ipairs(tsv_entries) do
      if entry.region_id == region_id then
        return entry
      end
    end
  
    return nil
  end

  -- Function to apply TSV entries/changes to disk:
  local function update_tsv(tsv_entries)

    local file_write = io.open(tsv_path, "w")

    if not file_write then
      debug_print("update_tsv: Failed to open the local TSV for writing!") ----------------------------------
      return
    end

    -- Construct a header for TSV1 (-just for better readability when/if someone views it)...
    -- Included here is a brief description of each field in TSV1 (-for similar summary descriptions for the fields used in *TSV2*, go to line ~1900):
    local tsv_header = table.concat({
      "region_type", -- 1; "FirstChild", "MiddleChild", "LastChild", "Parent", or "ProtectedParent" ----- The idea is to have parents that are flagged to NOT be split, unless we warn the user and they approve of splitting.(?)
      "region_id", -- 2; Region's id.
      "parent_id", -- 3; Parent's original info, or "Irrelevant".
      "pos_orig", -- 4; Original positional/trim/etc. data...
      "len_orig", -- 5
      "start_orig", -- 6
      "end_orig", -- 7
      "pos_new", -- 8; Last-saved positional/trim/etc. data.
      "len_new", -- 9
      "start_new", -- 10
      "end_new", -- 11
      "misalign_frac", -- 12; All "0" if a Parent...
      "relative_tm", -- 13
      "relative_sp", -- 14; should not be 0, though, if a Parent?
      "relative_gl", -- 15
      "closest_gl_type", -- 16
      "safe_to_operate_on" -- 17
    }, "\t")

    -- Write the header + a gap:
    file_write:write(tsv_header .. "\n\n\n")

    -- Write each entry followed by a gap only if the parent changes...
    -- I prefer including these gaps for easier readability:
    for _, line in ipairs(tsv_entries) do

      file_write:write(line.fields_string .. "\n") -- Go to just the next line for each adjacent/related child region.
    
      local is_last_child = line.region_type == "LastChild"
      local is_parent = line.region_type == "Parent" or line.region_type == "ProtectedParent"
    
      if is_last_child or is_parent then -- But add an EXTRA line/space/gap *after* LastChild regions, or ('isolated') Parent regions...
        file_write:write("\n")
      end

    end

    file_write:close()
  end

  local function differentiate_transients(region)

    --[[ And so here is my 'clever'(?) but hacky way to differentiate between *user-defined transient markers* and all the
    other Ardour-detected/defined ones...  According to Robin's comments (and testing), user-defined transients are
    returned *first* when invoking the transients() method.  But, they are also *unsorted*, so using something like
    'if current marker < previous marker then ignore the rest' is no longer viable (and never really was fully reliable
    anyway).  So, just add a NEW marker, and have it be something extreme, in this case very, very late upon the region.
    -Once we get to that marker, we can then disregard the further, non-user-defined entries, thus:]]

    local position_samp = region:position():samples() -- The sample position for when the audio actually starts on the timeline.
    local length_samp   = region:length():samples() -- How long the audio region is in samples.

    local absolute_end_samp = position_samp + length_samp
    local temp_trans_mark = absolute_end_samp - 3 -- Minus 3 samples, just to be safe.

    region:add_transient(temp_trans_mark) -- Add a temporary transient marker at this absolute position (in samples).
    --print("Our temporary transient marker temp_trans_mark: " .. temp_trans_mark) ------------------------ Convert to a 'debug print'.

    local transients = region:transients() -- List of detected transient posisions (in samplepos_t).

    -- Tables for storing *current, user-defined transient markers*, and Ardour-detected ones:
    local user_transients = {}
    local ardour_transients = {}

    local user_trans_logged = false -- Flipped to true once all user_transients are logged.

    for transient in transients:iter() do

      if not user_trans_logged then

        if transient ~= temp_trans_mark then
          table.insert(user_transients, transient)
          --print("User transient marker: " .. transient) ------------------------ Convert to a 'debug print'.
        else
          user_trans_logged = true -- And ignore our temp_trans_mark.
          --print("USER TRANSIENT MARKERS LOG COMPLETE; temp_trans_mark reached.") ------------------------ Convert to a 'debug print'.
        end

      else -- All *true* user-created markers logged... hopefully:

        table.insert(ardour_transients, transient)
        --print("Ardour-detected transient marker: " .. transient) ------------------------ Convert to a 'debug print'.

      end

    end

    region:remove_transient(temp_trans_mark) -- Now remove our temp one...

    table.sort(user_transients, function(a, b) -- And SORT THEM from ***earliest to latest***.
      return a < b
    end)

    return user_transients, ardour_transients -- And return the differentiated lists.

  end

    -- I thought it'd be nicer to just keep my own, easier-to-read terms (e.g. "1-4" instead of just "1")
  -- and then convert them to ardour-usable 'codes' like so, when necessary:
  local function get_beat_div_code_and_name(grid_type)

    local ardour_beat_div_code = nil
    local beat_div_name = ""

    if grid_type == "bar" then
      ardour_beat_div_code = -1
      beat_div_name = "Bar"
    elseif grid_type == "current_gl" then
      -- Look at the *current, visible* grid lines:
      ardour_beat_div_code = Editor:get_grid_beat_divisions(Editor:grid_type()) -- Could return any of the other numbers.
      beat_div_name = ardour_beat_div_code == -1 and "Bar (current)" or
                      ardour_beat_div_code == 0 and "None (current)" or
                      ardour_beat_div_code == 1 and "1/4 Note (current)" or
                      ardour_beat_div_code == 2 and "1/8 Note (current)" or
                      ardour_beat_div_code == 4 and "1/16 Note (current)" or
                      ardour_beat_div_code == 8 and "1/32 Note (current)" or
                      ardour_beat_div_code == 16 and "1/64 Note (current)" or
                      ardour_beat_div_code == 32 and "1/128 Note (current)" or
                      ardour_beat_div_code == 3 and "1/3 (8th triplet) (current)" or
                      ardour_beat_div_code == 6 and "1/6 (16th triplet) (current)" or
                      ardour_beat_div_code == 12 and "1/12 (32nd triplet) (current)" or
                      ardour_beat_div_code == 24 and "1/24 (64th triplet) (current)" or
                      ardour_beat_div_code == 5 and "1/5 (8th quintuplet) (current)" or
                      ardour_beat_div_code == 10 and "1/10 (16th quintuplet) (current)" or
                      ardour_beat_div_code == 20 and "1/20 (32nd quintuplet) (current)" or
                      ardour_beat_div_code == 7 and "1/7 (8th septuplet) (current)" or
                      ardour_beat_div_code == 14 and "1/14 (16th septuplet) (current)" or
                      ardour_beat_div_code == 28 and "1/28 (32th septuplet) (current)"
    elseif grid_type == "none" then
      ardour_beat_div_code = 0
      beat_div_name = "None"
    elseif grid_type == "1-4" then
      ardour_beat_div_code = 1
      beat_div_name = "1/4 Note"
    elseif grid_type == "1-8" then
      ardour_beat_div_code = 2
      beat_div_name = "1/8 Note"
    elseif grid_type == "1-16" then
      ardour_beat_div_code = 4
      beat_div_name = "1/16 Note"
    elseif grid_type == "1-32" then
      ardour_beat_div_code = 8
      beat_div_name = "1/32 Note"
    elseif grid_type == "1-64" then
      ardour_beat_div_code = 16
      beat_div_name = "1/64 Note"
    elseif grid_type == "1-128" then
      ardour_beat_div_code = 32
      beat_div_name = "1/128 Note"
    elseif grid_type == "1-3" then
      ardour_beat_div_code = 3
      beat_div_name = "1/3 (8th triplet)"
    elseif grid_type == "1-6" then
      ardour_beat_div_code = 6
      beat_div_name = "1/6 (16th triplet)"
    elseif grid_type == "1-12" then
      ardour_beat_div_code = 12
      beat_div_name = "1/12 (32nd triplet)"
    elseif grid_type == "1-24" then
      ardour_beat_div_code = 24
      beat_div_name = "1/24 (64th triplet)"
    elseif grid_type == "1-5" then
      ardour_beat_div_code = 5
      beat_div_name = "1/5 (8th quintuplet)"
    elseif grid_type == "1-10" then
      ardour_beat_div_code = 10
      beat_div_name = "1/10 (16th quintuplet)"
    elseif grid_type == "1-20" then
      ardour_beat_div_code = 20
      beat_div_name = "1/20 (32nd quintuplet)"
    elseif grid_type == "1-7" then
      ardour_beat_div_code = 7
      beat_div_name = "1/7 (8th septuplet"
    elseif grid_type == "1-14" then
      ardour_beat_div_code = 14
      beat_div_name = "1/14 (16th septuplet)"
    elseif grid_type == "1-28" then
      ardour_beat_div_code = 28
      beat_div_name = "1/28 (32th septuplet)"
    end

    
    return ardour_beat_div_code, beat_div_name

  end

  -- A function to take a (transient) marker (-which here is just a timeline location in *"absolute"* samples) and
  -- return the nearest two grid lines, *as defined by whatever grid the user has activated in the DAW/editor currently*:
  local function get_nearest_grid_lines(marker, prim_gl_code, sec_gl_code)

    local bars_in_use = false

    local prim_grid_divisions = prim_gl_code
    local prim_bar_mod = prim_grid_divisions == -1 and 1 or 0 -- -1 -> 1 implies *just BARS* (-not any other divisions/lines) are currently in-use/visible.
    local prim_beat_div = prim_bar_mod == 1 and 1 or prim_grid_divisions -- Use an essentially meaningless "1" if *bars* are in use.

    local sec_grid_divisions = nil
    local sec_bar_mod = nil
    local sec_beat_div = nil

    -- Now establish values specific to the secondary grid choice, if any:
    if sec_gl_code ~= 0 then

      sec_grid_divisions = sec_gl_code -- Establish the (primary) input "code" as prim_grid_divisions.
      sec_bar_mod = sec_grid_divisions == -1 and 1 or 0 -- Again, 1 implies bars; do the same mutations as above...
      sec_beat_div = sec_bar_mod == 1 and 1 or sec_grid_divisions

    end

    local map = Temporal.TempoMap.read()
    local marker_sc_pos = map:superclock_at(Temporal.timepos_t(marker)) -- Establish the absolute(?) "superclock" position of the given transient. ---------------
    local search_range = Temporal.superclock_ticks_per_second() * 5 -- Establishes a *5-second* search-range before and after the input transient marker. ------------- Long enough?

    local prim_gl_perf_match = false -- For explicitly keeping-track of situations where the input transient position exactly == a GL's.
    local nearest_prim_gl_before = nil
    local nearest_prim_gl_after = nil

    local sec_gl_perf_match = false
    local nearest_sec_gl_before = nil
    local nearest_sec_gl_after = nil

    if prim_grid_divisions then -- Process w/res to the primary grid choice...

      -- Establish the REQUIRED *TempoMapPoints() object* to feed into grid(); this will
      -- be filled with our relevant "points" (i.e. grid lines) within the given search_range:
      local nearest_prim_gls = Temporal.TempoMapPoints()
      -- Use "math.max(0, marker_sc_pos - search_range)" to avoid a potentially negative position:
      map:grid(nearest_prim_gls, math.max(0, marker_sc_pos - search_range), marker_sc_pos + search_range, prim_bar_mod, prim_beat_div)

      for i = 0, nearest_prim_gls:size() - 1 do -- Iterate through whatever's now in the "nearest_prim_gls" list, as returned by the use of grid()...
                                                -- Subtract by 1 because it's starting with 0.
        local grid_line = nearest_prim_gls:at(i):sample(sample_rate) -- Convert location of entry in nearest_grid_lines to samples.

        if grid_line == marker then -- Will likely be more common *after* a 'global' (-or esp. a 'granular') alignment operation has taken place.
          prim_gl_perf_match = true
          nearest_prim_gl_before = grid_line -- Not techincally 'before', but I'd rather return something that's not nil.
        elseif grid_line <= marker then
          nearest_prim_gl_before = grid_line -- Keep mutating this until the last, closest (before) grid_line...
        else
          nearest_prim_gl_after = grid_line
          break -- Immediately stop looking(!); all other, later grid lines are irrelevant now.
        end

      end

    end

    if sec_grid_divisions then -- Now repeat for the secondary grid choice, if any...

      local nearest_sec_gls = Temporal.TempoMapPoints()
      map:grid(nearest_sec_gls, math.max(0, marker_sc_pos - search_range), marker_sc_pos + search_range, sec_bar_mod, sec_beat_div)

      for i = 0, nearest_sec_gls:size() - 1 do

        local grid_line = nearest_sec_gls:at(i):sample(sample_rate)

        if grid_line == marker then
          sec_gl_perf_match = true
          nearest_sec_gl_before = grid_line
        elseif grid_line <= marker then
          nearest_sec_gl_before = grid_line
        else
          nearest_sec_gl_after = grid_line
          break -- Again, break immediately once the nearest/first "after" one is found.
        end

      end

    end

    return prim_gl_perf_match, -- Still a bit more convenient for downstream logic (e.g. in get_discrepancy)...
           nearest_prim_gl_before,
           nearest_prim_gl_after,
           sec_gl_perf_match, -- Same.
           nearest_sec_gl_before,
           nearest_sec_gl_after

  end

  local function get_discrepancy(marker, prim_gl_code, sec_gl_code)

    local discrepancy = 0 -- Will mutate soon to either prim_gl_discrep or sec_gl_discrep, depending on which one is shorter.  And if there's a
                          -- 'tie' (-even between equal-but-opposite values, e.g. -127 & +127), then prim_gl_code will be returned as the 'winner'.
    local prim_gl_discrep = 0
    local sec_gl_discrep = 0

    local closest_gl_type = nil

    local prim_gl_closest_dist_is_after = false -- Used for inverting discrepancy amounts, if necessary...
    local sec_gl_closest_dist_is_after = false

    local prim_gl_perf_match,
          nearest_prim_gl_before,
          nearest_prim_gl_after,
          sec_gl_perf_match,
          nearest_sec_gl_before,
          nearest_sec_gl_after = get_nearest_grid_lines(marker, prim_gl_code, sec_gl_code)

    if prim_gl_perf_match then -- Do nothing for perfect matches (-will return 0 for discrepancy)...
      closest_gl_type = prim_gl_code
    else

      local before_dist = marker - nearest_prim_gl_before
      local after_dist = nearest_prim_gl_after - marker
      local closest_dist = math.min(before_dist, after_dist) -- Take whichever's the lesser amount (-closer to the TM).

      if closest_dist == after_dist then
        prim_gl_closest_dist_is_after = true -- Mark to invert (to negative) later...
      end

      prim_gl_discrep = closest_dist

    end

    if not closest_gl_type then -- Just skip this next block if the primary grid is already perfectly aligned to this marker/transient.

      if sec_gl_code ~= 0 then

        if sec_gl_perf_match then
          closest_gl_type = sec_gl_code
        else
    
          local before_dist = marker - nearest_sec_gl_before
          local after_dist = nearest_sec_gl_after - marker
          local closest_dist = math.min(before_dist, after_dist) -- Take whichever's the lesser amount (-closer to the TM).
    
          if closest_dist == after_dist then
            sec_gl_closest_dist_is_after = true -- Mark to invert (to negative) later...
          end
    
          sec_gl_discrep = closest_dist
    
        end

      end

    end

    if not closest_gl_type then -- Re-check if closest_gl_type has been established yet... -If not, then proceed...

      -- INVERTING THE CONVENTION (-to match a typical 'number line')!  Think of it like this now:
      --> A *lagging* TM is *positive*, implying that *time has been added to* the nearest Grid Line's position to get to it.
      --> An *ahead* TM is *negative*, implying that *time has been subtracted from* the nearest Grid Line's position to get to it.

      -- If "none" was used for the secondary grid, or the values are equal OR 'equal and
      -- opposite' (e.g. -127 & +127), then set prim_gl_discrep as the 'winner':
      if sec_gl_code == 0 or prim_gl_discrep == sec_gl_discrep then

        discrepancy = prim_gl_discrep
        closest_gl_type = prim_gl_code
        
        if prim_gl_closest_dist_is_after then
          discrepancy = discrepancy * -1 -- Now mutate to a *NEGATIVE* value IF the "after" value was the lesser distance.
        end

      else

        -- Establish the 'winning' (i.e. minimum) "discrepancy" value; still dealing with ONLY *positive* numbers for now:
        discrepancy = math.min(prim_gl_discrep, sec_gl_discrep)

        -- And then mutute (the rest of) the data accordingly:
        if discrepancy == prim_gl_discrep then
          closest_gl_type = prim_gl_code
          if prim_gl_closest_dist_is_after then -- Again, invert it...
            discrepancy = discrepancy * -1
          end
        elseif discrepancy == sec_gl_discrep then -- Being explicit.
          closest_gl_type = sec_gl_code
          if sec_gl_closest_dist_is_after then -- Invert it...
            discrepancy = discrepancy * -1
          end
        end

      end

    end

    return discrepancy, closest_gl_type

  end

  local function get_trans_analysis(regions, prim_gl_code, sec_gl_code)

    local total_regions = 0 -- Return.
    local total_trans = 0 -- Return.
    local total_trans_ahead = 0 -- Return.
    local total_trans_lag = 0 -- Return.
    local total_prim_gl_trans = 0 -- Return; will indicate how many TMs most closely aligned with a beat from the *primary* grid choice.
    local total_sec_gl_trans = 0 -- Return; -same, but for the *secondary* grid choice.

    local combined_discrepancies = 0 -- Added/subtracted samp distances...
    local combined_ahead = 0
    local combined_lag = 0

    local average_discrepancy = 0 -- Return.
    local average_trans_ahead = 0 -- Return.
    local average_trans_lag = 0 -- Return.

    local worst_trans_ahead = 0 -- Return.
    local worst_trans_lag = 0 -- Return.

    local perf_matches = 0 -- Return; reserved for literal perfect matches; might be handy for later?
    local near_perf_matches = 0 -- Return; counter for near-perfect ones, as defined by the near_perf_match_thresh_ms up-top^.

    for region in regions:iter() do

      if region:has_transients() then

        -- Get user_transients returned from our 'super cool' function:
        local user_transients, ardour_transients = differentiate_transients(region)

        for _, transient in ipairs(user_transients) do

          local discrepancy, closest_gl_type = get_discrepancy(transient, prim_gl_code, sec_gl_code)

          if discrepancy == 0 then

            perf_matches = perf_matches + 1 -- Count instances where the input transient's position *perfectly* matches/equals (in samples) the 'before' grid_line.
            combined_discrepancies = combined_discrepancies + 0 -- Being explicit here; not needed.

            -- Now increase the appropriate primary or secondary GLs counter:
            if closest_gl_type == prim_gl_code then
              total_prim_gl_trans = total_prim_gl_trans + 1
            else
              total_sec_gl_trans = total_sec_gl_trans + 1
            end

          else

            local positive_discrepancy = discrepancy < 0 and (discrepancy * -1) or discrepancy
            -- Check for near-perfect matches:
            if positive_discrepancy <= near_perf_match_thresh_samp_round then -- Dealing only with *positive* numbers here.
              near_perf_matches = near_perf_matches + 1
            end

            if discrepancy > 0 then

              if worst_trans_lag < discrepancy then
                worst_trans_lag = discrepancy -- Mutate worst_trans_lag to whatever 'worst' transient w/res to the grid_line; -NOW ALWAYS POSITIVE!
              end

              combined_lag = combined_lag + discrepancy -- Add ANY amount to the combined list...
              total_trans_lag = total_trans_lag + 1 -- Count it.

            else -- discrepancy < 0...

              if worst_trans_ahead > discrepancy then
                worst_trans_ahead = discrepancy -- Mutate worst_trans_ahead similarly; -NOW ALWAYS NEGATIVE!
              end

              combined_ahead = combined_ahead + discrepancy
              total_trans_ahead = total_trans_ahead + 1

            end

            combined_discrepancies = combined_discrepancies + discrepancy -- Update the 'combined discrepancies' value.

            if closest_gl_type == prim_gl_code then -- And again, increase the appropriate primary or secondary GLs counter...
              total_prim_gl_trans = total_prim_gl_trans + 1
            else
              total_sec_gl_trans = total_sec_gl_trans + 1
            end

          end

          total_trans = total_trans + 1 -- Keep track of 'transients' (i.e. TMs) encountered.

        end

      end

      total_regions = total_regions + 1

    end

    -- Calculate final values to return:
    average_discrepancy = combined_discrepancies / total_trans

    -- Need to protect against "0/0" situations, if all TMs are either ahead or behind/lagging:
    if total_trans_ahead ~= 0 then
      average_trans_ahead = combined_ahead / total_trans_ahead
    else
      average_trans_ahead = nil
      worst_trans_ahead = nil
    end

    if total_trans_lag ~= 0 then
      average_trans_lag = combined_lag / total_trans_lag
    else
      average_trans_lag = nil
      worst_trans_lag = nil
    end

    return total_regions,
           total_trans,
           total_trans_ahead,
           total_trans_lag,
           total_prim_gl_trans,
           total_sec_gl_trans,
           average_discrepancy,
           average_trans_ahead,
           average_trans_lag,
           worst_trans_ahead,
           worst_trans_lag,
           perf_matches,
           near_perf_matches

  end

  -- This function needs to include (so far) region AND playlist tracking,
  -- and whichever one is required for whatever operation will be used:
  local function launch_rev_cmd(operation_name, regions)

    Session:begin_reversible_command(operation_name)

    local captured_regions = {}
    local region_snapshots = {}

    local captured_playlists = {}
    local playlist_snapshots = {}

    for region in regions:iter() do

      if not captured_regions[region] then
  
        captured_regions[region] = true

        region:to_stateful():clear_changes() -- Clear all previous change tracking.
  
        -- Capture the region's current state:
        region_snapshots[#region_snapshots + 1] = region:to_statefuldestructible()
  
      end

      local region_pl = region:playlist()
      if not captured_playlists[region_pl] then

        captured_playlists[region_pl] = true

        region_pl:to_stateful():clear_changes()

        -- Capture the playlist's current state:
        playlist_snapshots[#playlist_snapshots + 1] = region_pl:to_statefuldestructible()

      end

    end

    return region_snapshots, playlist_snapshots
  end

  local function commit_rev_cmd(snapshots)

    local add_undo = false

    -- Add the playlist changes to the reversible command:
    for _, snapshot in ipairs(snapshots) do

      if not Session:add_stateful_diff_command(snapshot):empty() then
        add_undo = true
      end

    end

    -- Commit if anything actually changed:
    if add_undo then
      Session:commit_reversible_command(nil)
    else
      Session:abort_reversible_command()
    end

  end

  -------------------------------------------------------------------------------------
  ------------------------- Establish Global Dialog Functions -------------------------
  -------------------------------------------------------------------------------------

  local function manifest_no_selection_dialog()

    local no_selection = false

    if not sel_regions or sel_regions:empty() then
      LuaDialog.Message(
        "Nothing selected!",
        "Please select one or more audio regions before proceeding.",
        LuaDialog.MessageType.Warning,
        LuaDialog.ButtonType.Close
      ):run()
      no_selection = true
    end

    return no_selection

  end

  local function manifest_midi_selection_dialog()

    local midi_selection = false

    for region in sel_regions:iter() do
      local audio_region = region:to_audioregion()
      if not audio_region or audio_region:isnil() then
        LuaDialog.Message(
          "Invalid Selection!",
          "MIDI notes and regions cannot\nbe handled by Rhythm Rabbit.\n\nPlease select only audio regions.\n\n", --------------------
          LuaDialog.MessageType.Warning,
          LuaDialog.ButtonType.Close
        ):run()
        midi_selection = true
      end
    end

    return midi_selection

  end

  local function manifest_lock_dialog()

    local lock_dialog = LuaDialog.Dialog(
      "Region(s) locked in place!",
      {
      { type = "label", title = "One or more regions in your selection are in a locked state." },
      { type = "label", title = "Would you like to unlock them so they can be processed?" },
      { type = "dropdown",
        key = "lock_options",
        title = "Options",
        values = {
        ["1: Yes, unlock all locked regions, but lock just those again when done"] = "unlock_lock",
        ["2: Yes, but re-lock ALL regions when done"] = "unlock_lock_all",
        ["3: Yes, unlock all regions and leave them unlocked"] = "unlock"
        }
      },
      { type = "label", title = "Press \"Close\" to return to the main window." },
      { type = "label", title = " " } -- Spacer --------------------------- Needed?
      }
    )

    local lock_result = lock_dialog:run()
    if not lock_result then
      return nil -- Canceled by the user.
    end

    return lock_result["lock_options"]

  end

  local function manifest_same_grid_dialog()

    LuaDialog.Message(
      "Selected grids are the same!",
      string.format(
        "If you would like to use a secondary grid as\n" ..
        "an alignment reference, please ensure that\n" .. 
        "it is different than the primary grid."
      ),
      LuaDialog.MessageType.Info,
      LuaDialog.ButtonType.Close
    ):run()
    
  end

  local function manifest_septuplet_dialog()

    LuaDialog.Message(
      "Septuplets not supported! : /",
      string.format(
        "As of Ardour v9.11, septulet grid divisions\n" ..
        "are not fully implemented, and therefore unable\n" ..
        "to be used by this script.\n\n" ..
        "Please submit a bug report on the Ardour bug-tracker\n" .. 
        "or make a comment on the IRC if this impacts you."
      ),
      LuaDialog.MessageType.Info,
      LuaDialog.ButtonType.Close
    ):run()

  end

  local function manifest_no_current_gl_dialog()

    LuaDialog.Message(
      "No grid lines active!",
      string.format(
        "If you would like to use the current grid as\n" ..
        "your primary grid reference, then please ensure\n" .. 
        "that \"No Grid\" is not selected in the Editor."
      ),
      LuaDialog.MessageType.Info,
      LuaDialog.ButtonType.Close
    ):run()

  end

  --------------------------------------------------
  -------------- Manifest Main Popup ---------------
  --------------------------------------------------

  ::show_main_dialog:: -- For returning from viewing "Workflow Recommendations, Etc.".

  local main_popup = LuaDialog.Dialog(
    "Rhythm Rabbit (v1.0 Pre)",
    {
    { type = "heading", title = "What editing option would you like to achieve?" },
    { type = "dropdown",
      key = "editing_option",
      title = "Options",
      values = { -- Some might need additional spaces, FYI: ------------------
      ["1: Analyze Transients"] = "analyze_trans",
      ["2: Mark Transients"] = "mark_trans", -- Mark, then do manual checking & editing of markers, almost certainly.
                                              -- Absolutely remind the user to then *MANUALLY CORRECT/EDIT THEM*!
      ["3: Align Globally"] = "align_global", -- Could also:
                                              -- 1: Add SP(s).
                                              -- 2: Flip TimeDomain to BeatTime.(?)
      ["4: Split, Align, & Crossfade"] = "split_align_cross", -- THIS *keeps coming back* as the most 'sane' choice!       
                                                              -- Would include:
                                                              -- 1-3: Doing the three things in the name (-all related to each-other-), of course, but also...
                                                              -- 4: Adding SPs!
                                                              -- 5: Flip TimeDomain to BeatTime.
      ["5: Adjust Alignment"] = "adj_align", -- Now with NO effect upon crossfades and region trimming???
                                              -- Or, could we PRESERVE the absolute sample positions, lengths, etc., of overlaps and crossfades? <- Not a bad idea!
                                              -- Thus, could offer:
                                              -- 1: Preserve the current lengths and positions of the overlaps & fades.
                                              -- 2: Re-calculate and re-adjust the overlaps & fades based on the new alignment setting.
                                              -- 3: Only MOVE the regions, don't adjust region ends in any way!
                                              -- ...
                                              -- Also flip TimeDomain to BeatTime.(?)
                                              -- ... When I think about it, alignment is fundamentally a *sync position(s)* operation, no?
                                              -- -> Moves them (SPs), then moves the region(s) to align with the tempo map.
      ["6: Manage Sync Positions"] = "man_sync_pos", -- Could include:
                                                      -- 1: Reset Sync Positions to nearest grid lines. (-Won't re-align regions!) -Good to invoke after manual nudging/placement of regions.
                                                            --> Also flips all TimeDomain to BeatTime?
                                                      -- 2: Add missing ones. -I suppose in situations where they were accidentally removed, or fell out of the visible range of a region, etc..
                                                            --> Also flips all TimeDomain to BeatTime?
                                                      -- 3: Remove all Sync Positions. (-Good if you want to just ditch them at a certain point; still, warn the user!) -Just SPs? -Doesn't alter TimeDomain? Hmm...
                                                      -- 4: Flip all TimeDomains to BeatTime.
                                                      -- 5: Flip all TimeDomains to AudioTime.
                                                      -- 6: Update SPs. (-Could've moved TMs, so we could just move SPs relatively, too? Hmm, Idk...)
                                                      -- -> Note to the user: To reposition Sync Positions relative to Transient Markers,
                                                      -- please use "Option 5: Adjust Alignment" from the main window.(?)
      ["7: Manage Transient Markers"] = "man_trans", -- Could include:
                                                      -- 1: Move all transient markers. (-Might be nice to reposition them all slightly, if desired.)
                                                      -- 2: Clear all transient markers, and warn the user about lost data, etc.!
                                                      -- 3: Share transient markers across selected regions. (-BTW: Prob. best to NOT do a similar thing for SPs. -TMs can be alone, but SPs shouldn't!(?))
                                                      -- 4: ? -Anything else?
      ["8: Manage Overlaps & Crossfades"] = "man_overlap_cross", -- This would *'amend'/alter* existing overlaps in terms of lengths, shapes, and positions relative to SPs and/or TMs.
                                                                  -- Could include:
                                                                  -- 1: Change fade shape(s).
                                                                  -- 2: Change overlap/crossfade length(s).
                                                                  -- 3: Change transparency & layering. (-Which might get rid of certain fade-outs depending on the ultimate choice.)
      ["9: Erase local ID Cache"] = "erase_cache",
      ["View Descriptions & Additional Info"] = "info"
      }
    },
    { type = "label", title = "" },
    { type = "label", title = "For descriptions of each option as well as workflow recommendations," },
    { type = "label", title = "please select \"View Descriptions & Additional Info\" from the drop-down menu." },
    { type = "label", title = "" },
    { type = "label", title = "Note: All operations automatically save the session first." }
    }
  )

  local main_popup_result = main_popup:run()
  if not main_popup_result then return end

  local main_editing_option = tostring(main_popup_result["editing_option"])

  --------------------------------------------------------------------------------------------------------------------------------------------
  --------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- Option 1: Analyze Transients -------------------------------------------------------
  --------------------------------------------------------------------------------------------------------------------------------------------
  --------------------------------------------------------------------------------------------------------------------------------------------

  if main_editing_option == "analyze_trans" then

    Session:save_state("", false, false, false, false, false) -- Immediately save the session, in case something goes wrong...

    -- Check the selection (or lack thereof) via some handy functions:
    local no_selection = manifest_no_selection_dialog()
    local midi_selection = manifest_midi_selection_dialog()

    if no_selection or midi_selection then
      return -- Stop the script; the user needs to select something first.
    end

    local trans_exist = false
    local some_region_locked = false
    local locked_regions = 0 -- A counter, here.

    -- Initial checks (over the whole selection):
    for region in sel_regions:iter () do

      if region:locked() then
        locked_regions = locked_regions + 1
        some_region_locked = true
      end

      if region:has_transients() then
        trans_exist = true
      end

    end

    if not trans_exist then -- No transient markers were detected for the selected regions...

      LuaDialog.Message(
        "No existing transient markers!",
        string.format(
          "There are currently no (visible) transient markers\n" ..
          "on the selected region(s), and therefore none to analyze.\n\n" ..
          "Press \"Close\" to return to the main window."
        ),
        LuaDialog.MessageType.Info,
        LuaDialog.ButtonType.Close
      ):run()

      goto show_main_dialog -- Return to the main/initial window.

    end

    ::show_analyze_dialog:: -- Return to here after warning the user about the two grids being the same...

    local no_current_gl = false
    local septuplet_use = false

    local analyze_dialog = LuaDialog.Dialog(
      "Analyze Transients",
      {
      { type = "heading", title = "Please select which grid(s) you would like to compare the selected regions to:"},
      { type = "dropdown",
        key = "grid_lines_primary",
        title = "Primary Grid",
        values = {
          ["01: The current, visible grid lines"] = "current_gl",
          ["02: Bar"] = "bar",
          ["03: 1/4 Note"] = "1-4",
          ["04: 1/8 Note"] = "1-8",
          ["05: 1/16 Note"] = "1-16",
          ["06: 1/32 Note"] = "1-32",
          ["07: 1/64 Note"] = "1-64",
          ["08: 1/128 Note"] = "1-128",
          ["09: 1/3 (8th triplet)"] = "1-3",
          ["10: 1/6 (16th triplet)"] = "1-6",
          ["11: 1/12 (32nd triplet)"] = "1-12",
          ["12: 1/24 (64th triplet)"] = "1-24",
          ["13: 1/5 (8th quintuplet)"] = "1-5",
          ["14: 1/10 (16th quintuplet)"] = "1-10",
          ["15: 1/20 (32nd quintuplet)"] = "1-20"
          --["16: 1/7 (8th septuplet)"] = "1-7", -- Essentially 'broken' in/as-of Ardour 9.11 (-i.e. grid()(?) seems to fail if these are used).
          --["17: 1/14 (16th septuplet)"] = "1-14", -- Leave here for when septuplets are fixed, one day, maybe...
          --["18: 1/28 (32th septuplet)"] = "1-28"
        },
        default = grid_lines_primary -- Defined towards the top of the script, FYI.
      },
      { type = "dropdown",
        key = "grid_lines_secondary",
        title = "Secondary Grid",
        values = {
          ["01: None"] = "none",
          ["02: Bar"] = "bar",
          ["03: 1/4 Note"] = "1-4",
          ["04: 1/8 Note"] = "1-8",
          ["05: 1/16 Note"] = "1-16",
          ["06: 1/32 Note"] = "1-32",
          ["07: 1/64 Note"] = "1-64",
          ["08: 1/128 Note"] = "1-128",
          ["09: 1/3 (8th triplet)"] = "1-3",
          ["10: 1/6 (16th triplet)"] = "1-6",
          ["11: 1/12 (32nd triplet)"] = "1-12",
          ["12: 1/24 (64th triplet)"] = "1-24",
          ["13: 1/5 (8th quintuplet)"] = "1-5",
          ["14: 1/10 (16th quintuplet)"] = "1-10",
          ["15: 1/20 (32nd quintuplet)"] = "1-20"
          --["16: 1/7 (8th septuplet)"] = "1-7",
          --["17: 1/14 (16th septuplet)"] = "1-14", -- Leave here for when septuplets are fixed, one day, maybe...
          --["18: 1/28 (32th septuplet)"] = "1-28"
        },
        default = grid_lines_secondary
      },
      { type = "label", title = ""} -- Spacer. -----------------------
      }
    )

    local analyze_result = analyze_dialog:run()
    if not analyze_result then return end

    local grid_lines_primary_choice = analyze_result["grid_lines_primary"]
    prim_gl_code, prim_gl_name = get_beat_div_code_and_name(grid_lines_primary_choice) -- Convert to a usable number code...

    -- Now check if there are any current/visible grid lines, if that's what was desired:
    if prim_gl_code == 0 then
      no_current_gl = true
    end

    local grid_lines_secondary_choice = analyze_result["grid_lines_secondary"]
    sec_gl_code, sec_gl_name = get_beat_div_code_and_name(grid_lines_secondary_choice) -- Same.

    if prim_gl_code == 7 or prim_gl_code == 14 or prim_gl_code == 28 then
      septuplet_use = true
    end

    -- Stop everything if current_gl was chosen but it's set to "No Grid"; also, place this before prim_gl_code == sec_gl_code
    -- because if the secondary grid is "none"/0, then it would manifest_same_grid_dialog() first:
    if no_current_gl then
      manifest_no_current_gl_dialog()
      return
    end

    -- Prevent situations where the selected grids are identical, which could(?) mess-up uses of e.g. get_trans_analysis(?):
    if prim_gl_code == sec_gl_code then
      manifest_same_grid_dialog()
      goto show_analyze_dialog
    end

    if septuplet_use then
      manifest_septuplet_dialog()
      return -- Only makes sense to end it fully (for now), because the only way you should be able to get
    end      -- this is via the *current/visible* grid. -So you have to close the script to change it.

    -- Call get_trans_analysis for a large list of useful info:
    local total_regions,
          total_trans,
          total_trans_ahead,
          total_trans_lag,
          total_prim_gl_trans,
          total_sec_gl_trans,
          average_discrepancy,
          average_trans_ahead,
          average_trans_lag,
          worst_trans_ahead,
          worst_trans_lag,
          perf_matches,
          near_perf_matches =
            get_trans_analysis(sel_regions, prim_gl_code, sec_gl_code) -- Give it the *current selection*, which is fine in this case.

    -- It's not crucial simply for analysis here... But to remain consistent with e.g. 'Align Globally',
    -- we should first ensure that the value used is a *whole sample* (positive or negative):
    local average_discrepancy_round = round_samples(average_discrepancy)
    local average_discrepancy_round_ms = (average_discrepancy_round / sample_rate) * 1000 -- Convert stuff for the popup...

    local average_trans_ahead_round -- Scope outside of the latter blocks...
    local average_trans_ahead_round_ms
    local worst_trans_ahead_ms

    local average_trans_lag_round
    local average_trans_lag_round_ms
    local worst_trans_lag_ms

    if average_trans_ahead then -- I.e. if it's NOT "nil" (-as returned by get_trans_analysis)...
      average_trans_ahead_round = round_samples(average_trans_ahead)
      average_trans_ahead_round_ms = (average_trans_ahead_round / sample_rate) * 1000
      worst_trans_ahead_ms = (worst_trans_ahead / sample_rate) * 1000
    end

    if average_trans_lag then
      average_trans_lag_round = round_samples(average_trans_lag)
      average_trans_lag_round_ms = (average_trans_lag_round / sample_rate) * 1000
      worst_trans_lag_ms = (worst_trans_lag / sample_rate) * 1000
    end

    --print("global_misalignment: " .. average_discrepancy) --------------------- debug!
    --print("average_discrepancy_round: " .. average_discrepancy_round) ---------------------
    --print("worst_trans_ahead: " .. worst_trans_ahead) ---------------------
    --print("worst_trans_lag: " .. worst_trans_lag) ---------------------

    local lag_ahead_text1 = "early by " -- Makes more sense (as opposed to "ahead by") given the *negative* sign, maybe.
                                                                                    -- -Which I'd like to keep here out of consistency.(?)
    if average_discrepancy_round > 0 then -- Some nice, conditional text. ~Great job!
      lag_ahead_text1 = "lagging by "
    end

    local misalign_text =
      "• The average misalignment of transient-markers (TMs)\n" ..
      "to grid-lines (GLs) is " .. lag_ahead_text1 .. string.format("%.2f", average_discrepancy_round_ms) ..
      " ms (" .. average_discrepancy_round .. " sample(s)).\n\n"

    if average_discrepancy_round == 0 then
      misalign_text =
        "• The average misalignment of transient-markers (TMs)\n" ..
        "to grid-lines (GLs) is 0 ms (0 samples). (Therefore,\n" ..
        "this selection is considered to be \"globally aligned\"\n" ..
        "to the alignment grid(s) you have chosen.)\n\n"
    end

    local lock_text = ""

    if some_region_locked then
      lock_text = tostring("\n• Positionally-locked regions: " .. locked_regions)
    end

    local sec_gl_text = ""

    if sec_gl_code ~= 0 then -- Keep sec_gl_text blank if "none" (i.e. -> 0) was selected as the secondary grid choice.
      sec_gl_text = tostring("\n• Total TMs closest to a secondary GL: " .. total_sec_gl_trans)
    end

    local ahead_tm_avg_text = ""
    local ahead_tm_worst_text = ""

    if average_trans_ahead then
      ahead_tm_avg_text = "\n\n• Ahead TMs average: " .. string.format("%.2f", average_trans_ahead_round_ms) .. " ms (" .. average_trans_ahead_round .. " samples)\n"
      ahead_tm_worst_text = "• Worst-case ahead TM: " .. string.format("%.2f", worst_trans_ahead_ms) .. " ms (" .. worst_trans_ahead .. " samples)"
    end

    local gap = "\n"
    if not average_trans_ahead  then
      gap = "\n\n" -- To ensure intended spacing if there were no ahead TMs.
    end

    local lag_tm_avg_text = ""
    local lag_tm_worst_text = ""

    if average_trans_lag then
      lag_tm_avg_text = gap .. "• Lagging TMs average: " .. string.format("%.2f", average_trans_lag_round_ms) .. " ms (" .. average_trans_lag_round .. " samples)\n"
      lag_tm_worst_text = "• Worst-case lagging TM: " .. string.format("%.2f", worst_trans_lag_ms) .. " ms (" .. worst_trans_lag .. " samples)"
    end

    LuaDialog.Message(
      "Transient Marker Analysis Results",
      string.format(
        "%s" ..
        "• Primary Grid Used: %s\n" ..
        "• Secondary Grid Used: %s\n\n" ..
        "• Total selected regions: %d" ..
        "%s" .. -- For the conditional 'are some regions locked' text.
        "\n\n• Total transient markers (TMs): %d\n" ..
        "• Total TMs ahead: %d\n" ..
        "• Total TMs lagging: %d\n" ..
        "• Total TMs closest to a primary GL: %d" ..
        "%s" .. -- Conditional text if a secondary grid was used at all.
        "%s" .. -- Conditional text for each ahead/lag text...
        "%s" .. -- (I'm including these because sometimes ALL TMs are ahead or lagging.)
        "%s" ..
        "%s" ..
        "\n\n• Perfect TM-to-GL matches: %d\n" ..
        "• Near-perfect TM-to-GL matches (within %d samples): %d\n",
        misalign_text,
        prim_gl_name,
        sec_gl_name,
        total_regions,
        lock_text,
        total_trans,
        total_trans_ahead,
        total_trans_lag,
        total_prim_gl_trans,
        sec_gl_text,
        ahead_tm_avg_text,
        ahead_tm_worst_text,
        lag_tm_avg_text,
        lag_tm_worst_text,
        perf_matches,
        near_perf_match_thresh_samp_round,
        near_perf_matches
      ),
      LuaDialog.MessageType.Info,
      LuaDialog.ButtonType.Close
    ):run()

  end

  -----------------------------------------------------------------------------------------------------------------------------------------
  -----------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- Option 2: Mark Transients -------------------------------------------------------
  -----------------------------------------------------------------------------------------------------------------------------------------
  -----------------------------------------------------------------------------------------------------------------------------------------

  if main_editing_option == "mark_trans" then

    Session:save_state("", false, false, false, false, false)

    local no_selection = manifest_no_selection_dialog()
    local midi_selection = manifest_midi_selection_dialog()

    if no_selection or midi_selection then
      return
    end

    ---------------------- Need to wrap in a rev command!

    -- NOTE:
    -- Ideally, all of this would instead include the logic and settings that the "Rhythm Ferret" uses.(!)
    -- However, for simplicity and lack of needing to submit a PR for TransientDetector bindings (etc.),
    -- this basic logic will do (as inspired by Robin's "_region_transients.lua" snippet):

    -- We must first check for *existing TMs*, as well as a selection across *multiple* tracks, which I will warn about, for now:
    local trans_exist = false
    local multiple_tracks = false
    local first_track_id = nil
    
    for region in sel_regions:iter() do
      local playlist = region:playlist()
    
      if playlist and not playlist:isnil() then
        local track_id = tostring(playlist:get_orig_track_id())
    
        if first_track_id == nil then
          first_track_id = track_id
        elseif track_id ~= first_track_id then
          multiple_tracks = true
        end
      end
    
      if region:has_transients() then
        trans_exist = true
      end
    end    

    if multiple_tracks then ---------------------------------------------------------------------------------------------------

      local multiple_tracks_dialog = LuaDialog.Dialog(
        "Regions across multiple tracks!",
        {
        { type = "heading", title = "You have selected regions across multiple tracks."},
        { type = "label", title = "This is fine, as long as a automatic group selection"},
        { type = "label", title = "is not responsible for this selection, which can"},
        { type = "label", title = "often lead to unexpected results."},
        { type = "label", title = ""},
        { type = "label", title = "For now, it is recommended to Mark Transients upon"},
        { type = "label", title = "regions from a single track at a time, and then use the"},
        { type = "label", title = "'Share Transient Markers' feature later, if desired."},
        }
      )

      local multiple_tracks_result = multiple_tracks_dialog:run()
      if not multiple_tracks_result then return end

    end

    local erasure_choice = "irrelevant" -- Soon mutated to something other than "irrelevant" *if* at least one transient marker is seen.
    local ignore_thresh_ms_before = ignore_thresh_ms -- To compare later to see if new conversion logic is required.

    -- Step #1 is to deal with ALL current, *user-defined* transient markers, otherwise region:transients()
    -- will return *those* locations as well, and we'll end-up creating duplicate markers at those locations...

    if trans_exist then -- Boolean; returns true if so...

      local erasure_dialog = LuaDialog.Dialog(
        "Existing transient(s) detected!",
        {
        { type = "heading", title = "One or more transient markers already exist on the selected region(s)!"},
        { type = "label", title = "Would you like to erase them and generate new ones entirely, or keep them?"},
        { type = "dropdown",
          key = "erasure_options",
          title = "Options",
          values = {
          ["Option 1 - Preserve existing markers but add new ones where detected"] = "add_to",
          ["Option 2 - Don't add ANY new markers to regions with existing markers"] = "preserve",
          ["Option 3 - Erase all existing transient markers and generate new ones"] = "erase"
          }
        },
        { type = "label", title = ""}, -- Spacer. -----------------------
        { type = "label", title = "Also, please choose a ms amount to prevent too-close transients from being added:"},
        { type = "number", key = "ignore_thresh_ms", title = "Threshold in ms",  min = 0, max = 5000, step = 1, digits = 0, default = ignore_thresh_ms }
        }
      )

      local erasure_result = erasure_dialog:run()
      if not erasure_result then return end
    
      erasure_choice = tostring(erasure_result["erasure_options"]) -- Establish the erasure option chosen.
      ignore_thresh_ms = erasure_result["ignore_thresh_ms"] -- Set the chosen ms value.

    else -- User needs to just select the 'proximity threshold' (or whatever the hell I should call it).

      local thresh_dialog = LuaDialog.Dialog(
        "Threshold Option",
        {
          { type = "label", title = "Please choose a ms amount to prevent too-close transients from being added:"},
          { type = "number", key = "ignore_thresh_ms", title = "Threshold in ms",  min = 0, max = 5000, step = 1, digits = 0, default = ignore_thresh_ms }
        }
      )

      local thresh_dialog_result = thresh_dialog:run()
      if not thresh_dialog_result then return end

      ignore_thresh_ms = thresh_dialog_result["ignore_thresh_ms"]

    end

    local trans_mark_added_counter = 0 -- For keeping track of added markers.
    local trans_mark_not_added_counter = 0 -- For keeping track of non-added markers (due to 'positional conflict').
    local total_regions = 0 -- Counter for number of selected regions processed.

    -- Now convert the desired ignore_thresh_ms (-if it differs from the default) to samples:
    if ignore_thresh_ms ~= ignore_thresh_ms_before then -- ... This could save, what, ~0.000001sec of processing? :P o___o -___-
      ignore_thresh_samp = (ignore_thresh_ms / 1000) * sample_rate -- Convert to samples given the current project's SR.
      ignore_thresh_samp_round = round_samples(ignore_thresh_samp) -- Not strictly necessary I don't think(?); using for consistency/safety.
    end

    if erasure_choice == "add_to" or erasure_choice == "preserve" then

      for region in sel_regions:iter () do

        if region:has_transients() and erasure_choice == "preserve" then
          -- Do nothing (except count it below); -the user wants it entirely preserved!
        else

          -- Call our function that differentiates the transients (i.e. user (i.e. marks) vs detected ones) on this region:
          local user_transients, ardour_transients = differentiate_transients(region)

          -- Subsequent loop to add *new* markers, and ONLY ones not 'too' close to any other ones logged:
          for _, proposed_transient in ipairs(ardour_transients) do

            -- These define the 'safe space' around the current, proposed/detected transient location:
            local prop_trans_space_before = proposed_transient - ignore_thresh_samp_round
            local prop_trans_space_after = proposed_transient + ignore_thresh_samp_round

            local safe = false

            for _, exist_trans in ipairs(user_transients) do

              if proposed_transient ~= exist_trans then -- Skip ALL identicals...

                if proposed_transient < exist_trans then

                  if prop_trans_space_after <= exist_trans then
                    safe = true
                  else
                    safe = false
                    ----print("Safe = false 1") ------------------------ Convert to a 'debug print'.
                    break -- Breaks out of the loop once a 'too-close' existing marker has been spotted.
                  end

                elseif proposed_transient > exist_trans then

                  if prop_trans_space_before >= exist_trans then
                    safe = true
                  else
                    safe = false
                    ----print("Safe = false 2") ------------------------ Convert to a 'debug print'.
                    break -- Breaks out of the loop once a 'too-close' existing marker has been spotted.
                  end

                end

              else
                safe =false
                ----print("Safe = false 3") ------------------------ Convert to a 'debug print'.
                break -- Breaks out of the loop if SOMEHOW they're exactly equal (-very unlikely, but possible o___o).
              end
              
            end

            --print("FINAL SAFE IS?: " .. tostring(safe))

            if safe then -- The detected transient location is not 'too' close to warrant ignoring it, thus...

              region:add_transient(proposed_transient)
              -- IMPORTANT: Add the newly created marker into user_transients so that
              -- further checks in the loop above avoid creating duplicate markers:
              table.insert(user_transients, proposed_transient)
              trans_mark_added_counter = trans_mark_added_counter + 1 -- Add the created transient marker to the created markers counter.

            else

              trans_mark_not_added_counter = trans_mark_not_added_counter + 1 -- Keep track of non-added ones due to 'positional conflict'.

            end

          end

        end

        total_regions = total_regions + 1 -- Count ANY region processed in the loop...

      end

    elseif erasure_choice == "erase" or erasure_choice == "irrelevant" then -- Treat these as the same, because the outcome should be the same...

      local prev_trans_mark = 0 -- Used to compare a previous, successfully-created (i.e. "safe") transient marker to the current one in the loop...

      for region in sel_regions:iter() do

        region:clear_transients() -- Doing this to *all* regions, even if some don't have them; should be harmless.

        local transients = region:transients() -- List of *detected* transient positions (in samplepos_t).

        for proposed_transient in transients:iter() do

          local safe = false
          local prev_trans_mark_space_after = prev_trans_mark + ignore_thresh_samp_round

          if proposed_transient >= prev_trans_mark_space_after then -- New check to catch annoyingly-close, detected transients.
            safe = true
          end

          if safe then
            region:add_transient(proposed_transient) -- Add a transient marker at each detected transient location.
            prev_trans_mark = proposed_transient -- Mutate prev_trans_mark accordingly.
            trans_mark_added_counter = trans_mark_added_counter + 1
          else
            trans_mark_not_added_counter = trans_mark_not_added_counter + 1
          end

        end

        total_regions = total_regions + 1 -- Increase the region counter, once per region.

      end

    end

    -- Introduce conditional popups, as always... -_____- :)
    if trans_mark_added_counter ~= 0 then

      LuaDialog.Message(
        "Success!",
        string.format(
          "• %d new transient marker(s) added to %d region(s).\n" ..
          "• %d positionally-conflicting transient markers avoided.\n\n" ..
          "It is recommended to now manually inspect and position\n" ..
          "the markers more accurately and consistently before\n" ..
          "proceeding to any alignment step.",
          trans_mark_added_counter,
          total_regions,
          trans_mark_not_added_counter
        ),
        LuaDialog.MessageType.Info,
        LuaDialog.ButtonType.Close
      ):run()

    elseif trans_mark_added_counter == 0 and erasure_choice == "preserve" then

      if total_regions > 1 then 

        LuaDialog.Message(
          "No transients needed!",
          string.format(
            "No new transient markers were added to the\n" ..
            "selected regions because they all already have\n" ..
            "markers that you wished to preserve."
          ),
          LuaDialog.MessageType.Info,
          LuaDialog.ButtonType.Close
        ):run()

      else -- Should be a single region selected...

        LuaDialog.Message(
          "No transients needed!",
          string.format(
            "No new transient markers were added to the\n" ..
            "selected region because it already has one or\n" ..
            "more markers that you wished to preserve."
          ),
          LuaDialog.MessageType.Info,
          LuaDialog.ButtonType.Close
        ):run()

      end

    elseif trans_mark_not_added_counter ~= 0 then

      LuaDialog.Message(
        "No transients added!",
        string.format(
          "• %d positionally-conflicting transient markers avoided.\n" ..
          "• Current 'too close' threshold in ms: %d\n\n" ..
          "No transient markers were added to the selected region(s)\n" ..
          "because only conflicting (i.e. too close) transients\n" ..
          "would have been added.",
          trans_mark_not_added_counter,
          ignore_thresh_ms
        ),
        LuaDialog.MessageType.Info,
        LuaDialog.ButtonType.Close
      ):run()

    else

      LuaDialog.Message(
        "No transients needed!",
        string.format(
          "No transient markers were added to the selected region(s)\n" ..
          "because no obvious, percussive transients were detected."
        ),
        LuaDialog.MessageType.Info,
        LuaDialog.ButtonType.Close
      ):run()

    end

  end

  ----------------------------------------------------------------------------------------------------------------------------------------
  ----------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- Option 3: Align Globally -------------------------------------------------------
  ----------------------------------------------------------------------------------------------------------------------------------------
  ----------------------------------------------------------------------------------------------------------------------------------------

  if main_editing_option == "align_global" then

    Session:save_state("", false, false, false, false, false)

    local no_selection = manifest_no_selection_dialog()
    local midi_selection = manifest_midi_selection_dialog()

    if no_selection or midi_selection then
      return
    end

    local trans_exist = false
    local some_region_locked = false
    local locked_regions_table = {}
    local locked_regions = 0 -- Counter.

    -- Initial checks:
    for region in sel_regions:iter() do

      if region:locked() then
        table.insert(locked_regions_table, region)
        some_region_locked = true
        locked_regions = locked_regions + 1
      end

      if region:has_transients() then
        trans_exist = true -- Only need one, but won't break loop now, for locked_regions_table, etc...
      end

    end

    if not trans_exist then

      LuaDialog.Message(
        "No existing transient markers!",
        string.format(
          "There are currently no (visible) transient markers\n" ..
          "on the selected region(s), and therefore none to process.\n\n" ..
          "Press \"Close\" to return to the main window."
        ),
        LuaDialog.MessageType.Info,
        LuaDialog.ButtonType.Close
      ):run()

      goto show_main_dialog -- Return to the main/initial window.

    end

    ::show_align_global_dialog::

    local no_current_gl = false
    local septuplet_use = false

    local align_global_dialog = LuaDialog.Dialog(
      "Align Globally",
      {
      { type = "heading", title = "Please select which grid(s) you would like to align the selected region(s) to:"},
      { type = "dropdown",
        key = "grid_lines_primary",
        title = "Primary Grid",
        values = {
          ["01: The current, visible grid lines"] = "current_gl",
          ["02: Bar"] = "bar",
          ["03: 1/4 Note"] = "1-4",
          ["04: 1/8 Note"] = "1-8",
          ["05: 1/16 Note"] = "1-16",
          ["06: 1/32 Note"] = "1-32",
          ["07: 1/64 Note"] = "1-64",
          ["08: 1/128 Note"] = "1-128",
          ["09: 1/3 (8th triplet)"] = "1-3",
          ["10: 1/6 (16th triplet)"] = "1-6",
          ["11: 1/12 (32nd triplet)"] = "1-12",
          ["12: 1/24 (64th triplet)"] = "1-24",
          ["13: 1/5 (8th quintuplet)"] = "1-5",
          ["14: 1/10 (16th quintuplet)"] = "1-10",
          ["15: 1/20 (32nd quintuplet)"] = "1-20"
          --["16: 1/7 (8th septuplet)"] = "1-7",
          --["17: 1/14 (16th septuplet)"] = "1-14", -- Leave here for when septuplets are fixed, one day, maybe...
          --["18: 1/28 (32th septuplet)"] = "1-28"
        },
        default = grid_lines_primary -- Defined towards the top of the script, FYI.
      },
      { type = "dropdown",
        key = "grid_lines_secondary",
        title = "Secondary Grid",
        values = {
          ["01: None"] = "none",
          ["02: Bar"] = "bar",
          ["03: 1/4 Note"] = "1-4",
          ["04: 1/8 Note"] = "1-8",
          ["05: 1/16 Note"] = "1-16",
          ["06: 1/32 Note"] = "1-32",
          ["07: 1/64 Note"] = "1-64",
          ["08: 1/128 Note"] = "1-128",
          ["09: 1/3 (8th triplet)"] = "1-3",
          ["10: 1/6 (16th triplet)"] = "1-6",
          ["11: 1/12 (32nd triplet)"] = "1-12",
          ["12: 1/24 (64th triplet)"] = "1-24",
          ["13: 1/5 (8th quintuplet)"] = "1-5",
          ["14: 1/10 (16th quintuplet)"] = "1-10",
          ["15: 1/20 (32nd quintuplet)"] = "1-20"
          --["16: 1/7 (8th septuplet)"] = "1-7",
          --["17: 1/14 (16th septuplet)"] = "1-14", -- Leave here for when septuplets are fixed, one day, maybe...
          --["18: 1/28 (32th septuplet)"] = "1-28"
        },
        default = grid_lines_secondary
      },
      { type = "label", title = ""} -- Spacer.
      }
    )

    local align_global_result = align_global_dialog:run()
    if not align_global_result then return end

    local grid_lines_primary_choice = align_global_result["grid_lines_primary"]
    prim_gl_code, prim_gl_name = get_beat_div_code_and_name(grid_lines_primary_choice) -- Convert to a usable number code...

    -- Now check if there are any current/visible grid lines, if that's what was desired:
    if prim_gl_code == 0 then
      no_current_gl = true
    end

    local grid_lines_secondary_choice = align_global_result["grid_lines_secondary"]
    sec_gl_code, sec_gl_name = get_beat_div_code_and_name(grid_lines_secondary_choice) -- Same.

    if prim_gl_code == 7 or prim_gl_code == 14 or prim_gl_code == 28 then
      septuplet_use = true
    end

    if no_current_gl then
      manifest_no_current_gl_dialog()
      return
    end

    if prim_gl_code == sec_gl_code then
      manifest_same_grid_dialog()
      goto show_align_global_dialog
    end

    if septuplet_use then
      manifest_septuplet_dialog()
      return
    end

    local total_regions,
          total_trans,
          total_trans_ahead,
          total_trans_lag,
          total_prim_gl_trans,
          total_sec_gl_trans,
          average_discrepancy,
          average_trans_ahead,
          average_trans_lag,
          worst_trans_ahead,
          worst_trans_lag,
          perf_matches,
          near_perf_matches =
            get_trans_analysis(sel_regions, prim_gl_code, sec_gl_code) -- Give it the *current selection*, which is fine in this case.

    local average_discrepancy_round = round_samples(average_discrepancy)

    if average_discrepancy_round > 1 or average_discrepancy_round < -1 then -- Only reposition regions if they need to be *by more than 1 sample* in either direction!

      local lock_option
      if some_region_locked then
        lock_option = manifest_lock_dialog()
        if not lock_option then
          goto show_main_dialog ----------------------------------
        end
      end

      -- Unlock locked regions:
      if lock_option == "unlock_lock" or lock_option == "unlock_lock_all" or lock_option == "unlock" then
        for _, region in ipairs(locked_regions_table) do
          region:set_locked(false)
        end
      end

      local failed_region = false

      -- 'CORE OPERATION' HERE:
      -- Now change all of the selected regions' positions by the exact same amount:
      for region in sel_regions:iter() do

        local region_position = region:position():samples()
        local new_region_position = region_position - average_discrepancy_round -- May adjust the region_position *positively or negatively*.

        region:set_position(Temporal.timepos_t(new_region_position)) -- Have to wrap in "Temporal.timepos_t"; doesn't take samples directly; also requires a whole integer.

        local new_position_confirm = region:position():samples()

        if new_position_confirm ~= new_region_position then -- Check if repositioning of this region was successful...
          failed_region = true
          --print("REGION REPOSITIONING FAILED!") --------------------- debug!
        end

      end

      -- Now re-run the function to gather *new* data:
      local new_total_regions,
            new_total_trans,
            new_total_trans_ahead,
            new_total_trans_lag,
            new_total_prim_gl_trans,
            new_total_sec_gl_trans,
            new_average_discrepancy,
            new_average_trans_ahead,
            new_average_trans_lag,
            new_worst_trans_ahead,
            new_worst_trans_lag,
            new_perf_matches,
            new_near_perf_matches,
            new_unable_to_process =
              get_trans_analysis(sel_regions, prim_gl_code, sec_gl_code)

      -- Now re-lock whatever regions accordingly:
      if lock_option == "unlock_lock" then
        for _, region in ipairs(locked_regions_table) do -- Re-lock just formerly-locked regions...
          region:set_locked(true)
        end
      elseif lock_option == "unlock_lock_all" then
        for region in sel_regions:iter() do -- Re-lock/lock ALL selected regions...
          region:set_locked(true)
        end
      end

      -- Convert stuff for the popup:
      local average_discrepancy_round_inv = average_discrepancy_round * -1
      local average_discrepancy_round_ms = (average_discrepancy_round / sample_rate) * 1000
      local average_discrepancy_round_ms_inv = average_discrepancy_round_ms * -1

      local new_average_trans_ahead_round = round_samples(new_average_trans_ahead)
      local new_average_trans_ahead_round_ms = (new_average_trans_ahead_round / sample_rate) * 1000
      local new_average_trans_lag_round = round_samples(new_average_trans_lag)
      local new_average_trans_lag_round_ms = (new_average_trans_lag_round / sample_rate) * 1000

      local new_worst_trans_ahead_ms = (new_worst_trans_ahead / sample_rate) * 1000
      local new_worst_trans_lag_ms = (new_worst_trans_lag / sample_rate) * 1000

      -- Create conditional text:
      local lock_text = ""

      if some_region_locked then
        if lock_option == "unlock_lock" then
          lock_text = tostring("• Positionally-locked regions restored: " .. locked_regions .. "\n")
        elseif lock_option == "unlock" then
          lock_text = tostring("• Unlocked regions: " .. locked_regions .. "\n")
        end
      end

      local lag_ahead_text1 = "early by"  -- Makes more sense (as opposed to "ahead by") given the *negative* sign, maybe.
      local lag_ahead_text2 = "pushed later"

      if average_discrepancy_round > 0 then
        lag_ahead_text1 = "lagging by"
        lag_ahead_text2 = "brought forward"
      end

      local new_prim_gl_text = "" -- Only display this conditional text, too, if the secondary grid is not "none"/0.
      local new_sec_gl_text = "" -- Conditional text relevant to the secondary 'grid lines' choice, if any.

      if sec_gl_code ~= 0 then -- Keep sec_gl_text blank if "none" (i.e. -> 0) was selected as the secondary grid choice.
        new_prim_gl_text = tostring("\n• Total TMs closest to a primary GL: " .. new_total_prim_gl_trans)
        new_sec_gl_text = tostring("\n• Total TMs closest to a secondary GL: " .. new_total_sec_gl_trans)
      end

      if not failed_region then

        LuaDialog.Message(
          "Repositioning successful!",
          string.format(
            "• The average misalignment of transient-markers (TMs) to\n" ..
            "grid-lines (GLs) was %s %.2f ms (%d sample(s)).\n" ..
            "The selection has now been %s by\n" ..
            "%.2f ms (%d sample(s)) to counteract this.\n\n" ..
            "• Primary Grid Used: %s\n" ..
            "• Secondary Grid Used: %s\n\n" ..
            "• Total selected/repositioned regions: %d\n" ..
            "%s" .. -- Locked-regions-related text...
            "• Total TMs: %d\n" ..
            "• New total TMs ahead: %d\n" ..
            "• New total TMs lagging: %d" .. -------------- Change to "behind"? -------------- Consider changing ALL instances of "lag"/"lagging"...
            "%s" .. -- Conditional lines if a secondary grid was used at all...
            "%s" ..
            "\n\n• New ahead TMs average: %.2f ms (%.2f samples)\n" ..
            "• New lagging TMs average: %.2f ms (%.2f samples)\n" ..
            "• New worst-case ahead TM: %.2f ms (%d samples)\n" ..
            "• New worst-case lagging TM: %.2f ms (%d samples)\n\n" ..
            "• New perfect TM-to-GL matches: %d\n" ..
            "• New near-perfect TM-to-GL matches (within %d samples): %d\n",
            lag_ahead_text1,
            average_discrepancy_round_ms,
            average_discrepancy_round,
            lag_ahead_text2,
            average_discrepancy_round_ms_inv, -- 'Inverted' value here to make it make sense, of course...
            average_discrepancy_round_inv, -- This one too.
            prim_gl_name,
            sec_gl_name,
            total_regions, -- Total before is still the same as total 'new'/after...
            lock_text,
            total_trans,
            new_total_trans_ahead,
            new_total_trans_lag,
            new_prim_gl_text, -- Conditional.
            new_sec_gl_text, -- Conditional.
            new_average_trans_ahead_round_ms,
            new_average_trans_ahead_round,
            new_average_trans_lag_round_ms,
            new_average_trans_lag_round,
            new_worst_trans_ahead_ms,
            new_worst_trans_ahead,
            new_worst_trans_lag_ms,
            new_worst_trans_lag,
            new_perf_matches,
            near_perf_match_thresh_samp_round, -- Specify the threshold amount in samples.
            new_near_perf_matches
          ),
          LuaDialog.MessageType.Info,
          LuaDialog.ButtonType.Close
        ):run()

      else -- Repositioning failed; -SUPER unlikely...

        print("-Something went wrong! -Repositioning failed!") --------------------------------- debug!

      end

    else -- Means that average_discrepancy_round is somewhere between -0.5 and 0.5 (-before rounding), -too small to care about.  If we instead *allowed*
         -- for repositioning in these cases, we could shift the selection forward a sample, and then backward a sample *indefinitely* ... -___-
      LuaDialog.Message(
        "No movement required!",
        string.format(
          "The selection is 'perfectly', globally aligned to the\n" ..
          "current tempo-map/grid.  In other words, when compared\n" ..
          "to the current grid lines, the overall, combined/average\n" ..
          "deviation of all transients within the selection is\n" ..
          "less than 1 sample.\n\n" ..
          "Press \"Close\" to return to the main window."
        ),
        LuaDialog.MessageType.Info,
        LuaDialog.ButtonType.Close
      ):run()

      goto show_main_dialog -- Return to the main/initial window.

    end

  end

  ---------------------------------------------------------------------------------------------------------------------------------------------------
  ---------------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- Option 4: Split, Align, & Crossfade -------------------------------------------------------
  ---------------------------------------------------------------------------------------------------------------------------------------------------
  ---------------------------------------------------------------------------------------------------------------------------------------------------

  if main_editing_option == "split_align_cross" then

    Session:save_state("", false, false, false, false, false)

    local no_selection = manifest_no_selection_dialog()
    local midi_selection = manifest_midi_selection_dialog()

    if no_selection or midi_selection then
      return
    end

    local trans_exist = false -- Basic check to bypass main loop if no TMs are present.

    local no_tm_regions_counter = 0 -- Counters...
    local single_tm_regions_counter = 0
    local multi_tm_regions_counter = 0 -- Need to detect if at least one selected region has *multiple TMs*. -Otherwise,
                                       -- no splitting can take place! -> Then recommend to use 'Adjust Alignment' or w/e.
    local some_region_locked = false
    local no_current_gl = false -- Used for checking if *current/visible* grid lines are desired to be used, yet nonexistent.
    local septuplet_use = false

    -- Initial checks:
    for region in sel_regions:iter() do

      local user_transients, ardour_transients = differentiate_transients(region)

      if #user_transients == 0 then
        no_tm_regions_counter = no_tm_regions_counter + 1 -- Not sure if I'll actually use this counter.
      elseif #user_transients == 1 then
        trans_exist = true
        single_tm_regions_counter = single_tm_regions_counter + 1
      elseif #user_transients > 1 then
        trans_exist = true
        multi_tm_regions_counter = multi_tm_regions_counter + 1
      end

      if region:locked() then
        some_region_locked = true -- No need to count or store the locked ones in a table this time. -Will just unlock all.
      end

    end

    -- ...
    -- Thought about using get_trans_analysis here to check if the selection had been globally aligned, and then warning the
    -- user about it if average_discrepancy ~= 0 (-or near 0). -The 'problem' here is that 'global alignment' is only relevant
    -- to the *exact* set of regions used DURING global alignment... -So a potential popup about it here would come-up basically
    -- 100% of the time that a selection here didn't match the exact selection used prior for global alignment, which would
    -- likely be a common scenario... (-Not to mention that global alignment operations might be skipped altogether for most
    -- editors/mixers who aren't me, i.e. with my specific recordings/editing requirements. :P)

    -- Therefore, I think it's best to keep these two steps/operations essentially completely separate... However, some kind
    -- of alternative did occur to me briefly, namely keeping track of global alignment via a *field* in the local TSV file.
    -- This would require saving (and probably updating) entries into the local TSV for ANY global alignment operation...
    -- Still, even with that, regions marked in the TSV as 'globally aligned' could have been manually moved in the editor
    -- at some later point, so including such a field would be more or less pointless. (TD: 2026-12-31)

    ::show_split_align_cross_dialog::

    if not trans_exist then

      LuaDialog.Message(
        "No existing transient markers!",
        string.format(
          "There are currently no (visible) transient markers\n" ..
          "on the selected region(s), and therefore none to split."
        ),
        LuaDialog.MessageType.Info,
        LuaDialog.ButtonType.Close
      ):run()

      return

    elseif multi_tm_regions_counter == 0 then

      LuaDialog.Message(
        "No regions with multiple transient markers!",
        string.format(
          "Your selection does not contain a single region with multiple\n" ..
          "transient markers, and therefore there is nothing to split.\n\n" ..
          "If you wish to alter the alignment of already-split regions,\n" ..
          "try using the \"5: Adjust Alignment\" editing option instead.\n\n" ..
          "Press \"Close\" to return to the main window."
        ),
        LuaDialog.MessageType.Info,
        LuaDialog.ButtonType.Close
      ):run()

      goto show_main_dialog -- Return to the main/initial window.

    elseif multi_tm_regions_counter >= 1 then -- Being explicit.(?)

      local lock_text = ""

      if some_region_locked then
        lock_text = "Note: Any locked regions will be unlocked to perform this operation."
      end

      local split_align_cross_dialog = LuaDialog.Dialog(
        "Split, Align, & Crossfade",
        {
        { type = "label", title = lock_text},
        { type = "heading", title = "Split Setting:"},
        { type = "label", title = "How much guaranteed, minimum time should there be between the"},
        { type = "label", title = "end of a crossfade/overlap and the onset of a transient marker?"},
        { type = "number", key = "protect_before_tm_ms", title = "Protect Before (ms)",  min = 0, max = 1000, step = 1, digits = 1, default = protect_before_tm_ms }, ----- What does "step" do exactly? Hmm...
        -- Also could include a box for earlier_reg_extra_after_sp_ms ??? -------------------------------
        { type = "label", title = ""}, -- Spacer.
        { type = "label", title = ""}, -- Spacer.
        { type = "heading", title = "Alignment Settings:"},
        --{ type = "label", title = "Select the alignment grid(s), and \"Misalignment %\":"},
        { type = "dropdown",
          key = "grid_lines_primary",
          title = "Primary Grid",
          values = {
            ["01: The current, visible grid lines"] = "current_gl",
            ["02: Bar"] = "bar",
            ["03: 1/4 Note"] = "1-4",
            ["04: 1/8 Note"] = "1-8",
            ["05: 1/16 Note"] = "1-16",
            ["06: 1/32 Note"] = "1-32",
            ["07: 1/64 Note"] = "1-64",
            ["08: 1/128 Note"] = "1-128",
            ["09: 1/3 (8th triplet)"] = "1-3",
            ["10: 1/6 (16th triplet)"] = "1-6",
            ["11: 1/12 (32nd triplet)"] = "1-12",
            ["12: 1/24 (64th triplet)"] = "1-24",
            ["13: 1/5 (8th quintuplet)"] = "1-5",
            ["14: 1/10 (16th quintuplet)"] = "1-10",
            ["15: 1/20 (32nd quintuplet)"] = "1-20"
            --["16: 1/7 (8th septuplet)"] = "1-7",
            --["17: 1/14 (16th septuplet)"] = "1-14", -- Leave here for when septuplets are fixed, one day, maybe...
            --["18: 1/28 (32th septuplet)"] = "1-28"
          },
          default = grid_lines_primary -- Also defined towards the top of the script, FYI.
        },
        { type = "dropdown",
          key = "grid_lines_secondary",
          title = "Secondary Grid",
          values = {
            ["01: None"] = "none",
            ["02: Bar"] = "bar",
            ["03: 1/4 Note"] = "1-4",
            ["04: 1/8 Note"] = "1-8",
            ["05: 1/16 Note"] = "1-16",
            ["06: 1/32 Note"] = "1-32",
            ["07: 1/64 Note"] = "1-64",
            ["08: 1/128 Note"] = "1-128",
            ["09: 1/3 (8th triplet)"] = "1-3",
            ["10: 1/6 (16th triplet)"] = "1-6",
            ["11: 1/12 (32nd triplet)"] = "1-12",
            ["12: 1/24 (64th triplet)"] = "1-24",
            ["13: 1/5 (8th quintuplet)"] = "1-5",
            ["14: 1/10 (16th quintuplet)"] = "1-10",
            ["15: 1/20 (32nd quintuplet)"] = "1-20"
            --["16: 1/7 (8th septuplet)"] = "1-7",
            --["17: 1/14 (16th septuplet)"] = "1-14", -- Leave here for when septuplets are fixed, one day, maybe...
            --["18: 1/28 (32th septuplet)"] = "1-28"
          },
          default = grid_lines_secondary
        },
        -- Experimental; looks cool, but it's hard to adjust precisely... -wait, arrows!: :)
        { type = "slider", key = "misalign_percent", title = "Misalignment %", min = -250, max = 250,
          scalepoints = {[-250] = "Max Inv", [-100] = "Inv", [0] = "Perfect", [100] = "Orig", [250] = "Max Orig"}, default = misalign_percent
        },
        { type = "label", title = "E.G.: 0% is full alignment, while 100% won't reposition the selection at all." },
        -- I suppose *globally-aligned* transients should have approx. equal amounts of TMs *before* and *after* grid lines, no?
        -- 'Cause if all (or most) were either before or after, then a negative value here would be a 'weird equivalent' to simply *nudging*:
        { type = "label", title = "Other values can 'invert' the misalignment, or make it worse for creative effect." }, ------- affect?
        { type = "label", title = "(Use the arrow keys for precise selection.)" },
        { type = "label", title = ""}, -- Spacer.
        { type = "label", title = ""}, -- Spacer.
        { type = "heading", title = "Crossfade Settings:"},
        { type = "number", key = "crossfade_ms", title = "Crossfade Length (ms)",  min = 0.1, max = 1000, step = 1, digits = 1, default = crossfade_ms }, ------------
        { type = "dropdown",
          key = "fade_shape",
          title = "Crossfade Shape",
          values = {
            ["1: Linear"] = "FadeLinear",
            ["2: Constant Power"] = "FadeConstantPower",
            ["3: Symmetric"] = "FadeSymmetric",
            ["4: Slow"] = "FadeSlow",
            ["5: Fast"] = "FadeFast"
          },
          default = fade_shape
        },
        { type = "label", title = ""} -- Spacer.
        }
      )
    
      local split_align_cross_result = split_align_cross_dialog:run()
      if not split_align_cross_result then return end

      -- Establish (and convert) user choices:
      local protect_before_tm_ms_choice = split_align_cross_result["protect_before_tm_ms"] -- Using local to keep these scoped here...
      if protect_before_tm_ms_choice ~= protect_before_tm_ms then -- Mutate all accordingly...
        protect_before_tm_samp = (protect_before_tm_ms_choice / 1000) * sample_rate
        protect_before_tm_samp_round = round_samples(protect_before_tm_samp)
      end

      local grid_lines_primary_choice = split_align_cross_result["grid_lines_primary"]
      prim_gl_code, prim_gl_name = get_beat_div_code_and_name(grid_lines_primary_choice) -- Convert to a usable number code...

      -- Now check if there are any current/visible grid lines, if that's what was desired:
      if prim_gl_code == 0 then
        no_current_gl = true
      end

      local grid_lines_secondary_choice = split_align_cross_result["grid_lines_secondary"]
      sec_gl_code, sec_gl_name = get_beat_div_code_and_name(grid_lines_secondary_choice) -- Same.

      if prim_gl_code == 7 or prim_gl_code == 14 or prim_gl_code == 28 then
        septuplet_use = true
      end

      local misalign_percent_choice = split_align_cross_result["misalign_percent"] -- Mutates misalign_percent accordingly.
      if misalign_percent_choice ~= misalign_percent then -- Placing in an 'if ... then' for consistency...
        misalign_percent = misalign_percent_choice
        misalign_frac = misalign_percent / 100 -- Mutate to a value between -2.50 and +2.50.
      end

      local crossfade_ms_choice = split_align_cross_result["crossfade_ms"]
      if crossfade_ms_choice ~= crossfade_ms then
        crossfade_samp = (crossfade_ms_choice / 1000) * sample_rate
        crossfade_samp_round = round_samples(crossfade_samp)
      end

      fade_shape = split_align_cross_result["fade_shape"]

    end

    ----------------------------------------------------------------------------------------------------------------------------------
    -------------------------------------------------- FINAL CHECKS & INITIAL SETUP --------------------------------------------------
    ----------------------------------------------------------------------------------------------------------------------------------

    if no_current_gl then
      manifest_no_current_gl_dialog()
      return
    end

    if prim_gl_code == sec_gl_code then
      manifest_same_grid_dialog()
      goto show_split_align_cross_dialog
    end

    if septuplet_use then
      manifest_septuplet_dialog()
      return
    end

    if some_region_locked then
      for region in sel_regions:iter() do
        region:set_locked(false)
      end
    end

    -- Establish our main tsv_entries table, which will soon hold all its current region entries, plus new (child/parent) ones:
    local tsv_entries = get_tsv_entries() --------------------------------------------------

    for key, value in pairs(tsv_entries) do
      print(key, value)
    end

    --get_tsv_entries() -- Calling get_tsv_entries fills tsv_entries with existing region entries, if any.

    if debug_pause and debug_pause_popup("SAC: Initial Setup") then return end

    --------------------------------------------------------------------------------------------------------------------------------
    -------------------------------------------------- ESTABLISH 'PARENT' REGIONS --------------------------------------------------
    --------------------------------------------------------------------------------------------------------------------------------

    -- Going to first establish a "parents" table to conveniently package relevant
    -- info, and thus ditch relying on the current selection entirely:
    local parents = {}
    local parent_tsv_entries = {}

    for parent in sel_regions:iter() do

      local parent_id = parent:to_stateful():id():to_s()
      local parent_pl = parent:playlist()

      local parent_len = parent:length():samples()
      local parent_start = parent:start():samples()
      local parent_end = parent_start + parent_len -- The 'invisible' (i.e. 'start sample distance') + visible length.

      local parent_pos = parent:position():samples()
      local parent_full_pos = parent_pos - parent_start -- This is the absolute samp position if you simply extended the left-side out as far as possible.
                                                        -- Could be negative, btw, e.g. if the region is near 0 on the timeline. -Shouldn't be harmful though.
      local user_transients = {}
      local split_positions = {}

      if parent:has_transients() then -- We simply won't clone (or save to the TSV(?)) regions that originally had no TMs...
    
        -- Call differentiate_transients ONCE for this original parent region:
        user_transients = differentiate_transients(parent) -- Don't need or care about any returned ardour_transients, btw.

        if #user_transients > 1 then -- I think I'll now NOT include/clone/manipulate regions with just one TM.
                                     -- I shouldn't ever even select a 1-TM region if I'm executing the 'SAC' logic anyway.
          parents[#parents + 1] = {
            parent_reg = parent,
            parent_id = parent_id,
            parent_pl = parent_pl,

            parent_pos = parent_pos,
            parent_full_pos = parent_full_pos,
            parent_len = parent_len,
            parent_start = parent_start,
            parent_end = parent_end,

            user_transients = user_transients
          }

        end

        local region_type = "Parent" -- Includes "Parents" that include only ONE TM... -Seems okay? -------------------
        local region_id = parent_id
        local parent_id = "Irrelevant"
        local pos_orig = parent_pos
        local len_orig = parent_len
        local start_orig = parent_start
        local end_orig = parent_end
        local pos_new = parent_pos
        local len_new = parent_len
        local start_new = parent_start
        local end_new = parent_end
        local misalign_frac = "Irrelevant" -- Since we're contructing a string here, it should be okay to use "Irrelevant" instead of some number (e.g. 0).
        local relative_tm = "Irrelevant"
        local relative_sp = "Irrelevant"
        local relative_gl = "Irrelevant"
        local closest_gl_type = "Irrelevant"
        local safe_to_operate_on = true -- Use true for parents? -nil, maybe? -Can I use nil for a boolean? --------------------------

        local parent_entry_info = string.format(
        --  1   2   3   4   5   6   7   8   9  10  11  12  13  14  15  16  17
          "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s",
          region_type, -- 1
          region_id, -- 2
          parent_id, -- 3
          pos_orig, -- 4
          len_orig, -- 5
          start_orig, -- 6
          end_orig, -- 7
          pos_new, -- 8
          len_new, -- 9
          start_new, -- 10
          end_new, -- 11
          misalign_frac, -- 12
          relative_tm, -- 13
          relative_sp, -- 14
          relative_gl, -- 15
          closest_gl_type, -- 16
          safe_to_operate_on -- 17
        )

        --print(parent_entry_info) ------------------------------- debug

        -- Use our find_tsv_entry function to check for this entry in the TSV:
        if not find_tsv_entry(tsv_entries, region_id) then
          table.insert(tsv_entries, { -- Add it to tsv_entries if it's new...
            region_type = region_type, -- Used for adding gaps between entries in the tsv file...
            region_id = region_id,
            fields_string = parent_entry_info -- Main entry string.
          })
        end

      end

    end

    -- Now ensure that parents are sorted from earliest to latest:
    table.sort(parents, function(a, b)
      return a.parent_pos < b.parent_pos
    end)

    if debug_pause and debug_pause_popup("SAC: Establish Parent Regions") then return end

    -------------------------------------------------------------------------------------------------------------------------------
    -------------------------------------------------- VIRTUALLY 'SPLIT' REGIONS --------------------------------------------------
    -------------------------------------------------------------------------------------------------------------------------------

    -- This script will clone new "child" regions into existence soon.  But first we
    -- need to collect and carefully manipulate all the relevant info for each...

    --[[----- COMMENTS ON AN ALTERNATIVE I'VE NOW ABANDONED: -----
            Now, why are we not using split_regions() over and over again upon *existing*, *live* regions?
        Well, I tried that approach for about a week, and Ardour kept crashing on me, with macOS reporting:
        "Assertion failed: (pos >= psamples), function read_at, file audioregion.cc, line 697."...
        With my current level of skill/knowledge, I could not pinpoint exactly where or why it was failing
        in this way.  But I suspect it had something to do with just manipulating *live* (i.e. existing-on-
        a-current-playlist) regions. -Just too many operations done too fast upon 'living' regions likely meant
        a higher likelihood of mismatch between where one processing thread(?) expected a region to be, and
        where it now actually was.
            Anyway, the 'solution' should be to instead simply erase the original 'parent' regions, and clone new
        'children' into existence. -The new clones can be fully manipulated *before* being added to the actual
        playlist... -And doing so was incredbily crash-proof when it came to AudioClipboard doing the same thing
        for its Paste logic.
            As much as it bothers me that I have to now re-write this logic, it is what it is... :/
    --]]

    --                         -A division...       An example of the 'parent-child' relationship:
    --                               |
    --  Parent:  |                   v                         <-- Parent -->                                                         |
    -- Children: |    First Child    |        Child-2       |      Child-3      |         Child-4          | Child-5 |   Last Child   |
    -- Waveform: [----------TM-------|-TM-------------------|-TM----------------|-TM-----------------------|-TM------|-TM-------------]
    --                    ^ Notice here how we do not 'split' (/separate) in front of a *First Child's* TM.


    -- No actual repositioning/trimming/etc. is occuring here (-yet-) of course...
    -- -Just manipulating numbers and then putting them into the "children" table.
    -- ...
    -- .....
    -- So, I eventually learned that trying to do all of this in one go is absolutely nightmarish to keep track of... -___-
    -- So instead, I'm going to create and mutate the "child" regions in individual passes (-similar the the previous code I attempted).
    -- This will be easier to maintain for the future as well:

    -- Our main, child-data-containing table:
    local children = {}

    for _, parent in ipairs(parents) do

      -- Establish various parent region attributes:
      local parent_id = parent.parent_id
      local parent_pl = parent.parent_pl

      local parent_pos = parent.parent_pos
      local parent_full_pos = parent.parent_full_pos
      local parent_len = parent.parent_len
      local parent_start = parent.parent_start
      local parent_end = parent.parent_end

      local user_transients = parent.user_transients -- Should now be *2* TMs minimum!
      local user_trans_total = #user_transients -- Establish total # of TMs.

      -- Establish the variables for interacting with the previous child processed:
      local prev_child_pos_orig = nil
      local prev_child_start_orig = nil

      for transient_index, transient in ipairs(user_transients) do -- There will be *one child per TM*, so we can start a loop based on user_transients...

        if transient_index == 1 then -- Unique handling for 'first children'; ignore any previous child...
          
          --[[------- 'GOALS'/FLOW FOR THIS LOOP: -------

          1. Establish the first child's left-side start based on where its SP needs to be. -If no extension needed, leave it alone.
          2. Set its data as 'prev_child...' data.
          3. Establish the next (middle) child's left-side start based on where *its* SP needs to be.
            -This will serve as an imaginary 'split position'.
          4. Establish the previous child's *initial* length & end based on this imaginary 'split position'.
          5. Update the previous child's data in "children".
          6. Add the current child's data to "children".
          7. Set the current child's data as 'prev_child...' data.
          (-Repeat steps 3-7 until all children of this parent are dealt-with (-skipping step 7 if current = final child).)

          ------- Some Definitions: -------

          • "orig" in a field name stands for "original", and refers to information concerning the *earliest 'virtual' split position*.
            In other words, by using the "orig" data, one should be able to reconstruct child regions that would perfectly match
            the original parents, sample-for-sample (-even given earlier regions extending 'under' later ones).
          • "new" fields refer to data that reflect the current position/length/etc. of a region, all of which depend on several
            user-defined variable (e.g. misalign_percent).
          • A 'child_end_...' field is the sample-distance from the beginning of the 'full/zero start' of a region
            (-full possible extension left), to the end of what's actually visible as 'region waveform'.
          • Any 'relative_...' field is also a "relative" sample-distance to this 'full/zero start' of a region.
            This is helpful for future re-scanning logic (etc.) because, as opposed to using absolute sample positions,
            regions can be moved around manually with relative amounts remaining (potentially) identical.

          --]]

          ---------------------------------------------------------------
          ------------------------- FIRST CHILD -------------------------
          ---------------------------------------------------------------

          -- A first child will have its position and 'start' established based on the parent's.

          local region_type = "FirstChild"

          local child_pos_orig = parent_pos -- Keep.
          local child_len_orig = nil -- Will determine when we get to the next child...
          local child_start_orig = parent_start -- Keep.
          local child_end_orig = nil -- Will determine when we get to the next child...

          -- Get the samp dist from the TM to the nearest grid line (GL); negative means the TM is ahead:
          local tm_to_gl_samp, closest_gl_type = get_discrepancy(transient, prim_gl_code, sec_gl_code)
          local tm_to_sp_samp = tm_to_gl_samp * misalign_frac -- Multiply by the user-defined 'misalignment' amount.
          local tm_to_sp_samp_round = round_samples(tm_to_sp_samp) -- Round it to the nearest whole sample.

          local relative_tm = transient - child_pos_orig + child_start_orig
          local relative_sp = relative_tm - tm_to_sp_samp_round
          local relative_gl = relative_tm - tm_to_gl_samp
  
          local safe_pos = transient - tm_to_sp_samp_round - min_before_sp_samp_round -- Establish the MINIMUM 'safe' position required for ultimately applying the SP.
          local safe_to_operate_on = true
          
          if safe_pos < child_pos_orig then -- Have to extend the left-side of the region!

            -- Calculate how much extra length (in samples) we need to extend the start/left-side of the region by:
            local start_extension_needed = child_pos_orig - safe_pos
        
            -- Make sure there is enough space (-on the timeline AND in the region's waveform-) to extend backwards/left:
            if child_pos_orig >= start_extension_needed and child_start_orig >= start_extension_needed then
              child_pos_orig = child_pos_orig - start_extension_needed
              child_start_orig = child_start_orig - start_extension_needed
            else
              safe_to_operate_on = false -- Keep track of unsafe ones! ----------- Should skip these later, and add something in a popup! --------------
              child_pos_orig = child_pos_orig - child_start_orig -- Extend position and start to as far-left as possible.
              child_start_orig = 0
            end
  
          end
  
          children[#children + 1] = {
            parent_id = parent_id,
            parent_pl = parent_pl, -- Current playlist of the parent.
            parent_pos = parent_pos,

            --child_reg = nil, -- The exact 'region' object; will determine after cloning... -----------------------------------
            child_id = nil, -- Same.
            child_type = region_type,

            child_pos_orig = child_pos_orig,
            child_len_orig = nil,
            child_start_orig = child_start_orig,
            child_end_orig = nil,

            child_pos_new = child_pos_orig, -- Setting these "new" ones as the "orig" ones, only for clone testing, really...
            child_len_new = child_len_orig, -- -But it's not a problem to keep it this way (-for each child_type-) for this loop.
            child_start_new = child_start_orig,
            child_end_new = child_end_orig,

            misalign_frac = misalign_frac,
            relative_tm = relative_tm, -- Samp dist relative to the 'full-start-left-edge' of the region!
            relative_sp = relative_sp, -- Same.
            relative_gl = relative_gl, -- Same; should = relative_sp when the child is 'virtually' aligned to the grid, later.
            closest_gl_type = closest_gl_type,

            safe_to_operate_on = safe_to_operate_on
          }

          -- Now, establish this first child's data (-just pos and start needed-) as the *previous* child's data:
          prev_child_pos_orig = child_pos_orig
          prev_child_start_orig = child_start_orig

        elseif transient_index < user_trans_total then -- I.E. not the last child region...

          ----------------------------------------------------------------
          ------------------------- MIDDLE CHILD -------------------------
          ----------------------------------------------------------------

          local region_type = "MiddleChild"

          local child_pos_orig = transient - protect_before_tm_samp_round - crossfade_samp_round -- Initial estimate.
          local child_len_orig = nil -- Determined w/ next child.
          local child_start_orig = child_pos_orig - parent_full_pos -- Initial estimate.
          local child_end_orig = nil -- Determined w/ next child.

          local tm_to_gl_samp, closest_gl_type = get_discrepancy(transient, prim_gl_code, sec_gl_code)
          local tm_to_sp_samp = tm_to_gl_samp * misalign_frac
          local tm_to_sp_samp_round = round_samples(tm_to_sp_samp)

          local relative_tm = transient - child_pos_orig + child_start_orig
          local relative_sp = relative_tm - tm_to_sp_samp_round
          local relative_gl = relative_tm - tm_to_gl_samp
  
          local safe_pos = transient - tm_to_sp_samp_round - min_before_sp_samp_round

          if safe_pos < child_pos_orig then -- Have to extend the left-side of the region!

            local start_extension_needed = child_pos_orig - safe_pos
  
            child_pos_orig = child_pos_orig - start_extension_needed
            child_start_orig = child_start_orig - start_extension_needed
  
          end -- No extension needed, at least for right now (-only later if there's a gap between two children).
  
          children[#children + 1] = {
            parent_id = parent_id,
            parent_pl = parent_pl,
            parent_pos = parent_pos,

            --child_reg = nil,
            child_id = nil,
            child_type = region_type,

            child_pos_orig = child_pos_orig,
            child_len_orig = child_len_orig,
            child_start_orig = child_start_orig,
            child_end_orig = child_end_orig,

            child_pos_new = child_pos_orig,
            child_len_new = child_len_orig,
            child_start_new = child_start_orig,
            child_end_new = child_end_orig,

            misalign_frac = misalign_frac,
            relative_tm = relative_tm,
            relative_sp = relative_sp,
            relative_gl = relative_gl,
            closest_gl_type = closest_gl_type,

            safe_to_operate_on = true -- Should ALWAYS be "safe" (to place a SP) for middle & final children.
          }

          -- Now determine/mutate the previous child's length & end data:
          local prev_child_len_orig = child_pos_orig - prev_child_pos_orig -- orig = original, which reflects the earliest virtual 'split' position.
          local prev_child_end_orig = prev_child_start_orig + prev_child_len_orig

          -- Update the relevant lengths/ends in the previous child...
          -- Using [#children - 1] should now point to the previous one:
          children[#children - 1].child_len_orig = prev_child_len_orig
          children[#children - 1].child_end_orig = prev_child_end_orig
          children[#children - 1].child_len_new = prev_child_len_orig
          children[#children - 1].child_end_new = prev_child_end_orig

          -- Establish prev_child... data:
          prev_child_pos_orig = child_pos_orig
          prev_child_start_orig = child_start_orig

        else -- For a last/final child of a parent region...

          --------------------------------------------------------------
          ------------------------- LAST CHILD -------------------------
          --------------------------------------------------------------

          -- A last child will have its "orig" length and end established based on the parent's.
          -- We'll also adjust the end and length of the previous child.

          local region_type = "LastChild"

          local child_pos_orig = transient - protect_before_tm_samp_round - crossfade_samp_round -- Initial estimates...
          local child_len_orig = parent_pos + parent_len - child_pos_orig
          local child_start_orig = child_pos_orig - parent_full_pos
          local child_end_orig = parent_end -- Also equal to child_start_orig + child_len_orig, but w/e.

          local tm_to_gl_samp, closest_gl_type = get_discrepancy(transient, prim_gl_code, sec_gl_code)
          local tm_to_sp_samp = tm_to_gl_samp * misalign_frac
          local tm_to_sp_samp_round = round_samples(tm_to_sp_samp)

          local relative_tm = transient - child_pos_orig + child_start_orig
          local relative_sp = relative_tm - tm_to_sp_samp_round
          local relative_gl = relative_tm - tm_to_gl_samp

          local safe_pos = transient - tm_to_sp_samp_round - min_before_sp_samp_round

          if safe_pos < child_pos_orig then

            local start_extension_needed = child_pos_orig - safe_pos

            child_pos_orig = child_pos_orig - start_extension_needed
            child_len_orig = child_len_orig + start_extension_needed
            child_start_orig = child_start_orig - start_extension_needed
            -- child_end_orig is not affected here, by start_extension_needed.

          end

          children[#children + 1] = {
            parent_id = parent_id,
            parent_pl = parent_pl,
            parent_pos = parent_pos,

            --child_reg = nil,
            child_id = nil,
            child_type = region_type,

            child_pos_orig = child_pos_orig,
            child_len_orig = child_len_orig,
            child_start_orig = child_start_orig,
            child_end_orig = child_end_orig,

            child_pos_new = child_pos_orig,
            child_len_new = child_len_orig,
            child_start_new = child_start_orig,
            child_end_new = child_end_orig,

            misalign_frac = misalign_frac,
            relative_tm = relative_tm,
            relative_sp = relative_sp,
            relative_gl = relative_gl,
            closest_gl_type = closest_gl_type,

            safe_to_operate_on = true
          }

          -- Determine & mutate the previous child's length & end data:
          local prev_child_len_orig = child_pos_orig - prev_child_pos_orig
          local prev_child_end_orig = prev_child_start_orig + prev_child_len_orig

          children[#children - 1].child_len_orig = prev_child_len_orig
          children[#children - 1].child_end_orig = prev_child_end_orig
          children[#children - 1].child_len_new = prev_child_len_orig
          children[#children - 1].child_end_new = prev_child_end_orig

        end

      end

    end

    if debug_pause and debug_pause_popup("SAC: Establish Child Regions") then return end

    --------------------------------------------------------------------------------------------------------------------------------
    -------------------------------------------------- VIRTUALLY ALIGN SPs to GLs --------------------------------------------------
    --------------------------------------------------------------------------------------------------------------------------------

    --[[------- 'GOALS'/FLOW FOR THIS LOOP: -------

    -- 1. Adjust the positional data for each child in "children" based on how it must move to align its SP with the nearest GL.
    -- 2. Update the child's data in "children".

    --]]

    for _, child in ipairs(children) do

      local child_pos_new = child.child_pos_new

      local relative_sp = child.relative_sp
      local relative_gl = child.relative_gl
      local dist_to_move = relative_sp - relative_gl -- Will = 0 of these two relative amounts happen to be identical.

      -- Mutate just these two, as all other length, start, and end values stay identical here:
      child_pos_new = child_pos_new - dist_to_move
      relative_gl = relative_gl + dist_to_move

      -- Now update them:
      child.child_pos_new = child_pos_new
      child.relative_gl = relative_gl

      if relative_gl ~= relative_sp then
        print("SP and GL are not aligned!") -------------------------------- debug!
        print("Relative SP: " .. relative_sp)
        print("Relative GL: " .. relative_gl)
      end

    end

    if debug_pause and debug_pause_popup("SAC: Virtually Align SPs to GLs") then return end

    -------------------------------------------------------------------------------------------------------------------------------
    -------------------------------------------------- VIRTUALLY ADJUST OVERLAPS --------------------------------------------------
    -------------------------------------------------------------------------------------------------------------------------------

    -- TO-DO: Also, this script should detect what layering/overlap setting(s) is currently in place, and warn the user (or flip it for them)
    -- if, say, 'Manual Layering' is currently active. -Also, is that a universal DAW thing?  That would (maybe?) suck if so... -___-
    -- Many things to consider!

    --[[------- 'GOALS'/FLOW FOR THIS LOOP: -------

    1. Establish any first child (of a parent) data as 'prev_child...' data, but don't mutate anything yet.
    2. Adjust the next child's front-end, if necessary, to cover a potential gap between it and the previous child.
    3. Adjust the length & end of the previous child to extend an amount (earlier_reg_extra_after_sp_ms) past the current child's GL.
    4. Update the previous child's data in "children".
    5. Add the current child's data to "children".
    6. Set the current child's data as 'prev_child...' data.
    (-Repeat steps 2-6 until all children of this parent are dealt-with (-skipping step 6 if current = final child).)

    --]]

    local prev_child = nil

    for _, child in ipairs(children) do

      local child_type = child.child_type

      if child_type ~= "FirstChild" then -- For each first child, ONLY set it as the previous one (via prev_child = child, below)
                                         -- and manipulate its "new" length (& end) during *the next region's* processing...
        local child_pos_new = child.child_pos_new
        local child_len_new = child.child_len_new
        local child_start_new = child.child_start_new
        local child_end_new = child.child_end_new -- The relative "end" does NOT change for the *CURRENT* child (-only previous).
  
        local relative_sp = child.relative_sp
        local relative_gl = child.relative_gl
        local gl_absol_samp_pos = child_pos_new - child_start_new + relative_gl

        local prev_child_pos_new = prev_child.child_pos_new
        local prev_child_len_new = prev_child.child_len_new
        local prev_child_end_new = prev_child.child_end_new

        local prev_child_absol_samp_end = prev_child_pos_new + prev_child_len_new

        if prev_child_absol_samp_end < child_pos_new then -- There's a gap between this child and the previous, so we need to extend 
                                                          -- the left-side 'start' of this child (-to prevent 'double transients').
          local start_extension = child_pos_new - prev_child_absol_samp_end

          child_pos_new = child_pos_new - start_extension
          child_len_new = child_len_new + start_extension
          child_start_new = child_start_new - start_extension
          -- child_end_new is not affected here.

          -- Now amend the saved values:
          child.child_pos_new = child_pos_new
          child.child_len_new = child_len_new
          child.child_start_new = child_start_new

        end

        -- Now calculate the desired/'necessary' extra length for the *PREVIOUS* child, and apply that amount:
        local prev_end_extension = gl_absol_samp_pos - prev_child_absol_samp_end + earlier_reg_extra_after_sp_samp_round

        prev_child_len_new = prev_child_len_new + prev_end_extension
        prev_child_end_new = prev_child_end_new + prev_end_extension

        prev_child.child_len_new = prev_child_len_new
        prev_child.child_end_new = prev_child_end_new

      end

      prev_child = child -- This will apply to ALL children, regardless of child_type.

    end

    if debug_pause and debug_pause_popup("SAC: Virtually Adjust Overlaps") then return end

    -------------------------------------------------------------------------------------------------------------------
    -------------------------------------------------- BEGIN UNDO COMMAND ------------------------------------------------
    -------------------------------------------------------------------------------------------------------------------

    Session:begin_reversible_command("Split, Align, & Crossfade")

    local add_undo = false
    local playlist_snapshots = {}
    local captured_playlists = {}

    -- Capture each affected playlist only once:
    for _, parent in ipairs(parents) do

      local parent_pl = parent.parent_pl

      if not captured_playlists[parent_pl] then

        captured_playlists[parent_pl] = true

        -- Clear previous change tracking:
        parent_pl:to_stateful():clear_changes()

        -- Capture the playlist's state BEFORE modifying it:
        playlist_snapshots[#playlist_snapshots + 1] =
          parent_pl:to_statefuldestructible()

      end

    end

    -------------------------------------------------------------------------------------------------------------------------------
    -------------------------------------------------- CLONE & SAVE THE CHILDREN --------------------------------------------------
    -------------------------------------------------------------------------------------------------------------------------------

    -- How to determine which should be FadeLinear, and which FadeConstant (or user-defined one)? Hmm...
    -- I.E., how to easily tell if certain side-by-side regions were not moved *relative* to eachother?
    -- ... Or, disregard this and just use FadeConstant (etc.) or FadeLinear for ALL fades? Hmm.....

    local some_region_was_unsafe = false

    for _, child in ipairs(children) do
  
      local parent_id = child.parent_id -- The region id to clone.
      local parent_pl = child.parent_pl -- The track playlist to add the clone to.

      local child_type = child.child_type

      local child_pos_new = child.child_pos_new
      local child_len_new = child.child_len_new
      local child_start_new = child.child_start_new

      local relative_sp = child.relative_sp
      local sp_absol_samp_pos = child_pos_new - child_start_new + relative_sp

      local safe_to_operate_on = child.safe_to_operate_on
  
      local base = ARDOUR.RegionFactory.region_by_id(PBD.ID(parent_id))
      local clone = ARDOUR.RegionFactory.clone_region(base, false, false):to_audioregion()

      -- Get & save the ID for the clone:
      child.child_id = clone:to_stateful():id():to_s()
  
      --local full_len = clone:source(0):length():samples()
      clone:set_start(Temporal.timepos_t(0))
      clone:set_length(Temporal.timecnt_t(child_start_new + child_len_new))
      clone:set_position(Temporal.timepos_t(0))

      -- Set the appropriate "trim"/size/etc.:
      clone:trim_to(Temporal.timepos_t(child_start_new), Temporal.timecnt_t(child_len_new))

      -- Set the clone's/child's position:
      clone:set_position(Temporal.timepos_t(child_pos_new))

      -- Apply the Sync Position (SP), and as an *absolute samples* position:
      if safe_to_operate_on then
        clone:set_sync_position(Temporal.timepos_t(sp_absol_samp_pos))
      else
        some_region_was_unsafe = true -- Which will also leave the SP at effectively a '0 start time'...
      end

      -- Alter fade data:
      if child_type == "FirstChild" then -- Don't alter the original (i.e. parent's) fade-in.

        clone:set_fade_out_length(64)
        clone:set_fade_out_shape(ARDOUR.FadeShape[fade_shape])
        clone:set_fade_out_active(true)

      elseif child_type == "MiddleChild" then

        clone:set_fade_in_length(crossfade_samp_round)
        clone:set_fade_in_shape(ARDOUR.FadeShape[fade_shape])
        clone:set_fade_in_active(true)

        clone:set_fade_out_length(64)
        clone:set_fade_out_shape(ARDOUR.FadeShape[fade_shape])
        clone:set_fade_out_active(true)

      elseif child_type == "LastChild" then -- Don't alter the original (i.e. parent's) fade-out.

        clone:set_fade_in_length(crossfade_samp_round)
        clone:set_fade_in_shape(ARDOUR.FadeShape[fade_shape])
        clone:set_fade_in_active(true)

      end
  
      -- Set the "Time Domain" for the clone; once a major SP bug is addressed by the Ardour devs,
      -- "BeatTime" will ensure that child regions will adjust their positions accordingly
      -- if changes to the *Tempo Map* are made, -with movement made w/res to each SP:
      clone:set_position_time_domain(1) -- 0 for AudioTime, 1 for BeatTime. --------------------------------------------------------- Not working?

      -- Finally, actually add this clone/child to the original, parent's playlist:
      parent_pl:add_region(clone, Temporal.timepos_t(child_pos_new), 1, false)
  
      local region_type = child_type
      local region_id = child.child_id
      local parent_id = parent_id
      local pos_orig = child.child_pos_orig
      local len_orig = child.child_len_orig
      local start_orig = child.child_start_orig
      local end_orig = child.child_end_orig
      local pos_new = child_pos_new
      local len_new = child_len_new
      local start_new = child_start_new
      local end_new = child.child_end_new
      local misalign_frac = child.misalign_frac
      local relative_tm = child.relative_tm
      local relative_sp = child.relative_sp
      local relative_gl = child.relative_gl
      local closest_gl_type = child.closest_gl_type
      local safe_to_operate_on = safe_to_operate_on

      local child_entry_info = string.format(
      --  1   2   3   4   5   6   7   8   9  10  11  12  13  14  15  16  17
        "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s",
        region_type, -- 1
        region_id, -- 2
        parent_id, -- 3
        pos_orig, -- 4
        len_orig, -- 5
        start_orig, -- 6
        end_orig, -- 7
        pos_new, -- 8
        len_new, -- 9
        start_new, -- 10
        end_new, -- 11
        misalign_frac, -- 12
        relative_tm, -- 13
        relative_sp, -- 14
        relative_gl, -- 15
        closest_gl_type, -- 16
        safe_to_operate_on -- 17
      )

      --print(child_entry_info) ------------------------------- debug

      if not tsv_entries[region_id] then

        table.insert(tsv_entries, {
          region_type = region_type, -- Used for adding gaps between entries in the tsv file...
          fields_string = child_entry_info -- Main entry string.
        })

      end

    end

    -- ERASE & REPLACE THE EXISTING TSV FILE WITH NEW ENTRIES:
    update_tsv(tsv_entries)

    if debug_pause and debug_pause_popup("SAC: Clone Children") then return end

    --------------------------------------------------------------------------------------------------------------------------
    -------------------------------------------------- ERASE PARENT REGIONS --------------------------------------------------
    --------------------------------------------------------------------------------------------------------------------------

    -- And now erase the original parent regions via their 'region objects' saved in "parents":
    for _, parent in ipairs(parents) do

      local parent_reg = parent.parent_reg
      local parent_pl = parent.parent_pl -- The playlist the parent belongs to.

      parent_pl:remove_region(parent_reg)

    end

    if debug_pause and debug_pause_popup("SAC: Erase Parent Regions") then return end

    -----------------------------------------------------------------------------------------------------------------------
    -------------------------------------------------- COMMIT UNDO COMMAND ------------------------------------------------
    -----------------------------------------------------------------------------------------------------------------------

    -- Add the playlist changes to the reversible command:
    for _, playlist_before in ipairs(playlist_snapshots) do

      if not Session:add_stateful_diff_command(playlist_before):empty() then
        add_undo = true
      end

    end

    -- Commit if anything actually changed:
    if add_undo then
      Session:commit_reversible_command(nil)
    else
      Session:abort_reversible_command()
    end

    -------------------------------------------------------------------------------------------------------------------------
    -------------------------------------------------- PRESENT FINAL WARNING ------------------------------------------------
    -------------------------------------------------------------------------------------------------------------------------

    if some_region_was_unsafe then

      LuaDialog.Message(
        "NOTE: Unable to apply sync position(s)!",
        string.format(
          "This script was unable to apply at least one necessary\n" ..
          "sync position to a region.  This is because the relevant\n" .. 
          "transient marker you placed was too near the start of its region.\n\n" ..
          "Regardless, the desired alignment has been achieved for ALL regions.\n" ..
          "-You wil just not see a sync position for the affected region(s)."
        ),
        LuaDialog.MessageType.Info,
        LuaDialog.ButtonType.Close
      ):run()

    end

  end

  ------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- Option 5: Adjust Alignment -------------------------------------------------------
  ------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------------------------------------------------------------------------------------------

  if main_editing_option == "adj_align" then

    Session:save_state("", false, false, false, false, false)

    local no_selection = manifest_no_selection_dialog()
    local midi_selection = manifest_midi_selection_dialog()

    if no_selection or midi_selection then
      return
    end

    local some_region_has_multi_trans = false -- Need to detect if any selected region has multiple transient markers on it.
    local all_have_trans = true -- Check if all regions have transients; if not, we will ask to make a new selection!(?)
    local some_region_locked = false
    local locked_regions_table = {}
    local locked_regions = 0 -- Counter.

    -- Initial checks:
    for region in sel_regions:iter() do

      local user_transients, ardour_transients = differentiate_transients(region)

      if #user_transients > 1 then
        some_region_has_multi_trans = true
      end

      if region:locked() then
        table.insert(locked_regions_table, region)
        some_region_locked = true
        locked_regions = locked_regions + 1
      end

      if not region:has_transients() then
        all_have_trans = false -- Only need one, but won't break loop now, for locked_regions_table, etc...
      end

    end

    local align_option = "irrelevant"

    if not all_have_trans then

      LuaDialog.Message(
        "Region(s) missing transient markers!",
        string.format(
          "There are currently no (visible) transient markers\n" ..
          "on one or more selected region(s)!\n\n" ..
          "Press select only regions with transient markers.\n\n" ..
          "Press \"Close\" to return to the main window."
        ),
        LuaDialog.MessageType.Info,
        LuaDialog.ButtonType.Close
      ):run()

      goto show_main_dialog -- Return to the main/initial window.

    end

    --[[
    local globally_aligned = true --------------- Just check if global alignment has occurred by running a new analysis?

    -- Run analysis here...

    if not globally_aligned then

      local global_dialog = LuaDialog.Dialog("Region(s) not globally aligned!", {
        { type = "label", title = "It appears your region selection has not been fully," },
        { type = "label", title = "'globally aligned' to the current tempo-map grid-lines." },
        { type = "label", title = "" }, -- Spacer
        { type = "label", title = "Are you okay with this, or would you like to go back?" },
        { type = "label", title = "" }, -- Spacer
        { type = "label", title = "Hit \"Cancel\" to return to the main window, or \"Okay\" to proceed." },
        { type = "label", title = " " } -- Spacer ----------------------------
        }
      )

      local global_result = global_dialog:run()

      if not global_result then goto show_main_dialog end -- Return to the main/initial window if the user hits Cancel.

    end
    --]]

    local gran_align_popup = LuaDialog.Dialog(
      "Option 5: Granular Alignment",
      {
      { type = "label", title = "This editing action will take selected regions with" },
      { type = "label", title = "transient markers (-typically one per region) and reposition" },
      { type = "label", title = "each individually to align its marker(s) more with the current" },
      { type = "label", title = "grid lines, given the specific \"alignment stength\" value below." },
      { type = "label", title = "" }, -- Spacer.
      { type = "heading", title = "What Alignment Strength would you like to use?" },
      { type = "label", title = "100% is full transient-marker to grid-line alignment." },
      { type = "label", title = "Conversely, setting 0% won't reposition the selection at all." },
      { type = "number", key = "align_strength", title = "Strength",  min = -100, max = 100, step = 1, digits = 0, default = align_strength },
      -- This next one might not be good or in anyway 'appealing'?....
      -- I suppose *globally-aligned* transients should have approx. equal amounts TMs *before* and *after* grid lines, no?
      -- 'Cause if all (or most) were either before or after, then a negative value here would be 'a weird equivalent' to simply *nudging*:
      { type = "label", title = "Note that you can also set a *negative* percentage (0 to -100%)" }, ------ Increase to -200%, maybe?
      { type = "label", title = "to make alignment worse. ~This can be used for creative effect." } ------- affect?
      }
    )
  
    local gran_align_result = gran_align_popup:run()
    if not gran_align_result then return end
  
    align_strength = gran_align_result["align_strength"] -- -100 to +100 value; mutates align_strength accordingly. -----------
    local align_strength_frac = align_strength / 100 -- Mutate to a value between -1 and 1.

    if some_region_has_multi_trans then

      local align_dialog = LuaDialog.Dialog(
        "Multiple transient markers on region(s)!",
        {
        { type = "label", title = "One or more regions in your selection have more than one transient marker." },
        { type = "label", title = "How would you like these regions to be handled?" },
        { type = "dropdown",
          key = "multi_trans_options",
          title = "Options",
          values = {
          ["1: Use ALL of the region's transient markers to 'globally align' it to the grid lines"] = "align_global",
          ["2: Use the earliest transient marker as the alignment reference"] = "align_early",
          ["2: Use the latest transient marker as the alignment reference"] = "align_late"
          }
        },
        { type = "label", title = "Note that this editing step will NEVER split-up any region." },
        { type = "label", title = " " }, -- Spacer ---------------------------
        { type = "label", title = "Press \"Close\" to abandon alignment and return to the main window." },
        { type = "label", title = " " } -- Spacer ---------------------------
        }
      )

      local align_result = align_dialog:run()
      if not align_result then goto show_main_dialog end

      multi_trans_option = tostring(align_result["multi_trans_options"])

    end

    -- Too annoying to bombard with yet ANOTHER popup??? o___o -___- :
    local lock_option = "irrelevant" ----------------------------------
    if some_region_locked then
      lock_option = manifest_lock_dialog()
      if not lock_option then
        goto show_main_dialog ----------------------------------
      end
    end

    -- Unlock locked regions:
    if lock_option == "unlock_lock" or lock_option == "unlock_lock_all" or lock_option == "unlock" then
      for _, region in ipairs(locked_regions_table) do
        region:set_locked(false)
      end
    end

    -- INITIATE CORE LOGIC LOOP:
    for region in sel_regions:iter() do

      local region_position = region:position():samples() -- Establish the region's position in absolute samples (-pretty sure absolute).
      local user_transients, ardour_transients = differentiate_transients(region) -- Get user_transients returned...

      if #user_transients == 1 then

        local transient = user_transients[1] -- Establish (what should be) the *single* transient marker *visibly* present on the region.

        local discrepancy = get_discrepancy(transient) -- Send to the *single-TM*-analysis function... ---------

        -- In samples:
        local full_repos_amount = discrepancy * -1 -- Invert the discrepancy value to give us the sample-distance to move the region.
        local final_repos_amount = samp_full_repos_amount * align_strength_frac -- Times by the fractional alignment strength value (-1 to 1).

        local new_region_position = region_position + final_repos_amount -- Should shift it accordingly!(?)

        -- Now, finally, reposition the region...
        -- Have to wrap this in "Temporal.timepos_t"; doesn't take samples directly...
        -- Also this requires a whole integer, but discrepancy should always be whole in this case:
        region:set_position(Temporal.timepos_t(new_region_position))

        ----------- Anything else?

      else -- Region has *more than one* transient marker! -Should NOT include regions with 0 transients, as they were filtered-out earlier.

        -- Requires special handling based on dd-menu selection...

      end

    end







    -- Now re-lock whatever regions accordingly:
    if lock_option == "unlock_lock" then
      for _, region in ipairs(locked_regions_table) do -- Re-lock just formerly-locked regions...
        region:set_locked(true)
      end
    elseif lock_option == "unlock_lock_all" then
      for region in sel_regions:iter() do -- Re-lock/lock ALL selected regions...
        region:set_locked(true)
      end
    end








  end

  -----------------------------------------------------------------------------------------------------------------------------------------------
  -----------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- Option 6: Manage Sync Positions -------------------------------------------------------
  -----------------------------------------------------------------------------------------------------------------------------------------------
  -----------------------------------------------------------------------------------------------------------------------------------------------

  if main_editing_option == "man_sync_pos" then

    Session:save_state("", false, false, false, false, false)

    local no_selection = manifest_no_selection_dialog()
    local midi_selection = manifest_midi_selection_dialog()

    if no_selection or midi_selection then
      return
    end


  end

  --------------------------------------------------------------------------------------------------------------------------------------------------
  --------------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- Option 7: Manage Transient Markers -------------------------------------------------------
  --------------------------------------------------------------------------------------------------------------------------------------------------
  --------------------------------------------------------------------------------------------------------------------------------------------------

  if main_editing_option == "man_trans" then

    Session:save_state("", false, false, false, false, false)

    local no_selection = manifest_no_selection_dialog()
    local midi_selection = manifest_midi_selection_dialog()

    if no_selection or midi_selection then
      return
    end

    local trans_exist = false

    for region in sel_regions:iter() do
      if region:has_transients() then
        trans_exist = true
        break
      end
    end

    if not trans_exist then

      LuaDialog.Message(
        "No existing transient markers!",
        string.format(
          "There are currently no (visible) transient markers\n" ..
          "on the selected region(s), and therefore none to process.\n\n" ..
          "Press \"Close\" to return to the main window."
        ),
        LuaDialog.MessageType.Info,
        LuaDialog.ButtonType.Close
      ):run()

      goto show_main_dialog -- Return to the main/initial window.

    end

    ::show_man_tm_dialog::

    local man_tm_dialog = LuaDialog.Dialog(
      "Option 7: Manage Transient Markers",
      {
      { type = "heading", title = "What TM-related operation would you like to achieve?"},
      { type = "dropdown",
        key = "man_tm_options",
        title = "Options",
        values = {
        ["1: Share Transient Markers"] = "share_tm",
        ["2: Remove Duplicate Transient Markers"] = "remove_dup_tm",
        ["3: Erase All Transient Markers"] = "erase_all_tm"
        }
      }
      }
    )

    local man_tm_result = man_tm_dialog:run()
    if not man_tm_result then return end

    local man_tm_choice = man_tm_result["man_tm_options"]

    if man_tm_choice == "share_tm" then

      local operation_name = "Share Transient Markers"
      local region_snapshots, _ = launch_rev_cmd(operation_name, sel_regions)

      local regions = {}
      local all_user_transients = {} -- These will be positions in *absolute sample positions*.

      for region in sel_regions:iter() do

        local user_transients, _ = differentiate_transients(region) -- Only need the first list (user_transients) returned...
        local user_tm_set = {}

        for _, transient in ipairs(user_transients) do
          user_tm_set[transient] = true -- Store as a "set", not an "array"! -For more-efficient comparing soon...
          all_user_transients[transient] = true
        end

        regions[#regions + 1] = {
          region = region,
          user_tm_set = user_tm_set
        }

      end

      -- Apply/share the missing TMs:
      for _, entry in ipairs(regions) do
        for transient in pairs(all_user_transients) do
          if not entry.user_tm_set[transient] then
            entry.region:add_transient(transient)
          end
        end
      end

      -- Finalize the reversible command:
      commit_rev_cmd(region_snapshots)

    elseif man_tm_choice == "remove_dup_tm" then

      local thresh_dialog = LuaDialog.Dialog(
        "Remove Duplicate Transient Markers",
        {
          { type = "label", title = "Consider a TM a \"duplicate\" if it is this close to another:"},
          { type = "number", key = "ignore_thresh_ms", title = "Threshold in ms",  min = 0, max = 5000, step = 1, digits = 0, default = 5 }, ------------ Using a different default here. -Like?
          { type = "dropdown",
            key = "removal_options",
            title = "Removal Options",
            values = {
            ["1: Remove Later TM Duplicates"] = "remove_late",
            ["2: Remove Earlier TM Duplicates"] = "remove_early"
            }
          }
        }
      )

      local thresh_dialog_result = thresh_dialog:run()
      if not thresh_dialog_result then return end

      ignore_thresh_ms = thresh_dialog_result["ignore_thresh_ms"]
      removal_option_choice = thresh_dialog_result["removal_options"]

      ignore_thresh_samp = (ignore_thresh_ms / 1000) * sample_rate -- Recalculate the ignore_thresh_samp_round...
      ignore_thresh_samp_round = round_samples(ignore_thresh_samp)

      -- Launch the reversible command:
      local operation_name = "Erase Duplicate Transient Markers"
      local region_snapshots, _ = launch_rev_cmd(operation_name, sel_regions)

      for region in sel_regions:iter() do

        local user_transients, _ = differentiate_transients(region)
        local transients_to_remove = {}

        -- Keep the earlier marker(s); remove later duplicates:
        if removal_option_choice == "remove_late" then

          if #user_transients > 1 then

            local last_kept_tm = user_transients[1]

            for i = 2, #user_transients do

              local current_tm = user_transients[i]

              if current_tm - last_kept_tm <= ignore_thresh_samp_round then
                transients_to_remove[#transients_to_remove + 1] = current_tm
              else
                last_kept_tm = current_tm
              end

            end

          end

        -- Keep the later marker(s); remove earlier duplicates:
        elseif removal_option_choice == "remove_early" then

          if #user_transients > 1 then

            local last_kept_tm = user_transients[#user_transients]

            for i = #user_transients - 1, 1, -1 do

              local current_tm = user_transients[i]

              if last_kept_tm - current_tm <= ignore_thresh_samp_round then
                transients_to_remove[#transients_to_remove + 1] = current_tm
              else
                last_kept_tm = current_tm
              end

            end

          end

        end

        -- Finally, remove the identified TMs:
        for _, transient in ipairs(transients_to_remove) do
          region:remove_transient(transient)
        end

      end

      commit_rev_cmd(region_snapshots)

    elseif man_tm_choice == "erase_all_tm" then

      local operation_name = "Erase All Transient Markers"
      local region_snapshots, _ = launch_rev_cmd(operation_name, sel_regions)

      local clear_all_dialog = LuaDialog.Dialog("Delete all existing transient markers?", {
        { type = "heading", title = "⚠ WARNING:"},
        { type = "label", title = "You are about to clear (i.e. erase) ALL transient" },
        { type = "label", title = "markers present on the selected region(s)." },
        { type = "label", title = "" }, -- Spacer
        { type = "label", title = "Hit \"Cancel\" to return to the previous window, or \"Okay\" to erase them." },
        { type = "label", title = " " },
        { type = "label", title = "You can always undo this operation using ctrl-z/cmd-z." },
        }
      )

      local confirm_result = clear_all_dialog:run()

      if confirm_result then
      
         -- Erase all transient markers:
        for region in sel_regions:iter() do
          region:clear_transients()
        end

      else

        Session:abort_reversible_command() -- First, abort the reversible command...
        goto show_man_tm_dialog

      end

      -- Finalize the reversible command:
      commit_rev_cmd(region_snapshots)

    end

  end

  ------------------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- Option 8: Manage Overlaps & Crossfades -------------------------------------------------------
  ------------------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------------------------------------------------------------------------------------------------------

  if main_editing_option == "man_overlap_cross" then

    Session:save_state("", false, false, false, false, false)

    local no_selection = manifest_no_selection_dialog()
    local midi_selection = manifest_midi_selection_dialog()

    if no_selection or midi_selection then
      return
    end

  end

  ----------------------------------------------------------------------------------------------------------------------------------------------
  ----------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- Option 9: Erase local ID Cache -------------------------------------------------------
  ----------------------------------------------------------------------------------------------------------------------------------------------
  ----------------------------------------------------------------------------------------------------------------------------------------------

  if main_editing_option == "erase_cache" then

    Session:save_state("", false, false, false, false, false)

  end

  ---------------------------------------------------------------------------------------------------------------------------------------------------
  ---------------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- View Descriptions & Additional Info -------------------------------------------------------
  ---------------------------------------------------------------------------------------------------------------------------------------------------
  ---------------------------------------------------------------------------------------------------------------------------------------------------

  if main_editing_option == "info" then

    Session:save_state("", false, false, false, false, false)

    local info_dialog = LuaDialog.Dialog(
      "Descriptions & Additional Info",
      {
      { type = "label", title = "What would you like to learn about?" },
      { type = "dropdown",
        key = "info_options",
        title = "Options",
        values = {
        ["Option 1: What is Rhythm Rabbit, and why should I use it?"] = "what_is",
        ["Option 2: All editing options"] = "edit_options",
        ["Option 3: Other information"] = "other_info"
        }
      },
      { type = "label", title = "Press \"Close\" to abandon alignment and return to the main window." },
      { type = "label", title = " " } -- Spacer ---------------------------
      }
    )

    local info_result = info_dialog:run()
    if not info_result then goto show_main_dialog end

    local info_option = tostring(info_result["info_options"])

    if info_option == "what_is" then

      local part1 =
        "                    What is Rhythm Rabbit?\n\n" ..
        "       \"Rhythm Rabbit\" is a tool for editing recorded drums/percussion (-not midi) in Ardour.  " ..
        "Namely, it aides in the better alignment of percussive elements to the existing tempo map of a project.  " ..
        "This script does that by giving you various individual editing tools (i.e. \"Options\") " ..
        "that you can use in sequence, or in whichever order best suits your material and/or workflow.  " ..
        "Detailed descriptions of each available editing option can be accessed by returning to the " .. ------------------------
        "main 'Info' popup, and selecting \"Option 2: All editing options\".\n\n" ..
        "Currently, what built-in tools does Ardour have for the same purpose?\n\n" ..
        "       As of the end of 2026, Ardour (v9) includes a built-in tool called \"Rhythm Ferret\" " ..
        "(-originally a pun on Pro Tools' \"Beat Detective\") which is intended for the same purpose, " .. ------- Tools's?
        "as well as basic, region-alignment functionalities such as Region -> Position -> Snap Position to Grid. " ..
        "Rhythm Ferret, however, is still not entirely finished, and therefore lacking certain features.\n\n" ..
        "     Why should I use Rhythm Rabbit instead of Rhythm Ferret (etc.)?\n\n" ..
        "     In a nutshell, because this script is better at handling the drum-editing process (imho). :P  However, it " .. -- Not sure about this yet. :)
        "should be noted that I consider Rhythm Rabbit not a 'competitor' of Rhythm Ferret (etc.), but as " ..
        "a kind of 'playground' for working with recorded drums, where I do hope that one day many of the editing ideas " ..
        "used here can be implemented into Ardour's Rhythm Ferret (etc.) directly, or at least inspire its continued " ..
        "development.\n       The #1 'selling point' here is that, with Rhythm Rabbit, transient markers (and sync positions) are *persistent*. " ..
        "This means that once you've manually (and painstakingly) positioned markers accordingly, they can still be used to adjust alignment to the grid later on.  " .. -- As well as ensure crossfades lengths? -What else?
        "Related, Rhythm Rabbit stores information about region edits so that you can easily restore the original timing if desired."

      LuaDialog.Message("Instructions (1 of 2)", part1, LuaDialog.MessageType.Info, LuaDialog.ButtonType.Close):run()
    
      local part2 =
        "                           "

      LuaDialog.Message("Etc. (2 of 2)", part2, LuaDialog.MessageType.Info, LuaDialog.ButtonType.Close):run()
      goto show_main_dialog

    end

  end

end end

--[[---------------------------------------------------------------------------------------------------
------------------------------------------ Development Notes ------------------------------------------
-------------------------------------------------------------------------------------------------------

-------------- *Current* Ardour Workflow --------------

1. Use Rhythm Ferret to detect transients until satisfied with the result. (-No ability here to *manually* edit them.)
2. Use Rhythm Ferret to split into regions at *exactly* those detection points.
3. RMB -> Selected Regions -> Position -> Snap Position to Grid
4. Manually edit the rest (i.e. region-lengths, overlaps, and fades).

Clearly, therefore, the most pressing (i.e. needed (i.e. greatly desired)) aspect here is
the ability to automatically overlap and fade between selected regions.

And then second, but just for me personally, a kind of 'global alignment' feature is desireable
(but of course not critical), as the original timing from what I heard on headphones to what was
actually being recorded in Audacity (o___o) is of course lost/completely unknown to me at this point.
-Who knows how much latency there was, if any? -Etc...

-------------- Differences in Workflow compared to Ardour's current, built-in Abilities --------------

-Trying to justify here why I should continue making this script...
(I mean, if there's 'too' few differences, and the benefits won't be that obvious, then why do it?)

1. Transient markers are *persistent* here, and this is the most important difference.
  -- This allows for further transient-to-grid alignment operations in the future, *without re-determination of transients.*
  -- Thus, if you've already manually, painstakingly edited the existing transients markers, they will remain.
  -- Ensures crossfades remain at whatever specified (or updated) 'distance' from given transients.
2. Transient markers do NOT necessarily imply region split locations.
3. 'Transient Analysis' is a convenient tool for checking overall transient 'tightness' from song-to-song or part-to-part.

-------------- Other Ideas/Notes --------------

Paul has now confirmed to me (on the IRC) that iterating through the playlist like this should return regions
in chronological order (earliest to latest) and then by *index layer*:
Quoting him directly: "yes, playlists are arranged in temporal order, then layer order", and
"i.e. if there are two regions placed at the same position, they will (or should be) occur in layer order (reversed, bottom to top)".

1. You could have a persisent .tsv(?) log, one per project OR snapshot(???) to keep track of ORIGINAL split-region positions.
  - Might be useful if you aligned to 0% misalignment, say, did a bunch
    of other editing, *then* decided you'd like to hear what 10%, etc., sound like.
  - Setting back to 100% misaligned (i.e. original positions) would require either:
    A: Keeping crossfades and overlaps but setting them to *linear* ('cause the sound will/should(?) be identical).
    B: Remove overlaps and disable all relevant fades. (-Less appealing.)
  - How to deal with situations though where additional, *MANUAL* alignment of regions (here or there) were made?
    In those situations, you then have a mix of manual edits and auto-aligned ones... Hmm.....
    - After awhile, I think I came up with a relatively "simple"/'straightforward' solution for this: Firstly, upon additional
      uses of the 'Align Transients' option, scan for any discrepancies between where our script *expects* regions to be (based
      on logged tsv info) and where they *actually* are.  If any regions DO have a positional discrepancy, offer a drop-down
      menu to choose between:
      A: Preserve the exact positions of ONLY the manually adjusted regions.
      B: Reposition ALL regions based on the new strength setting.
      ...-Seems reasonable, as manual-positioning implies you've positioned a TM/region more-or-less *exactly* where you want it.
      ... However, something else just occurred to me... What about when the tempo map itself has been altered (e.g. ramps)?
      Won't it look like (to our script) manual positioning has taken place for those?  Then option A^ up there is kinda pointless.
      In this you'd want to use B^. ..........
  - But now here's something interesting I learned tonight (2026-12-11): apparently you can essentially toggle an audio region
    into following *"BeatTime"*, by feeding set_position() the 'musical/beat-time location' instead of samples. -You just convert it
    first.  (-Look for the distinct, musical-notes icon that appears on a region like this.) (UPDATE: As of 12-12, Robin added
    "set_position_time_domain" & "time_domain" to the exposed bindings. -Even easier to toggle now!) And then all of a sudden that
    region will remain synced to the grid/tempo-map automatically!(!!!!) This is very cool and handy here indeed.  And this is now
    where "Sync Positions" enter the 'conversation'... -Hopefully once Paul or Robin addresses a major sync positions bug I discovered
    tonight (-don't work for a grid with multiple tempos), this script should be able to utilze them in potentially the following ways:
    1. For any (split) region with a single (visible) TM, put a sync position (SP) at that exact place as well. ... -Wait, NO!....
      -Put a sync position relative to the TM, and *as defined by the 'alignment stength' amount*!  So, for example, if a TM was -10ms
      lagging-behind the nearest grid line and alignment strength was 0% for that region, you'd set the sync position +10ms in-front
      of the TM. -If it was 75%, you'd set it +2.5ms in-front of the TM, and so on...
    2. For any region with multiple transients, apply an SP at the first transient, or ask the user where to place?
      ... -These first two could be their own main editing Option???
    3. Incorporate an editing option (or part of an option) to lock/unlock the sync positions. 'Option N: Sync Position Management'
    4. ?

  - Actually, what about *FULL* restoration (of un-split regions)? Hmm... -Seems lame. -Let the user do that if they want to,
    -copy full takes into another playlist beforehand... -Actually, this script could do that, maybe (-see #2). :)

2. Ask the user if they'd like to copy un-split (pref. globally-aligned) regions into another playlist before splitting?
  - Could get messy fast... Although, you could name the playlist something 'Original Drums/Perc' or something, then just reuse
    it when more regions are backed-up. -DIFFICULT TO IMPLEMENT! -NOT REALLY WORTH IT (-for me personally)?


In order to split into smaller regions (-i.e. ones with x1 TM (transient marker) and x1 SP (sync position)), we must:

1. Ensure that the regions have been globally aligned (whether by this script, manually by the user, or simply because it was recorded
    with proper latency compensation, etc.).
  -If analysis shows this to likely have been skipped, just warn the user.
2. Know what protect_before_tm_ms is.
3. Know what the alignment_strength is??? Hmm...
.....
  -Yes, I think we should prioritize *shrinking the time* (# of samples) from the beginning or end of a crossfade to the TM.
  -So if misalignment is 0%, for example, then the SP and TM should overlap/correspond perfectly, and all you have is crossfade_ms + protect_before_tm_ms.
  -And all of that can (and should?) automatically be adjusted as you tweak the alignment_strength (as well as crossfade_ms & protect_before_tm_ms),
    and re-run granular alignment. ....(Thinking about this definitely changes my assesment of how to order (and combine) editing steps/options.)


---------- And here are some explicit 'layouts' for how all this might work... ----------

Note that in both of these scenarios, setting align_strength to a *negative* value still maintains the following elements, and in these orders.
-The orders here depend simply on whether a transient was *lagging* or *ahead* before splitting.
However, I suppose if I allowed *greater than +100%* for align_strength (which is an interesting/appealing idea...),
these would flip from one to the other(!).  In which case, a single logical operation upon regions would need to be able to satify/create both:

Going backwards, and for a transient that was *lagging*, we have:
1. The actual transient audio (and TM).
2. A: The portion of the waveform between the TM and SP, if any, or...
   B: The portion of the waveform before the TM that's explicitly "protected" by protect_before_tm_ms,
      which would *include* the location of the SP if the distance between TM and SP < protect_before_tm_ms.
3. Any additional portion of audio needed (if any; of the latter region) to reach the end of the previous region.
4. Crossfade/overlap portion... --> Only HERE/now do we know where to split!

-And so What does the above depend on?.. -> ACTUAL Alignment! -Alignment (and align_strength) *will* determine how long we
 need to lengthen latter regions (-to 'safely' fill gaps between regions), and therefore where to split them, etc.!

-Now, should the SP be allowed to exist within the crossfade portion?  With further, manual editing, it
feels a bit 'unsafe' to let it into that portion. -Because once the SP is accidentally out of view (due
to region trimming), it seems to stop working, and even seems buggy upon the region actually (-from testing).
Therefore, it's best to keep it right at the boundary (end) of a crossfade?

Going backwards, and for a transient that was *early*, we have:
1. The SP.
2. The portion of the waveform between the SP and TM, if any.
3. The actual transient audio (and TM). (-Again, this and the above might all occupy a single sample if misalignment = 0%.)
4. The portion of the waveform before the TM that's explicitly "protected" by protect_before_tm_ms.
5. Any additional portion of audio needed (if any; of the latter region) to reach the end of the previous region.
6. Crossfade/overlap portion... --> Only HERE/now do we know where to split!

...
So, new, potential workflow:
0. Analyze (-out of curiosity).
1. Add TMs.
2. Manually position them. -Important! (-Fun! (-Maybe?))
3. Align more 'globally'.
4. Split, Align & Crossfade.
5. More manual editing, such as manually tightening-up certain down-beats (via repositioning regions), grouping certain drum fills,
    reverting to original fills, changing region lengths and fade lengths, etc.(?).
6. Use 'reset sync positions' to JUST move SPs back to places that correspond perfectly with current grid lines. -Not entirely required?
7. Use 'Adjust Alignment' to further improve/change overall alignment. -Could REQUIRE that the SPs are all aligned first?
                                                                        -> 'Some of your regions' SPs are misaligned / have moved since the last alignment operation!
                                                                            This often implies manual editing has taken place. Would you like to:'
                                                                          1: Treat these NEW region positions as the current align_strength positions, and then align ALL regions accordingly.
                                                                          2: Do NOT move ANY regions that have been manually repositioned (-ONLY reset their SPs???); align all other regions accordingly.
                                                                          3: Reset and reposition ALL regions based on their original positions. (-Disregards ALL manual alignment editing prior!)
                                                                          -Another popup displays align_stength? -Or this one for convenience? ... -Probably this one.
8. Finish off with more manual editing, etc..
9. Remove TMs and SPs ONLY if you're 1000% satisfied, -but this is totally unecessary (-and I wouldn't recommend it.)
10. Combine regions? / 'Freeze'? / Bounce/SimP/Export to new audio entirely? -Up to whomever.


---------- Potential 'Split & Align' Options ----------

Alignment strength (-150 to 250%):

  align_strength = 90

Fade/crossfade options:

  crossfade_ms = 3
  fade_shape_diff_audio = "FadeConstantPower"
  fade_shape_same_audio = "FadeLinear" -Just give the user immediate, easy-access control over this, -why not?

Region transparency and layering options:

  Option 1: Make all transparent, fade both overlaps, and alternate layering
  Option 2: Make all transparent, and fade both overlaps
  Option 3: Make all opaque, and use fade-ins only

It is recommended to alternate layering for visual convenience
if you ever intend on viewing the regions in a "Stacked" view.


-----> If regions selected have *already* been split, then just offer RE-alignment (if necessary), and re-doing of fading and region-end trimming.(?)


---------- Thoughts on Grouping/Grouped Regions ----------

Now, what about grouping/grouped regions? -What if I wish to preserve the *relative* position between two+ regions (having carefully
aligned their waveforms, say)?

It seems like this script should then:
  1. Recognize grouped regions.
  2. Use one of the following for further alignment operations (-give user a choice):
      A: Initial TM of the group.
      B: Global consideration (i.e. align based on all TMs).
      C. Final TM of the group.


But.......
This is all getting WILDLY COMPLEX, JESUS! -_____- >:(

I guess I just don't want our script to attempt to move all individual regions of a group!


---------- Thoughts on external TSV info gathering and use ----------

Now, if I'm going to utilize external TSV files, I want them to be AS SIMPLE AS POSSIBLE.
-Unlike with AudioClipboard, this shouldn't be too difficult to do...

However, when to manifest initially? -Global alignment? -Or 'Split, Align, & Crossfade'?
Hmm...

I think during ANY alignment operation:

Possible TSV fields info:

1. region_name                    -Informative only (-easier to see what's-what in the TSV); regions 'should' be organized by this, though.(!)
2. region_id                      -The primary way to match a region (on the timeline to a region in this TSV).
3. is_parent                      -true or false; just means that it contains *MULTIPLE* transient markers (TMs), no matter how few.
4. original_parent_region_name    -"Irrelevant" if is_parent = true; informative only; might be used in some later Lua dialog/popup?
5. original_parent_region_id      -"Irrelevant" if is_parent = true; mostly for TSV organizational purposes,
                                    but also should be used to *double-check split-region matches*.
6. has_sp                         -true or false.
7. has_tm                         -true or false.
8. number_of_tm                   -1 for split regions, but likely many if is_parent = true.
9. tm_to_sp_samp_dist_no_align    -The original sample distance from the TM to the SP (at align_stregth = 0); IMPORTANT: note, now,
                                    that if one only adjusts (e.g.) ramps in the tempo map, this distance reference (as opposed to
                                    keeping track of *absolute sample positions*) *should remain the exact same* (i.e. from the original operation/logging to a new operation)!
10. tm_to_sp_samp_dist_current     -Purely informative? The current (i.e. last 'registered' (here)) sample distance from the TM to the SP (based on align_strength last used).
                                  -Is this even needed? -This script could just calculate this based on align_strength (logged) and tm_to_sp_samp_dist_no_align.
11. align_strength                 -The last 'registered' (here) align_strength setting, perhaps in original percentage value? Hmm...

    -And then maybe not include? -Or include to be informative only?:
7. trans_samp_location_orginal    -Original, absolute sample location of the single, relevant transient marker.
8. trans_samp_location_current    -The current (i.e. last 'registered' (here)), absolute sample location of the single, relevant transient marker.

... But....
What happens if the tempo map (e.g. via grid mode) is tweaked from the time of logging data to the TSV, and attempting to re-perform/adjust alignment?
Easiest solution would be(?): *Analyze first* (during 'Split, Align, & Crossfade'), then report the current alignment *average*, explicitly noting that
the percentage may be a non-whole number due to manual adjustment/aligning of regions that has occurred since the last alignment operation.

But then what? -Offer the user what? -Re-align all? -Re-align only those where original = current?
Again, a discrepency might exist because of a *tempo map* adjustment*, not necessarily a manual, *region-drag* operation. Hmm...
-Could offer:

Option 1: Re-adjust/Re-align ALL selected regions
Option 2: Only re-adjust/re-align regions that were not manually edited earlier


In order to get to this popup, ALL selected regions must have a sync position set (e.g. sync_marked() = true):
"
All (or most) of the selected regions were previously split or processed!   -Could've been manually split also. -So don't just check for the cache?
                                                                            -But again, what about regions with x1 SP but multiple TMs???
                                                                            -Should offer alignment options for those in the next popup? Hmm...
What operation(s) would you like to achieve?

Option 1: Re-align regions and readjust overlaps/crossfades.    -'Good in general'? :)
Option 2: Re-align regions ONLY.                  -Good if you've made subtle tweaks to (e.g.) tempo-map ramps and have a lot of custom region lengths/fades.
Option 3: Readjust overlaps/crossfades ONLY.      -Good if you've positioned transients exactly where you want them.

Note that this step will NOT now split-up any regions with multiple transient markers.
If you wish to split those up, please select JUST those regions and run this option again.

Alignment for regions with multiple...

"


---------- Potential Align Region(s) scenarios: ----------

Important/basic observations:
1. For consistency, ALL region-alignment operations should involve a SP!


INITIAL REQUIREMENTS:
1. ALL regions must have TM >= 1.
2. ALL regions with TM = 1 must have SP = 1.

1. No regions where TMs = 1.  -'Global alignment' desired!
                              -> Because none of these regions have been split, 'global alignment' will occur; please select SP placement...
                              -> Add an SP to it/each.
                              -> Present alignment results.
2. All regions have TM = 1 and SP = 1.  -Previous split operation occurred, most likely.
                                        -> Add *any missing*(?) SPs based on align_strength used. (-Again, what about later crossfade length???)
                                        -> 'Snap' to grid accordingly.
                                        -> ...
3. Some regions have 
3. Mixed case. Offer the user(?):
    Option 1: Align each region to the grid seperately based on its own requirements.
    Option 2: Align all selected regions 'globally', i.e. by the same, determined amount.
    -For regions where TMs > 1, please select a placement for the SP:
    A: Initial Transient.
    B: Middle Transient. -> Defaults to earlier TM if no middle?
    C: Final Transient.


Current 'off' percentages for a lagging TM:
                                      Grid Line      TM
-------------------------------|----------|----------|----------|---------------------
                   etc...    +200%      +100%        0%       -100%     etc...

-Proposed/potential alternative (because it's WAY less confusing in many ways):
-Use an "off_factor" instead, thus 0% is *fully-aligned*, and -100% (for a lagging TM) is the original position.
-off_factor from -2.5 to +2.5 (i.e -250 to +250%) here is completely arbitrary by the way.
- -I just don't think it's wise(?)/'reasonable' to allow much more than this, but changing this later should(?) be easy if desired:

                                      Grid Line      TM
--------------|-----|----------|----------|----------|----------|-----|--------------
            +250% +200%      +100%        0%       -100%      -200% -250%

... But now I'm uncertain if negative values should *internally* be on the *left* side (for 'ahead' TMs),
only to match the number-line convention. Hmm...
Probably, yes.

So, this then:
                                      Grid Line      TM
--------------|-----|----------|----------|----------|----------|-----|--------------
            -250% -200%      -100%        0%       +100%      +200% +250%    -Think of these as how much *time* has been added or subtracted
                                                                              to place the TM in a position relative to the actual Grid Line.

-Note that *EXTERNALLY* (i.e. user-facing), however, it will ALWAYS just be '100% offness' = *the original position*,
 whether early or late (i.e. ahead or lagging). -And for analysis information presented, using something like
 '-10.2 ms lagging' or '+5.9ms ahead' is totally fine and understandable (imo).

-------------------------------------------------------------------------------------------------------
-------------------------------------------------------------------------------------------------------
---------------------------------------------------------------------------------------------------]]--