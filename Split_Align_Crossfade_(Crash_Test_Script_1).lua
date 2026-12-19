ardour {
  ["type"] = "EditorAction",
  name = "Split, Align, Crossfade",
  license = "GPL",
  author = "Joseph K. Lookinland",
  description = [[A test script to pinpoint a crash problem...]]
}

function factory () return function ()

--[[
MAJOR REQUIREMENTS:

1. Get superclock_at and grid() bindings (-and maybe more?) available to 'optimized'/regular builds of Ardour.
2. Get Transient Markers to SAVE after quitting and reopening a session. --> Done by Robin! Thanks! :D
3. Get Sync Positions to respect tempo changes (static/ramps/etc.).
4. ?

]]

  -----------------------------------------------------------
  -----------------------------------------------------------
  -------------- Define User/Default Settings ---------------
  -----------------------------------------------------------
  -----------------------------------------------------------

  local sample_rate = Session:nominal_sample_rate()

  local function round_samples(value)
    return value >= 0
        and math.floor(value + 0.5)
        or math.ceil(value - 0.5)
  end

  -- This list here should ultimately contain ALL user-definable values/defaults/settings (-for easiest access):

  -- 'Analyze Transients'-related:
  local near_perf_match_thresh_ms = 0.23 -- A value in ms(!); rounds to 10 samples @ 44100 SR, and 11 samples @ 48000; -too little? -too much? Hmm...
  local near_perf_match_thresh_samp = (near_perf_match_thresh_ms / 1000) * sample_rate
  -- Need to now round it to the nearest sample for later use:
  local near_perf_match_thresh_samp_round = round_samples(near_perf_match_thresh_samp)

  -- Mark Transients related:
  -- Establish a length of time where if a detected trans. marker is this close to an existing one, we won't create one there.  
  -- Also, note that we later convert this to samples and utilize "ignore_thresh_samp" instead:
  local ignore_thresh_ms = 50 -- Value in ms. -50ms too low? Hmm...
  local ignore_thresh_samp -- Same value but in samples; will be mutated and used later.

  -- Split into Regions related:
  -- The default amount of time to preserve *before* each TM during spliting and 'crossfade' operations:
  local protect_before_tm_ms = 3 -- Value in ms.
  local protect_before_tm_samp = (protect_before_tm_ms / 1000) * sample_rate -- Establishing now to check against worst_trans_lag during Split, Align, & Cross...
  local protect_before_tm_samp_round = round_samples(protect_before_tm_samp)

  -- *Similar* to protect_before_tm_ms, this will ensure a certain amount of time from the *start* of a region to the onset of a SP.
  -- This effectively replaces an arbitrary 100 samples I was using initially:
  local min_before_sp_ms = 5 -- Setting at 1/2 the current crossfade default; feel free to change.
  local min_before_sp_samp = (min_before_sp_ms / 1000) * sample_rate
  local min_before_sp_samp_round = round_samples(min_before_sp_samp)

  -- This is the amount of time beyond the next region's SP the script gives to a region's *end*.  So, you'll never immediately hear this audio,
  -- but what it does do is, after a 'Split, Align, & Crossfade' operation, tailor the split regions into a much more convenient
  -- setup. -I.E., every earlier region is guaranteed to extend beyond the next region's SP, so when you're manually tweaking
  -- overlap 'crossfades', you never really have to worry about extending/altering the length of the earlier region:
  local earlier_reg_extra_after_sp_ms = 100 -- 1/10 of a second.
  local earlier_reg_extra_after_sp_samp = (earlier_reg_extra_after_sp_ms / 1000) * sample_rate
  local earlier_reg_extra_after_sp_samp_round = round_samples(earlier_reg_extra_after_sp_samp)

  -- 'Granular Alignment'-related:
  -- The default percentage used for the "off-ness" value.
  local misalign_percent = 10 -- -250 to +250 acceptable.
  local misalign_frac = misalign_percent / 100 -- Will mutate later if necessary; max. range = -2.50 to +2.50. ----------- Not really needed up here (-not yet at least).

  -- Fade/Crossfade related:
  -- ms amount to overlap and cross-fade regions by:
  local crossfade_ms = 10 -- Value in ms.
  local crossfade_samp = (crossfade_ms / 1000) * sample_rate -- Establishing now to check against worst_trans_lag during Split, Align, & Cross...
  local crossfade_samp_round = round_samples(crossfade_samp)
  -- Either: FadeLinear, FadeConstantPower, FadeSymmetric, FadeSlow, or FadeFast:
  local fade_shape = "FadeConstantPower"


  ----------------------------------------------------------------------------
  -------------- Initial Checks and Establish Global Functions ---------------
  ----------------------------------------------------------------------------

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

  local grid_type = Editor:grid_type()
  local grid_divisions = Editor:get_grid_beat_divisions(grid_type) -------------------------------------------------

  local sel = Editor:get_selection()
  local region_list = sel and sel.regions and sel.regions:regionlist() --------------------------------------

  -- Check if anything is selected:
  if not region_list or region_list:empty() then
    LuaDialog.Message(
      "Nothing selected!",
      "Please select one or more audio regions before proceeding.",
      LuaDialog.MessageType.Warning,
      LuaDialog.ButtonType.Close
    ):run()
    return
  end

  -- Alert the user if a selected region is not pure audio, thus midi:
  for r in sel.regions:regionlist():iter() do
    local ar = r:to_audioregion()
    if not ar or ar:isnil() then
      LuaDialog.Message(
        "Invalid Selection!",
        "MIDI notes and regions cannot\nbe handled by Rhythm Rabbit.\n\nPlease select only audio regions.\n\n",
        LuaDialog.MessageType.Warning,
        LuaDialog.ButtonType.Close
      ):run()
      return
    end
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

  -- A function to take a transient marker (-which here is just a timeline location in *"absolute"* samples) and
  -- return the nearest two grid lines, *as defined by whatever grid the user has activated in the DAW/editor currently*:
  local function get_nearest_grid_lines(transient)

    local bar_mod = grid_divisions == -1 and 1 or 0 ----------------------------------------
    local beat_div = grid_divisions > 0 and grid_divisions or 1

    if grid_divisions == 0 then
        --print("-Unsupported grid type!") ---------------------- debug! -Need at all? ----------------------------- TO-DO: Must Handle via Popup!(?)
        return
    end

    local map = Temporal.TempoMap.read()

    local transient_sc_pos = map:superclock_at(Temporal.timepos_t(transient))
    local search_range = Temporal.superclock_ticks_per_second() * 2 -- Establishes a *2-second* search-range before and after the input transient marker.
    local nearest_grid_lines = Temporal.TempoMapPoints() -- Have to feed a *TempoMapPoints() object* into grid() to have it filled properly!

    -- "math.max(0, region_sc - search_range)" -to avoid negative values.
    map:grid(nearest_grid_lines, math.max(0, transient_sc_pos - search_range), transient_sc_pos + search_range, bar_mod, beat_div)

    local perf_match = false -- For explicitly keeping-track of situations where the input transient position exactly == a grid_line's.
    local nearest_grid_line_before = nil
    local nearest_grid_line_after = nil

    for i = 0, nearest_grid_lines:size() - 1 do -- Iterate through whatever's now in the "nearest_grid_lines" list, as returned by a use of grid()...
                                                -- Subtract by 1 because it's starting with 0.
      local grid_line = nearest_grid_lines:at(i):sample(sample_rate) -- Convert location of entry in nearest_grid_lines to samples.

      if grid_line == transient then -- Will likely be more common *after* a 'global' (-or esp. a 'granular') alignment operation has taken place.
        perf_match = true
        nearest_grid_line_before = grid_line -- Not techincally 'before', but I'd rather return something that's not nil.
      elseif grid_line <= transient then
        nearest_grid_line_before = grid_line -- Keep mutating this until the last, closest (before) grid_line...
      else
        nearest_grid_line_after = grid_line
        break -- Immediately stop looking(!); all other, later grid lines are irrelevant now.
      end

    end

    return perf_match, nearest_grid_line_before, nearest_grid_line_after

  end

  local function get_discrepancy(marker)

    local discrepancy = 0 -- Will mutate soon to the sample-distance from the input transient (marker) to the nearest grid-line/point.
    local perf_match, nearest_grid_line_before, nearest_grid_line_after = get_nearest_grid_lines(marker)

    if not perf_match then -- Do nothing for perfect matches (-will return 0 for discrepancy)...

      local before_dist = marker - nearest_grid_line_before
      local after_dist = nearest_grid_line_after - marker
      local closest_dist = math.min(before_dist, after_dist) -- Take whichever's the lesser amount (-closer to the TM).

      if closest_dist == after_dist then
        closest_dist = closest_dist * -1 -- Mutate to a *negative* value!
      end

      discrepancy = closest_dist

    end

    return discrepancy

  end

  ----------------------------------------------------------------------------------------------------------------------------------------------------------
  ----------------------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- Split, Align, & Crossfade Selected Regions -------------------------------------------------------
  ----------------------------------------------------------------------------------------------------------------------------------------------------------
  ----------------------------------------------------------------------------------------------------------------------------------------------------------


  Session:save_state("", false, false, false, false, false)

  -- FUNCTIONS: -Move to the top, maybe? ----------------------------- Or only used here???
  local function get_region_ids(playlist)

    local region_ids = {}

    for region in playlist:region_list():iter() do
        local id = region:to_stateful():id():to_s()
        region_ids[id] = true
    end

    return region_ids
  end

  local function get_new_regions(playlist, previous_ids) ---------------- Might want to just insert this into the code below?
    local new_regions = {}
    for region in playlist:region_list():iter() do
      local id_to_check = region:to_stateful():id():to_s()
      if not previous_ids[id_to_check] then
        new_regions[#new_regions + 1] = region
      end
    end
    return new_regions
  end

  -- According to a quick test, using a region ID to identify a region will ONLY be valid BEFORE splitting it up.
  -- In other words, as soon as a region is split, BOTH new regions get completely new IDs, so...
  -- Going to first establish an initial_selection table to ditch relying on the current selection entirely:
  local initial_selection = {}

  -- Will includes the full, original selection, whether or not some don't have any TMs, etc.:
  for region in sel.regions:regionlist():iter() do

    local region_id = region:to_stateful():id():to_s()
    local region_start = region:position():samples()
    local region_length = region:length():samples()
    local region_end = region_start + region_length

    initial_selection[#initial_selection + 1] = {
      region = region,
      region_id = region_id,
      region_start = region_start,
      region_end = region_end
    }

  end

  -- Now sort initial_selection from earliest to latest regions (for 'visual convenience' only(?), really):
  table.sort(initial_selection, function(a, b)
    return a.region_start < b.region_start
  end)

  if debug_pause and debug_pause_popup("SAC: Initial Setup") then return end

  ---------------------------------------------------------------------------------------------------------------------
  -------------------------------------------------- SPLIT REGION(S) --------------------------------------------------
  ---------------------------------------------------------------------------------------------------------------------

  -- Take basically a 'before snapshot' of initial regions upon the current playlist: ------------ But this is a PROBLEM if I'm eventually going to accept regions across multiple tracks/playlists!
  local playlist = initial_selection[1].region:playlist() -- For now, we just need one region from this playlist (-all should be on the same playlist!).
  local initial_region_ids = get_region_ids(playlist)

  -- Begin processing the *initial, un-split* regions... ----------------------------------------------------------------------
  for _, entry in ipairs(initial_selection) do

    local region = entry.region -- Establish the "region" portion from the table/array for this entry.

    if region:has_transients() then -- Skip all regions with no TMs whatsoever...

      -- First, call differentiate_transients *ONCE* (-don't spam Ardour, to help avoid crashing(!)), and log all split-positions:
      local split_positions = {}
      local user_transients, ardour_transients = differentiate_transients(region)

      if #user_transients > 1 then -- Avoid split logic entirely if the region only has only one transient!

        -- Gather ALL split-positions first(!):
        for i, transient in ipairs(user_transients) do
          if i > 1 then -- Ignore the first (i.e. earliest (-after sorting in differentiate_transients)) TM, -no need to split before it.
            local split_position = transient - protect_before_tm_samp_round - crossfade_samp_round
            table.insert(split_positions, split_position)
          end
        end

      -- Now do all the splitting in sequence based on the contents of split_positions:
        local region_to_split = region

        for _, split_position in ipairs(split_positions) do

          local inner_initial_region_ids = get_region_ids(playlist)
          playlist:split_region(region_to_split, Temporal.timepos_t(split_position))
          local inner_new_regions = get_new_regions(playlist, inner_initial_region_ids)

          region_to_split = inner_new_regions[2] -- The one to split next should always be the 2nd (later) entry. ???? -------------------------

        end

      end

    end -- Skip regions with no TMs...

  end

  if debug_pause and debug_pause_popup("SAC: Split Regions") then return end

  ---------------------------------------------------------------------------------------------------------------------------------
  -------------------------------------------------- ESTABLISH NEW/SPLIT REGIONS --------------------------------------------------
  ---------------------------------------------------------------------------------------------------------------------------------

  -- Establish which regions are our new, split ones:
  local split_regions = {}

  for poten_split_region in playlist:region_list():iter() do --------------------- Shouldn't I be 'rescanning'/re-establishing "playlist"???

    local id_to_check = poten_split_region:to_stateful():id():to_s() -- Just check the ID first...

    if not initial_region_ids[id_to_check] then -- If it passes this, then it *will/should* be inserted into split_regions!

      local poten_split_reg_start = poten_split_region:position():samples()
      local poten_split_reg_length = poten_split_region:length():samples()
      local poten_split_reg_end = poten_split_reg_start + poten_split_reg_length

      for _, parent in ipairs(initial_selection) do -- Check poten_split_region against original parents' starts and ends...
                                                    -- -My hacky/lame(?) way to pinpoint which split_region came from which un-split 'parent'...
        local parent_id = parent.region_id           -- Since initial_selection was sorted earliest to latest, it seems important to immediately break
        local parent_start = parent.region_start     -- out of this loop once a match has been found (below), to avoid potential situations where another,
        local parent_end = parent.region_end         -- later parent's start and end conditions could *also* (but incorrectly) match to the region...

        if poten_split_reg_start >= parent_start and poten_split_reg_end <= parent_end then

          split_regions[#split_regions + 1] = {
            split_region = poten_split_region,
            split_reg_pos = poten_split_reg_start, -- Included for sorting, momentarily...
            split_reg_pos_new = nil, -- We'll mutate this later to the actual new position each will need.
            split_reg_sp = nil,
            parent_id = parent_id, -- Getting this ID is/was necessary in the creation of overlaps, later on.
            parent_pos = parent_start
          }
          break -- Again, break-out of the 'parent loop' immediately!

        end

      end

    end

  end

  table.sort(split_regions, function(a, b)

    -- First, group by original parent's timeline position:
    if a.parent_pos ~= b.parent_pos then
        return a.parent_pos < b.parent_pos
    end

    -- Within each parent group, sort children by their own position:
    return a.split_reg_pos < b.split_reg_pos

  end)

  if debug_pause and debug_pause_popup("SAC: Establish Split Regions") then return end

  --------------------------------------------------------------------------------------------------------------------------
  -------------------------------------------------- APPLY SYNC POSITIONS --------------------------------------------------
  --------------------------------------------------------------------------------------------------------------------------

  -- Here we need to ensure that each SP is actually place-able on a *visible* portion of each region.
  -- For this, we may have to extend the region forward by a certain amount, depending on the SP, etc..
  -- The 'tighter' the performance, the closer TMs and SPs will be, and the less likely we'll have to lengthen region starts:
  for _, split_entry in ipairs(split_regions) do

    local split_region = split_entry.split_region
    local split_reg_pos = split_entry.split_reg_pos
    local split_region_pos = split_entry.split_reg_pos --------------------------------------------------------------- TESTING!

    local transient = split_reg_pos + 4410 -- +1/10sec. --------------------------------------------------------------- TESTING!

    -- Get us the discrepency/distance (in samples) to the nearest marker (-before or after is irrelevant right now).
    -- get_discrepancy returns "discrepancy", which can be - or +: negative means the TM is early; positive means it's late.
    -- Multiply by misalign_frac to give us the appropriate, user-defined sample-distance the SP needs to be from the TM:
    local tm_to_sp_samp = get_discrepancy(transient) * misalign_frac
    local tm_to_sp_samp_round = round_samples(tm_to_sp_samp) -- Need to round this to the nearest sample before feeding into set_sync_position(). 

    local potential_sync_pos = transient - tm_to_sp_samp_round -- Subtract here, confirmed.

      -- Now check the potential_sync_pos against min_before_sp_samp_round to keep any created SP 'well away' from a starting/left-side edge:
    if potential_sync_pos - min_before_sp_samp_round < split_region_pos then

      -- Calculate how much extra length (in samples) we need to extend the start/left-side of the region by:
      local start_extension_needed = split_region_pos - potential_sync_pos + min_before_sp_samp_round

      local split_region_start = split_region:start():samples()
      local split_region_length = split_region:length():samples()
  
      -- Make sure there is enough waveform to extend backwards/left: ---------------------- If not, then what? -Keep track of this?
      if split_region_pos >= start_extension_needed and split_region_start >= start_extension_needed then
  
        split_region:trim_to (
          Temporal.timepos_t(split_region_pos - start_extension_needed), ----------------------------------
          Temporal.timecnt_t(split_region_length + start_extension_needed)
        )

        -- NOW add the SP:
        split_region:set_sync_position(Temporal.timepos_t(potential_sync_pos))
        split_entry.split_reg_sp = potential_sync_pos

      end

    else
      -- Set the sync position immediately, as it's guaranteed to be in a visible place, and one that respects min_before_sp_samp_round:
      split_region:set_sync_position(Temporal.timepos_t(potential_sync_pos))
      split_entry.split_reg_sp = potential_sync_pos

    end

  end

  if debug_pause and debug_pause_popup("SAC: Apply Sync Positions") then return end

  ------------------------------------------------------------------------------------------------------------------------
  -------------------------------------------------- REPOSITION REGIONS --------------------------------------------------
  ------------------------------------------------------------------------------------------------------------------------

  -- Literally just move each region until the SP = the nearest grid line.
  -- Not snapping here, but manually positioning. (-Is a snapping method even available? -Doesn't really matter to me, honestly.)

  -- ... (!!) Also, using *only a single loop* here where we would 'spam' Ardour with repeated probes of region positions/lengths and then
  -- immediately *reposition* just the current split_region... -this was crashing Ardour like 75% of the time... -___-
  -- So instead, which so far seems reliable, I've now divided the 'probing' logic and the actual repositioning logic into two separate loops.
  -- Start with the 'probing loop':
  for _, split_entry in ipairs(split_regions) do

    local split_region = split_entry.split_region
    local split_region_pos = split_entry.split_reg_pos
    local split_reg_sp = split_entry.split_reg_sp
    local discrepancy = get_discrepancy(split_reg_sp)
    local split_reg_pos_new = split_region_pos - discrepancy -- *Subtract* here, yes.

    -- Store the calculated position in this particular entry:
    split_entry.split_reg_pos_new = split_reg_pos_new

  end

  for _, split_entry in ipairs(split_regions) do

    local split_reg_pos_new = split_entry.split_reg_pos_new
    print("split_reg_pos_new: " .. split_reg_pos_new)

  end

  if debug_pause and debug_pause_popup("SAC: New Positions Calculation") then return end

  -- NOW, do the actual respositioning of each split_region:
  for _, split_entry in ipairs(split_regions) do

    local split_region = split_entry.split_region
    local split_reg_pos_new = split_entry.split_reg_pos_new

    if split_reg_pos_new ~= nil then -- Don't attempt to move to a nil position, of course...

      split_region:set_position(Temporal.timepos_t(split_reg_pos_new)) -- Wrap it properly.

      --ARDOUR.LuaAPI.usleep(5000) -- Pause for 5 ms -----------------------------------------------------------------

      -- Wait for the next audio process cycle:
      --local callback_ok = ARDOUR.LuaAPI.wait_for_process_callback(0, 1000)

      --if not callback_ok then
        --print("WARNING: Timed out waiting for audio process callback.")
      --end

    end

  end

  if debug_pause and debug_pause_popup("SAC: Repositioning Regions") then return end

  ------------------------------------------------------------------------------------------------------------------
  -------------------------------------------------- ADJUST FADES --------------------------------------------------
  ------------------------------------------------------------------------------------------------------------------

  -- How to determine which should be FadeLinear, and which FadeConstant (or user-defined one)? Hmm...
  -- I.E., how to easily tell if certain side-by-side regions were not moved *relative* to eachother?
  -- ... Or, disregard this and just use FadeConstant (etc.) or FadeLinear for ALL fades? Hmm.....

  local current_parent_id
  local first_reg_of_parent = true
  local last_reg_of_parent = false --------------------------------------------
  
  for _, split_entry in ipairs(split_regions) do

    local split_region = split_entry.split_region
    local parent_id = split_entry.parent_id

    local audio_region = split_region:to_audioregion() -- The fade adjuster bindings are bound to *"AudioRegion"* only!

    if parent_id ~= current_parent_id then -- Start of new 'parent', thus...
      first_reg_of_parent = true
    end

    if first_reg_of_parent then -- Don't adjust (esp.) the 'Fade In' for ANY first (of a parent) region!

      current_parent_id = parent_id
      first_reg_of_parent = false -- Flip to false for the next (2nd) region...

    else -- Only adjust *fade-ins* for now... -No longer going to adjust both 
          -- (-which would be essentially pointless given how this script now handles overlaps):
      audio_region:set_fade_in_length(crossfade_samp_round)
      audio_region:set_fade_in_shape(ARDOUR.FadeShape[fade_shape]) -- Have to insert the string/name this way.

    end

  end

  if debug_pause and debug_pause_popup("SAC: Fades Added") then return end

  ---------------------------------------------------------------------------------------------------------------------
  -------------------------------------------------- ADJUST OVERLAPS --------------------------------------------------
  ---------------------------------------------------------------------------------------------------------------------

  -- TO-DO: Also, this script should detect what layering/overlap setting(s) is currently in place, and warn the user (or flip it for them)
  -- if, say, 'Manual Layering' is currently active. -Also, is that a universal DAW thing?  That would (maybe?) suck if so... -___-
  -- Many things to consider!

  local earlier_split_region = nil
  local region_later = nil
  local first_reg_of_parent = true
  local current_parent_id

  for _, split_entry in ipairs(split_regions) do

    local split_region = split_entry.split_region
    local parent_id = split_entry.parent_id

    if parent_id ~= current_parent_id then -- Would mean we're onto a NEW set of 'children' split regions now, therefore...
      first_reg_of_parent = true -- Will now skip the next block, as it should.
    end

    if first_reg_of_parent then -- First regions of original 'parent' regions should be (initially) skipped! -Still will adjust each, maybe, but as an *earlier_split_region*.

      current_parent_id = parent_id
      earlier_split_region = split_region -- Establish this one as the earlier one now.
      first_reg_of_parent = false -- Mutate so the next (2nd) region won't be skipped like this.

    else

      -- In a nutshell, we just need to compare two positions at this point:
      -- 1: The starting position of the later split_region.
      -- 2: The *starting position* of the earlier_split_region's final/ending *crossfade*.
      -- -Those positions need to (-at a bare minimum-) line-up.
      -- To 'safely' achieve this, however, we must NEVER diminish the length of a latter split_region (from its start),
      -- as that could actively risk cutting-into our protect_before_tm_ms amount (-as well as the SP & TM themselves):
      local earlier_split_reg_start = earlier_split_region:position():samples()
      local earlier_split_reg_length = earlier_split_region:length():samples()
      local earlier_split_reg_end = earlier_split_reg_start + earlier_split_reg_length
      local earlier_split_reg_end_cross_start = earlier_split_reg_end - crossfade_samp_round

      local split_reg_start = split_region:position():samples()
      local split_reg_length = split_region:length():samples()
      local split_reg_sync_pos = split_region:sync_position()

      --local transients = split_region:transients()
      --local user_tm = transients:front() -- There should only be ONE user transient here, and it should be first! --------------------------------

      if split_reg_start > earlier_split_reg_end_cross_start then -- Need to extend the left-side of this later split_region to the appropriate spot...
                                                                  -- If we don't do this and merely lengthen the earlier_split_region (-below), we risk creating
                                                                  -- a *'double-transient'* situation ! ! !
        local samp_to_extend = split_reg_start - earlier_split_reg_end_cross_start

        split_region:trim_to (
          Temporal.timepos_t(split_reg_start - samp_to_extend),
          Temporal.timecnt_t(split_reg_length + samp_to_extend)
        )

      end -- If split_reg_start == earlier_split_reg_end_cross_start, then nothing should happen (-except lengthening the earlier one (-below)), which is fine.

      -- Now extend (or shrink, in some (likely rare) cases) ALL lengths (at the ends) of all earlier_split_regions(!):
      local samp_to_add = split_reg_sync_pos:samples() - earlier_split_reg_end + earlier_reg_extra_after_sp_samp_round
      local new_length = earlier_split_reg_length + samp_to_add

      earlier_split_region:set_length(Temporal.timecnt_t(new_length))

      -- After the operations are complete (upon the current split_region), mutate it accordingly:
      earlier_split_region = split_region

    end

  end

  if debug_pause and debug_pause_popup("SAC: Adjust Overlaps") then return end

end end
