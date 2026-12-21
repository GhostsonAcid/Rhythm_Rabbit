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
  local near_perf_match_thresh_ms = 0.23 -- A value in ms(!); rounds to 10 samples @ 44100 SR, and 11 samples @ 48000; -too little? -too much? Hmm...

  -- Mark Transients related:
  -- Establish a length of time where if a detected trans. marker is this close to an existing one, we won't create one there.  
  local ignore_thresh_ms = 50 -- Value in ms. -50ms too low? Hmm...

  -- Split into Regions related:
  -- The default amount of time to preserve *before* each TM during spliting and 'crossfade' operations:
  local protect_before_tm_ms = 3 -- Value in ms.

  -- *Similar* to protect_before_tm_ms, this will ensure a certain amount of time from the beginning of a region to the onset of its SP:
  local min_before_sp_ms = 5 -- Setting at 1/2 the current crossfade default; feel free to change.

  -- This is the amount of time beyond the next region's SP the script gives to a region's *end*.  So, you'll never immediately hear this audio,
  -- but what it does do is, after a 'Split, Align, & Crossfade' operation, tailor the split regions into a much more convenient
  -- setup. -I.E., every earlier region is guaranteed to extend beyond the next region's SP, so when you're manually tweaking
  -- overlap 'crossfades', you never really have to worry about extending/altering the length of the earlier region:
  local earlier_reg_extra_after_sp_ms = 100 -- 1/10 of a second.

  -- 'Granular Alignment'-related:
  -- The default percentage used for the "off-ness" value:
  local misalign_percent = 10 -- (-An arbitrary -250 to +250 is the 'acceptable range'.)

  -- Fade/Crossfade related:
  -- ms amount to overlap and 'cross-fade' regions by:
  local crossfade_ms = 10 -- Value in ms.

  -- Either: FadeLinear, FadeConstantPower, FadeSymmetric, FadeSlow, or FadeFast.
  -- -Probably don't include alternatives as dd-menu items? Hmm... -------------------------
  --local fade_shape_same_audio = "FadeLinear"
  --local fade_shape_diff_audio = "FadeConstantPower"

  --------------------------------------------------------------------------------------------------
  ------------------------- Convert User/Default Settings To Usable Values -------------------------
  --------------------------------------------------------------------------------------------------

  local sample_rate = Session:nominal_sample_rate()

  local function round_samples(value) -- A function to ensure that sample values are whole numbers.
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

  local misalign_frac = misalign_percent / 100 -- Will mutate later if necessary; max. range = -2.50 to +2.50. ----------- Not really needed up here (-not yet at least).

  local crossfade_samp = (crossfade_ms / 1000) * sample_rate -- Establishing now to check against worst_trans_lag during Split, Align, & Cross...
  local crossfade_samp_round = round_samples(crossfade_samp)

  ------------------------------------------------------------------
  ------------------------- Initial Checks -------------------------
  ------------------------------------------------------------------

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

  ------------------------------------------------------------------------------
  ------------------------- Establish Global Functions -------------------------
  ------------------------------------------------------------------------------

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

  local function get_trans_analysis(regions)

    local total_regions = 0 -- Return.
    local total_trans = 0 -- Return.
    local total_trans_ahead = 0 -- Return.
    local total_trans_lag = 0 -- Return.

    local combined_discrepancies = 0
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

          local perf_match, nearest_grid_line_before, nearest_grid_line_after = get_nearest_grid_lines(transient)

          ----print("Grid line matches exactly?: " .. tostring(perf_match)) -------------------- debug!
          ----print("Nearest before: " .. nearest_grid_line_before)
          ----print("Nearest after: " .. nearest_grid_line_after)

          if perf_match then

            perf_matches = perf_matches + 1 -- Count instances where the input transient's position *perfectly* matches/equals (in samples) the 'before' grid_line.
            combined_discrepancies = combined_discrepancies + 0 -- Being explicit here; not needed.

          else

            local before_dist = transient - nearest_grid_line_before
            local after_dist = nearest_grid_line_after - transient
            local closest_dist = math.min(before_dist, after_dist)

            -- INVERTING THE CONVENTION (to match a typical 'number line')!  Think of it like this now:
            --> A *lagging* TM is *positive*, implying that *time has been added to* the nearest Grid Line's position to get to it.
            --> An *ahead* TM is *negative*, implying that *time has been subtracted from* the nearest Grid Line's position to get to it.

            -- Check for near-perfect matches:
            if closest_dist <= near_perf_match_thresh_samp_round then -- Dealing only with *positive* numbers here.
              near_perf_matches = near_perf_matches + 1
            end

            if closest_dist == before_dist then

              if worst_trans_lag < closest_dist then
                worst_trans_lag = closest_dist -- Mutate worst_trans_lag to whatever 'worst' transient w/res to the grid_line; -NOW ALWAYS POSITIVE!
              end

              combined_lag = combined_lag + closest_dist -- Add ANY to appropriate the combined list...
              total_trans_lag = total_trans_lag + 1 -- Count it.

            else -- Is the after_dist amount...

              closest_dist = closest_dist * -1 -- Mutate to a *negative* value to imply that the transient is *ahead* of this nearest grid line.

              if worst_trans_ahead > closest_dist then
                worst_trans_ahead = closest_dist -- Mutate worst_trans_ahead similarly; -NOW ALWAYS NEGATIVE!
              end

              combined_ahead = combined_ahead + closest_dist -- Add ANY to appropriate the combined list...
              total_trans_ahead = total_trans_ahead + 1 -- Count it.

            end

            combined_discrepancies = combined_discrepancies + closest_dist -- Update the 'combined discrepancies' value.

          end

          total_trans = total_trans + 1 -- Keep track of transients (i.e. transient markers) encountered. -----------------------

        end

      end

      total_regions = total_regions + 1

    end

    -- Calculate final values to return:
    average_discrepancy = combined_discrepancies / total_trans
    average_trans_ahead = combined_ahead / total_trans_ahead
    average_trans_lag = combined_lag / total_trans_lag

    return total_regions,
           total_trans,
           total_trans_ahead,
           total_trans_lag,
           average_discrepancy,
           average_trans_ahead,
           average_trans_lag,
           worst_trans_ahead,
           worst_trans_lag,
           perf_matches,
           near_perf_matches

  end

  -- This is used during the 'Granular Alignment' option...
  -- It's a lot lighter than trying to use get_trans_analysis for *individual* transients(/regions):
  local function get_discrepancy(marker)

    local discrepancy = 0 -- Will mutate soon to the sample-distance from the input transient (marker) to the nearest grid-line/point.
    local perf_match, nearest_grid_line_before, nearest_grid_line_after = get_nearest_grid_lines(marker)

    if not perf_match then -- Do nothing for perfect matches (-will return 0 for discrepancy)...

      local before_dist = marker - nearest_grid_line_before
      local after_dist = nearest_grid_line_after - marker
      local closest_dist = math.min(before_dist, after_dist) -- Take whichever's the lesser amount (-closer to the TM).

      if closest_dist == after_dist then
        closest_dist = closest_dist * -1 -- Mutate to a *negative* value! (-See notes in the get_trans_analysis function.)
      end

      discrepancy = closest_dist

    end

    return discrepancy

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
                                                              -- 6: Adjusting Transparency & Layering (based on user-input).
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

    Session:save_state("", false, false, false, false, false)

    local trans_exist = false
    local some_region_locked = false
    local locked_regions = 0 -- A counter, here.

    -- Initial checks:
    for region in sel.regions:regionlist ():iter () do

      if region:locked() then
        locked_regions = locked_regions + 1
        some_region_locked = true
      end

      if region:has_transients() then
        trans_exist = true
      end

    end

    -- Define our (11) get_trans_analysis returned items *outside* the next scope:
    local total_regions
    local total_trans
    local total_trans_ahead
    local total_trans_lag
    local average_discrepancy
    local average_trans_ahead
    local average_trans_lag
    local worst_trans_ahead
    local worst_trans_lag
    local perf_matches
    local near_perf_matches

    if trans_exist then

      total_regions,
      total_trans,
      total_trans_ahead,
      total_trans_lag,
      average_discrepancy,
      average_trans_ahead,
      average_trans_lag,
      worst_trans_ahead,
      worst_trans_lag,
      perf_matches,
      near_perf_matches =
        get_trans_analysis(sel.regions:regionlist()) -- Give it the *current selection*, which is fine in this case.

    else -- No transient markers were detected for the selected regions...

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

    -- It's not crucial simply for analysis here... But to remain consistent with e.g. 'Align Globally',
    -- we should first ensure that the value used is a *whole sample* (positive or negative).
    -- Using this basic math, any already-whole integer sample amounts should remain the same:
    local average_discrepancy_round = round_samples(average_discrepancy)

    -- Convert stuff for the popup:
    local average_discrepancy_round_ms = (average_discrepancy_round / sample_rate) * 1000

    local average_trans_ahead_round = round_samples(average_trans_ahead)
    local average_trans_ahead_round_ms = (average_trans_ahead_round / sample_rate) * 1000
    local average_trans_lag_round = round_samples(average_trans_lag)
    local average_trans_lag_round_ms = (average_trans_lag_round / sample_rate) * 1000

    local worst_trans_ahead_ms = (worst_trans_ahead / sample_rate) * 1000
    local worst_trans_lag_ms = (worst_trans_lag / sample_rate) * 1000

    --print("global_misalignment: " .. average_discrepancy) --------------------- debug!
    --print("average_discrepancy_round: " .. average_discrepancy_round) ---------------------
    --print("worst_trans_ahead: " .. worst_trans_ahead) ---------------------
    --print("worst_trans_lag: " .. worst_trans_lag) ---------------------

    local lock_text = ""

    if some_region_locked then
      lock_text = tostring("\n• Positionally-locked regions: " .. locked_regions)
    end

    local lag_ahead_text1 = "ahead by" ---------------------- Change to "early by"? -Need it to make more sense given the *negative* sign!
                                                                                    -- -Which I'd like to keep here out of consistency.(?)
    if average_discrepancy_round > 0 then -- Some nice, conditional text. ~Great job!
      lag_ahead_text1 = "lagging by"
    end

    LuaDialog.Message(
      "Transient Marker Analysis Results",
      string.format(
        "• The average misalignment of transient-markers (TMs)\n" ..
        "to grid-lines (GLs) is %s %.2f ms (%d sample(s)).\n\n" ..
        "• Total selected regions: %d" ..
        "%s" .. -- For the conditional 'are some regions locked' text.
        "\n\n• Total transient markers: %d\n" ..
        "• Total transient markers ahead: %d\n" ..
        "• Total transient markers lagging: %d\n\n" ..
        "• Ahead transients average: %.2f ms (%d samples)\n" ..
        "• Worst-case ahead transient: %.2f ms (%d samples)\n\n" ..
        "• Lagging transients average: +%.2f ms (%d samples)\n" ..
        "• Worst-case lagging transient: +%.2f ms (%d samples)\n\n" ..
        "• Perfect TM-to-GL matches: %d\n" ..
        "• Near-perfect TM-to-GL matches (within %d samples): %d\n",
        lag_ahead_text1,
        average_discrepancy_round_ms,
        average_discrepancy_round,
        total_regions,
        lock_text,
        total_trans,
        total_trans_ahead,
        total_trans_lag,
        average_trans_ahead_round_ms,
        average_trans_ahead_round,
        worst_trans_ahead_ms,
        worst_trans_ahead,
        average_trans_lag_round_ms,
        average_trans_lag_round,
        worst_trans_lag_ms,
        worst_trans_lag,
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

    ---------------------- Need to wrap in a rev command!

    -- NOTE:
    -- Ideally, all of this would instead include the logic and settings that the "Rhythm Ferret" uses.(!)
    -- However, for simplicity and lack of needing to submit a PR for TransientDetector bindings (etc.),
    -- this basic logic will do (as inspired by Robin's "_region_transients.lua" snippet):

    local erasure_choice = "irrelevant" -- Soon mutated to something other than "irrelevant" *if* at least one transient marker is seen.

    -- Step #1 is to deal with ALL current, *user-defined* transient markers, otherwise region:transients()
    -- will return *those* locations as well, and we'll end-up creating duplicate markers at those locations...

    -- We must first check for *existing transient MARKERS*:
    for region in sel.regions:regionlist ():iter () do

      if region:has_transients() then -- Boolean; returns true if so...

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

        break -- Breaks out of this loop; no need to repeat this dialog if one selected region is seen with transient markers.

      else -- User need to just select the 'proximity threshold' (or whatever the hell I should call it).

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

    end

    --print("Final ms for ignore_thresh_ms: " .. ignore_thresh_ms)

    local trans_mark_added_counter = 0 -- For keeping track of added markers.
    local trans_mark_not_added_counter = 0 -- For keeping track of non-added markers (due to 'positional conflict').
    local total_regions = 0 -- Counter for number of selected regions processed.

    -- Now convert the desired ignore_thresh_ms to samples:
    ignore_thresh_samp = (ignore_thresh_ms / 1000) * sample_rate -- Convert to samples given the current project's SR.
    ignore_thresh_samp_round = round_samples(ignore_thresh_samp) -- Not strictly necessary I don't think(?); using for consistency/safety.

    if erasure_choice == "add_to" or erasure_choice == "preserve" then

      for region in sel.regions:regionlist ():iter () do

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

      for region in sel.regions:regionlist ():iter () do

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

    local trans_exist = false
    local some_region_locked = false
    local locked_regions_table = {}
    local locked_regions = 0 -- Counter.

    -- Initial checks:
    for region in sel.regions:regionlist ():iter () do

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

    local total_regions,
          total_trans,
          total_trans_ahead,
          total_trans_lag,
          average_discrepancy,
          average_trans_ahead,
          average_trans_lag,
          worst_trans_ahead,
          worst_trans_lag,
          perf_matches,
          near_perf_matches =
            get_trans_analysis(sel.regions:regionlist()) -- Give it the *current selection*, which is fine in this case.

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
      for region in sel.regions:regionlist ():iter () do

        local region_position = region:position():samples()
        local new_region_position = region_position - average_discrepancy_round -- May adjust the region_position *positively or negatively*.

        region:set_position(Temporal.timepos_t(new_region_position)) -- Have to wrap in "Temporal.timepos_t"; doesn't take samples directly; also requires whole integer.

        local new_position_confirm = region:position():samples()

        if new_position_confirm ~= new_region_position then -- Check if repositioning of this region was successful...
          failed_region = true
          --print("REGION REPOSITIONING FAILED!") --------------------- debug!
        end

      end

      -- Now re-run the function to gather *new* data:
      local new_total_regions,
            new_total_trans,
            new_total_trans_ahead, -- Use for popup.
            new_total_trans_lag, -- Use for popup.
            new_average_discrepancy, -- Should = 0, so don't incl? Wait... maybe later to just ask the user about re-running global alignment if is does NOT = 0. ------------
            new_average_trans_ahead, -- Use for popup.
            new_average_trans_lag, -- Use for popup.
            new_worst_trans_ahead, -- Use for popup.
            new_worst_trans_lag, -- Use for popup.
            new_perf_matches, -- Use for popup.
            new_near_perf_matches = -- Use for popup.
              get_trans_analysis(sel.regions:regionlist())

      -- Now re-lock whatever regions accordingly:
      if lock_option == "unlock_lock" then
        for _, region in ipairs(locked_regions_table) do -- Re-lock just formerly-locked regions...
          region:set_locked(true)
        end
      elseif lock_option == "unlock_lock_all" then
        for region in sel.regions:regionlist ():iter () do -- Re-lock/lock ALL selected regions...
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
          lock_text = tostring("\n• Positionally-locked regions restored: " .. locked_regions)
        elseif lock_option == "unlock" then
          lock_text = tostring("\n• Unlocked regions: " .. locked_regions)
        end
      end

      local lag_ahead_text1 = "ahead by"
      local lag_ahead_text2 = "pushed backward"

      if average_discrepancy_round > 0 then
        lag_ahead_text1 = "lagging by"
        lag_ahead_text2 = "brought forward"
      end

      if not failed_region then

        LuaDialog.Message(
          "Repositioning successful!",
          string.format(
            "• The average misalignment of transient-markers (TMs) to\n" ..
            "grid-lines (GLs) was %s %.2f ms (%d sample(s)).\n" ..
            "The selection has now been %s by\n" ..
            "%.2f ms (%d sample(s)) to counteract this.\n\n" ..
            "• Total selected/repositioned regions: %d" ..
            "%s" .. -- Locked-regions-related text...
            "\n\n• Total transient markers: %d\n" ..
            "• New total transient markers ahead: %d\n" ..
            "• New total transient markers lagging: %d\n\n" ..
            "• New ahead transients average: %.2f ms (%.2f samples)\n" ..
            "• New worst-case ahead transient: %.2f ms (%d samples)\n\n" ..
            "• New lagging transients average: %.2f ms (%.2f samples)\n" ..
            "• New worst-case lagging transient: %.2f ms (%d samples)\n\n" ..
            "• New perfect TM-to-GL matches: %d\n" ..
            "• New near-perfect TM-to-GL matches (within %d samples): %d\n",
            lag_ahead_text1,
            average_discrepancy_round_ms,
            average_discrepancy_round,
            lag_ahead_text2,
            average_discrepancy_round_ms_inv, -- 'Inverted' value here to make it make sense, of course...
            average_discrepancy_round_inv, -- This one too.
            total_regions, -- Total before is still the same as total 'new'/after...
            lock_text,
            total_trans,
            new_total_trans_ahead,
            new_total_trans_lag,
            new_average_trans_ahead_round_ms,
            new_average_trans_ahead_round,
            new_worst_trans_ahead_ms,
            new_worst_trans_ahead,
            new_average_trans_lag_round_ms,
            new_average_trans_lag_round,
            new_worst_trans_lag_ms,
            new_worst_trans_lag,
            new_perf_matches,
            near_perf_match_thresh_samp_round, -- Specify threshold amount in samples.
            new_near_perf_matches
          ),
          LuaDialog.MessageType.Info,
          LuaDialog.ButtonType.Close
        ):run()

      else -- Repositioning failed; -SUPER unlikely...

        --print("-Something went wrong! -Repositioning failed!") ------------- debug!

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

    local trans_exist = false -- Basic check to bypass main loop if no TMs are present.

    local no_tm_regions_counter = 0 -- Counters...
    local single_tm_regions_counter = 0
    local multi_tm_regions_counter = 0 -- Need to detect if at least one selected region has *multiple TMs*. -Otherwise,
                                       -- no splitting can take place! -> Then recommend to use 'Adjust Alignment' or w/e.
    local some_region_locked = false

    -- Initial checks:
    for region in sel.regions:regionlist ():iter () do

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

    if not trans_exist then

      LuaDialog.Message(
        "No existing transient markers!",
        string.format(
          "There are currently no (visible) transient markers\n" ..
          "on the selected region(s), and therefore none to split.\n\n" ..
          "Press \"Close\" to return to the main window."
        ),
        LuaDialog.MessageType.Info,
        LuaDialog.ButtonType.Close
      ):run()

      goto show_main_dialog -- Return to the main/initial window.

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
        { type = "label", title = "How much guaranteed, minimum time (in ms) should there be between"},
        { type = "label", title = "the end of an overlap/crossfade and the onset of a transient marker?"},
        { type = "number", key = "protect_before_tm_ms", title = "Protected ms Before",  min = 0, max = 1000, step = 1, digits = 1, default = protect_before_tm_ms }, ----- What does "step" do exactly? Hmm...
        { type = "label", title = ""}, -- Spacer.
        { type = "heading", title = "Alignment Setting:"},
        { type = "label", title = "What \"Misalignment Percentage\" would you like to use?" },
        { type = "label", title = "E.G.: 0% is full transient-marker-to-grid-line alignment." },
        { type = "label", title = "Conversely, setting 100% won't reposition the selection at all." },
        { type = "number", key = "misalign_percent", title = "Misalignment Percentage",  min = -250, max = 250, step = 1, digits = 0, default = misalign_percent },
        -- I suppose *globally-aligned* transients should have approx. equal amounts of TMs *before* and *after* grid lines, no?
        -- 'Cause if all (or most) were either before or after, then a negative value here would be a 'weird equivalent' to simply *nudging*:
        { type = "label", title = "Note that you can also use a negative percentage (as well as" },
        { type = "label", title = "one above 100%) to make alignment worse (-250 to +250%)." },
        { type = "label", title = "~This range can be used for creative effect." }, ------- affect?
        { type = "label", title = ""}, -- Spacer.
        { type = "heading", title = "Crossfade Settings:"},
        { type = "label", title = "How long should generated overlaps/crossfades be?" },
        { type = "number", key = "crossfade_ms", title = "Crossfade Length",  min = 0.1, max = 1000, step = 1, digits = 1, default = crossfade_ms }, ------------
        { type = "dropdown",
          key = "fade_shape",
          title = "Shape",
          values = {
            ["1: Linear"] = "FadeLinear",
            ["2: Constant Power"] = "FadeConstantPower",
            ["3: Symmetric"] = "FadeSymmetric",
            ["4: Slow"] = "FadeSlow",
            ["5: Fast"] = "FadeFast"
          },
          default = "2: Constant Power" ------------------------------- Try "fade_shape" instead?
        },
        { type = "label", title = ""} -- Spacer.
        }
      )
    
      local split_align_cross_result = split_align_cross_dialog:run()
      if not split_align_cross_result then goto show_main_dialog end -- Go back to main dialog.

      -- Establish (and convert) user choices:
      protect_before_tm_ms_choice = split_align_cross_result["protect_before_tm_ms"]
      if protect_before_tm_ms_choice ~= protect_before_tm_ms then -- Mutate all accordingly...
        protect_before_tm_samp = (protect_before_tm_ms_choice / 1000) * sample_rate
        protect_before_tm_samp_round = round_samples(protect_before_tm_samp)
      end

      misalign_percent_choice = split_align_cross_result["misalign_percent"] -- Mutates misalign_percent accordingly.
      if misalign_percent_choice ~= misalign_percent then -- Placing in an 'if ... then' for consistency...
        misalign_frac = misalign_percent_choice / 100 -- Mutate to a value between -2.50 and +2.50.
      end

      crossfade_ms_choice = split_align_cross_result["crossfade_ms"]
      if crossfade_ms_choice ~= crossfade_ms then
        crossfade_samp = (crossfade_ms_choice / 1000) * sample_rate
        crossfade_samp_round = round_samples(crossfade_samp)
      end

      fade_shape = split_align_cross_result["fade_shape"]

    end

    -------------------------------------------------------------------------------------------------------------------
    -------------------------------------------------- INITIAL SETUP --------------------------------------------------
    -------------------------------------------------------------------------------------------------------------------

    -- Unlock locked regions, if necessary:
    if some_region_locked then
      for region in sel.regions:regionlist():iter() do
        region:set_locked(false)
      end
    end

    if debug_pause and debug_pause_popup("SAC: Initial Setup") then return end

    --------------------------------------------------------------------------------------------------------------------------------
    -------------------------------------------------- ESTABLISH 'PARENT' REGIONS --------------------------------------------------
    --------------------------------------------------------------------------------------------------------------------------------

    -- Going to first establish a "parents" table to conveniently package relevant
    -- info, and thus ditch relying on the current selection entirely:
    local parents = {}

    for parent in sel.regions:regionlist():iter() do

      local parent_id = parent:to_stateful():id():to_s()
      local parent_pl = parent:playlist()

      local parent_pos = parent:position():samples()
      local parent_len = parent:length():samples()
      local parent_start = parent:start():samples()
      local parent_full_start = parent_pos - parent_start
      local parent_end = parent_start + parent_len -- The 'invisible' (i.e. 'start sample distance') + visible length.

      local user_transients = {}
      local split_positions = {}

      if parent:has_transients() then -- We simply won't clone regions that originally had no TMs...
    
        -- Call differentiate_transients ONCE for this original parent region:
        user_transients = differentiate_transients(parent) -- Don't need or care about any returned ardour_transients, btw.

        if #user_transients > 1 then -- I think I'll now NOT include/clone/manipulate regions with just one TM.
                                     -- I shouldn't ever even select a 1-TM region if I'm executing the 'SAC' logic anyway.
          parents[#parents + 1] = {
            parent_reg = parent,
            parent_id = parent_id,
            parent_pl = parent_pl,
            parent_pos = parent_pos,
            parent_len = parent_len,
            parent_start = parent_start,
            parent_full_start = parent_full_start,
            parent_end = parent_end,
            user_transients = user_transients
          }

        end
    
      end

    end

    -- Now ensure that parents are sorted from earliest to latest:
    table.sort(parents, function(a, b)
      return a.parent_pos < b.parent_pos
    end)

    if debug_pause and debug_pause_popup("SAC: Establish Parent Regions") then return end

    -------------------------------------------------------------------------------------------------------------------------------
    -------------------------------------------------- ESTABLISH 'CHILD' REGIONS --------------------------------------------------
    -------------------------------------------------------------------------------------------------------------------------------

    -- This script will clone new "child" regions into existence soon.  But first we need to
    -- collect and carefully manipulate all the relevant info for each...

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


    -- This "children" table will contain all the regions we'll clone afterwards.
    -- I'm going to try to carefully calculate (and mutate) ALL data necessary for adequate cloning...
    -- Good luck to me... -___-
    local children = {}

    for _, parent in ipairs(parents) do

      -- Establish various parent region attributes:
      local parent_reg = parent.parent_reg
      local parent_id = parent.parent_id
      local parent_pl = parent.parent_pl

      local parent_pos = parent.parent_pos
      local parent_len = parent.parent_len
      local parent_start = parent.parent_start
      local parent_full_start = parent.parent_full_start
      local parent_end = parent.parent_end

      local user_transients = parent.user_transients -- Should now be *2* TMs minimum!
      local user_trans_total = #user_transients -- Establish total # of TMs.

      -- Establish the variables for interacting with the previous child processed...
      -- The only thing subject to change for a *previous* child is its prev_child_len_new (length).
      -- But other data points are needed to calculate stuff for the current/next child region: -----------------------------
      local prev_child_reg = nil
      local prev_child_id = nil

      local prev_child_pos_orig = nil -- Erase whichever here ^v are not needed for adjacent/next-child processing! ------------------
      local prev_child_len_orig = nil
      local prev_child_start_orig = nil
      local prev_child_end_orig = nil
      local prev_child_pos_new = nil
      local prev_child_len_new = nil
      local prev_child_start_new = nil
      local prev_child_end_new = nil

      local prev_child_tm_orig = nil
      local prev_child_sp_orig = nil
      local prev_child_tm_new = nil
      local prev_child_sp_new = nil

      local prev_safe_to_operate_on = nil
      local prev_tm_absol_samp_pos = nil

      for _, transient in user_transients do -- There will be *one child per TM*, so we can start a loop based on user_transients...

        --------------------------------------------------------------------------------------------------------------------
        -------------------------------------------------- FIRST CHILDREN --------------------------------------------------
        --------------------------------------------------------------------------------------------------------------------

        -- A first child will have its position and 'start' established based on the parent's.

        if user_transients[1] then -- Unique handling for 'first children'; ignore any previous child.

          local tm_absol_samp_pos = transient -- I wonder if I should include this in the children table... Hmm... ----------------------

          local child_pos_orig = parent_pos -- Keep.
          local child_len_orig = nil -- Will determine when we get to the next child...
          local child_start_orig = parent_start -- Keep.
          local child_end_orig = nil -- Will determine when we get to the next child...
  
          local child_pos_new = parent_pos -- Will mutate shortly, if necessary...
          local child_len_new = nil  -- Will determine when we get to the next child...
          local child_start_new = parent_start -- Will mutate shortly, if necessary...
          local child_end_new = nil -- Will determine when we get to the next child...

          local tm_to_gl_samp = get_discrepancy(tm_absol_samp_pos) -- Returns the samp dist from TM to the nearest grid line (GL); negative means the TM is ahead.
          local tm_to_sp_samp = tm_to_gl_samp * misalign_frac -- Multiply by the user-defined 'misalignment' amount.
          local tm_to_sp_samp_round = round_samples(tm_to_sp_samp) -- Round it to the nearest whole sample.
          local sp_to_gl_samp = tm_to_gl_samp - tm_to_sp_samp_round ----------------------------

          -- Now mutate to clarify the actual, new position we'll use during cloning:
          child_pos_new = child_pos_orig - sp_to_gl_samp -- -Subtract? -Add?!?! ----------------------------------- CHECK!
  
          local safe_pos = tm_absol_samp_pos - tm_to_sp_samp_round - min_before_sp_samp_round -- Establish the MINIMUM 'safe' position required for ultimately applying the SP.
          local safe_to_operate_on = true
          
          if safe_pos < child_pos_orig then -- Have to extend the left-side of the region!

            -- Calculate how much extra length (in samples) we need to extend the start/left-side of the region by:
            local start_extension_needed = child_pos_orig - safe_pos
        
            -- Make sure there is enough space (-on the timeline AND in the region's waveform-) to extend backwards/left:
            if child_pos_orig >= start_extension_needed and child_start_orig >= start_extension_needed then
  
              child_pos_new = child_pos_orig - start_extension_needed - sp_to_gl_samp ------------ Again, subtract here???
              --child_len_new = child_len_orig + start_extension_needed
              child_start_new = child_start_orig - start_extension_needed
              child_end_new = child_end_orig -- No need to manipulate this (-here/yet).
  
            else
              safe_to_operate_on = false -- Keep track of unsafe ones! ----------- Should skip these later, and add something in a popup! --------------
            end
  
          end

          local child_tm_orig = tm_absol_samp_pos - child_pos_orig + child_start_orig -- RELATIVE TO the 'zero-start' position!
          local child_sp_orig = child_tm_orig - tm_to_sp_samp_round ---------------- Subtract here?!?!!!??!?? --------------
  
          local child_tm_new = tm_absol_samp_pos - child_pos_new + child_start_new -- RELATIVE TO the 'zero-start' position!
          local child_sp_new = child_tm_new - tm_to_sp_samp_round ---------------- Subtract here?!?!!!??!?? --------------
  
          children[#children + 1] = {
            parent_id = parent_id,
            parent_pl = parent_pl, -- Current playlist of the parent.
            parent_pos = parent_pos, -- Still needed for sorting later? ---------------------------

            child_reg = nil, -- The exact 'region' object; will determine after cloning...
            child_id = nil, -- Same.

            child_pos_orig = child_pos_orig,
            child_len_orig = nil, -- Will determine with next child...
            child_start_orig = child_start_orig,
            child_end_orig = nil, -- Same.
            child_pos_new = child_pos_new,
            child_len_new = nil, -- Same.
            child_start_new = child_start_new,
            child_end_new = nil, -- Same.
            -- Samp distances relative to the *furthest-left* edge of the region: (! ! !)
            child_tm_orig = child_tm_orig, -- Not really necessary now, but maybe later if the user moves a TM and this is detected? -------------------
            child_sp_orig = child_sp_orig, -- Same.
            child_tm_new = child_tm_new, -- Same.
            child_sp_new = child_sp_new, -- Same.

            misalign_frac = misalign_frac,
            safe_to_operate_on = safe_to_operate_on
          }

          -- Now, establish this child as the PREVIOUS CHILD PROCESSED(!):
          prev_child_reg = parent_reg
          prev_child_id = nil

          prev_child_pos_orig = child_pos_orig
          prev_child_len_orig = child_len_orig
          prev_child_start_orig = child_start_orig
          prev_child_end_orig = child_end_orig
          prev_child_pos_new = child_pos_new
          prev_child_len_new = child_len_new
          prev_child_start_new = child_start_new
          prev_child_end_new = child_end_new

          prev_child_tm_orig = child_tm_orig -- Again, relative to fully-extended-left starts of the region...
          prev_child_sp_orig = child_sp_orig
          prev_child_tm_new = child_tm_new
          prev_child_sp_new = child_sp_new

          prev_safe_to_operate_on = safe_to_operate_on
          prev_tm_absol_samp_pos = tm_absol_samp_pos

        ---------------------------------------------------------------------------------------------------------------------
        -------------------------------------------------- MIDDLE CHILDREN --------------------------------------------------
        ---------------------------------------------------------------------------------------------------------------------

        -- A middle child will have *both* of its ends adjusted according to what *it* requires,
        -- as well as what its adjacent 'siblings' require of it.
        -- We'll also adjust the end and length of the previous child.

        elseif not user_transients[user_trans_total] then -- I.E. not the last child region...

          local tm_absol_samp_pos = transient

          local child_pos_orig = tm_absol_samp_pos - protect_before_tm_samp_round - crossfade_samp_round -- Initial estimate.
          local child_len_orig = nil -- Will determine with the next child...
          local child_start_orig = child_pos_orig - parent_full_start -- Initial estimate.
          local child_end_orig = nil -- Will determine with the next child...
  
          local child_pos_new = nil -- Determined in a moment...
          local child_len_new = nil
          local child_start_new = nil
          local child_end_new = nil

          local tm_to_gl_samp = get_discrepancy(tm_absol_samp_pos)
          local tm_to_sp_samp = tm_to_gl_samp * misalign_frac
          local tm_to_sp_samp_round = round_samples(tm_to_sp_samp)
          local sp_to_gl_samp = tm_to_gl_samp - tm_to_sp_samp_round

          -- Now mutate to clarify the actual, new position we'll use during cloning:
          child_pos_new = child_pos_orig - sp_to_gl_samp -- -Subtract? -Add?!?! ----------------------------------- CHECK!
  
          local safe_pos = tm_absol_samp_pos - tm_to_sp_samp_round - min_before_sp_samp_round -- Establish the MINIMUM 'safe' position required for ultimately applying the SP.
          
          -- Again, this portion just deals with extending the left-side starting position of the current child:
          if safe_pos < child_pos_orig then -- Have to extend the left-side of the region!

            -- Calculate how much extra length (in samples) we need to extend the start/left-side of the region by:
            local start_extension_needed = child_pos_orig - safe_pos
  
            child_pos_new = child_pos_orig - start_extension_needed - sp_to_gl_samp ------------ Again, subtract here???
            child_len_new = child_len_orig + start_extension_needed
            child_start_new = child_start_orig - start_extension_needed
            child_end_new = child_end_orig -- No need to manipulate this (-here/yet).
  
          else -- No extension needed!

            child_pos_new = child_pos_orig - sp_to_gl_samp ------------ Again, subtract here???
            child_len_new = child_len_orig
            child_start_new = child_start_orig
            child_end_new = child_end_orig -- No need to manipulate this (-here/yet).

          end

          local child_tm_orig = tm_absol_samp_pos - child_pos_orig + child_start_orig
          local child_sp_orig = child_tm_orig - tm_to_sp_samp_round ---------------- Subtract here?!?!!!??!?? --------------
  
          local child_tm_new = tm_absol_samp_pos - child_pos_new + child_start_new
          local child_sp_new = child_tm_new - tm_to_sp_samp_round ---------------- Subtract here?!?!!!??!?? --------------
  
          children[#children + 1] = {
            parent_id = parent_id,
            parent_pl = parent_pl, -- Current playlist of the parent.
            parent_pos = parent_pos, -- Still needed for sorting later? ---------------------------

            child_reg = nil, -- The exact 'region' object; will determine after cloning...
            child_id = nil, -- Same.

            child_pos_orig = child_pos_orig,
            child_len_orig = parent_len,
            child_start_orig = parent_start,
            child_end_orig = parent_end,
            child_pos_new = child_pos_new,
            child_len_new = child_len_new,
            child_start_new = child_start_new,
            child_end_new = child_end_new,

            child_tm_orig = child_tm_orig,
            child_sp_orig = child_sp_orig,
            child_tm_new = child_tm_new,
            child_sp_new = child_sp_new,

            misalign_frac = misalign_frac,
            safe_to_operate_on = safe_to_operate_on
          }








          -- Now, establish this child as the PREVIOUS CHILD PROCESSED!:
          prev_child_reg = parent_reg
          prev_child_id = nil

          prev_child_pos_orig = child_pos_orig
          prev_child_len_orig = parent_len
          prev_child_start_orig = parent_start
          prev_child_end_orig = parent_end
          prev_child_pos_new = child_pos_new
          prev_child_len_new = child_len_new
          prev_child_start_new = child_start_new
          prev_child_end_new = child_end_new

          prev_child_tm_orig = child_tm_orig
          prev_child_sp_orig = child_sp_orig
          prev_child_tm_new = child_tm_new
          prev_child_sp_new = child_sp_new

          prev_safe_to_operate_on = safe_to_operate_on
          prev_tm_absol_samp_pos = prev_tm_absol_samp_pos

        -------------------------------------------------------------------------------------------------------------------
        -------------------------------------------------- LAST CHILDREN --------------------------------------------------
        -------------------------------------------------------------------------------------------------------------------

        -- A last child will have its length and end established based on the parent's.
        -- We'll also adjust the end and length of the previous child.

        else









        end

      end






        local region_to_split = parent_reg -- Start with the parent_reg, of course; will mutate soon as the parent is split into 'children'...

        local current_split_pos_num = 0
        --local last_split = false
        local total_split_positions = #split_positions

        for _, split_position in ipairs(split_positions) do

          current_split_pos_num = current_split_pos_num + 1

          -- Get a 'snapshot' of all of the current region IDs on this one track's playlist:
          local inner_initial_region_ids = get_region_ids(playlist)

          -- MAKE THE SPLIT:
          playlist:split_region(region_to_split, Temporal.timepos_t(split_position))

          -- Now, find the *2* newly-created regions; and also get and apply TM positions collected earlier:
          local two_new_regions = {}

          -- Paul has now confirmed to me (on the IRC) that iterating through the playlist like this should return regions
          -- in chronological order (earliest to latest) and then by *index layer*:
          -- Quoting him directly: "yes, playlists are arranged in temporal order, then layer order", and
          -- "i.e. if there are two regions placed at the same position, they will (or should be) occur in layer order (reversed, bottom to top)".
          -- Therefore, I should be able to 'catch' the two_new_regions and add their data to split_regions reliably and safely like so:
          for poten_new_region in playlist:region_list():iter() do -- NEW REGION-CHECKING LOOP!

            local id_to_check = poten_new_region:to_stateful():id():to_s()
            local poten_split_reg_start = poten_new_region:position():samples()

            local stop_checking = false

            if not inner_initial_region_ids[id_to_check] then -- The region is NEW! -It MUST be added to at least two_new_regions...
                                                              -- Only *first/left-side* regions should be added to split_regions, UNLESS this was the last split for the original parent...
              two_new_regions[#two_new_regions + 1] = poten_new_region -- So add it to two_new_regions.

              -- Establish the current TM in the user_transients associated with this parent:
              local tm_num = current_split_pos_num + #two_new_regions - 1
              local current_tm = user_transients[tm_num]

              if #two_new_regions == 1 then

                split_regions[#split_regions + 1] = {
                  parent_id = parent_id, -- Getting this ID is/was necessary in the creation of overlaps, later on.
                  parent_pos = parent_pos,
                  split_region = poten_new_region,
                  split_reg_pos = poten_split_reg_start, -- Included for sorting, momentarily...
                  split_reg_pos_new = nil, -- We'll mutate this later to the actual new position each will need.
                  split_reg_tm = current_tm,
                  split_reg_sp = nil
                }

              elseif #two_new_regions == 2 then

                stop_checking = true -- No need to continue checking if the two have been identified!

                -- And then do NOT add the 2nd region in two_new_regions to split_regions UNLESS it's the LAST split that's happening for this parent:
                if current_split_pos_num == total_split_positions then -- For FINAL splits/split-positions, we MUST now include that right-side region into split_regions!!!

                  split_regions[#split_regions + 1] = {
                    parent_id = parent_id,
                    parent_pos = parent_pos,
                    split_region = poten_new_region,
                    split_reg_pos = poten_split_reg_start,
                    split_reg_pos_new = nil,
                    split_reg_tm = current_tm,
                    split_reg_sp = nil
                  }

                end

              end

              if stop_checking then
                break -- Will break from the 'for poten_new_region' loop...
              end

            end

          end

          --if #two_new_regions ~= 2 then
            --error("Expected exactly 2 newly-created regions after split!")
          --end

          -- Establish the NEXT region to split:
          region_to_split = two_new_regions[2] -- The one to split next should *always* be the 2nd (latter) entry.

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

    if debug_pause and debug_pause_popup("SAC: Split & Establish Split Regions") then return end






    ----------------------------------------------------------------------------------------------------------------
    -- Won't even need to do this I don't think:
    -- Take basically a 'before snapshot' of initial regions upon the current playlist: ------------ But this is a PROBLEM if I'm eventually going to accept regions across multiple tracks/playlists!
    local playlist = parents[1].region:playlist() -- For now, we just need one region from this playlist (-all should be on the same playlist!).
    local initial_region_ids = get_region_ids(playlist)


    -- Should just incorporate this into the script; don't use as this function:
    local function get_region_ids(playlist)

      local region_ids = {}

      for region in playlist:region_list():iter() do
          local id = region:to_stateful():id():to_s()
          region_ids[id] = true
      end

      return region_ids
    end

    ----------------------------------------------------------------------------------------------------------------





    --------------------------------------------------------------------------------------------------------------------------
    -------------------------------------------------- APPLY SYNC POSITIONS --------------------------------------------------
    --------------------------------------------------------------------------------------------------------------------------

    -- Here we need to ensure that each SP is actually place-able on a *visible* portion of each region.
    -- For this, we may have to extend the region forward by a certain amount, depending on the SP, etc..
    -- The 'tighter' the performance, the closer TMs and SPs will be, and the less likely we'll have to lengthen region starts:
    for _, split_entry in ipairs(split_regions) do

      local split_region = split_entry.split_region
      local split_reg_pos = split_entry.split_reg_pos
      local split_reg_tm = split_entry.split_reg_tm

      -- Get us the discrepency/distance (in samples) to the nearest marker (-before or after is irrelevant right now).
      -- get_discrepancy returns "discrepancy", which can be - or +: negative means the TM is early; positive means it's late.
      -- Multiply by misalign_frac to give us the appropriate, user-defined sample-distance the SP needs to be from the TM:
      local tm_to_sp_samp = get_discrepancy(split_reg_tm) * misalign_frac
      local tm_to_sp_samp_round = round_samples(tm_to_sp_samp) -- Need to round this to the nearest sample before feeding into set_sync_position(). 

      local potential_sync_pos = split_reg_tm - tm_to_sp_samp_round -- Subtract here, confirmed.

       -- Now check the potential_sync_pos against min_before_sp_samp_round to keep any created SP 'well away' from a starting/left-side edge:
      if potential_sync_pos - min_before_sp_samp_round < split_reg_pos then

        -- Calculate how much extra length (in samples) we need to extend the start/left-side of the region by:
        local start_extension_needed = split_reg_pos - potential_sync_pos + min_before_sp_samp_round

        local split_region_start = split_region:start():samples()
        local split_region_length = split_region:length():samples()
    
        -- Make sure there is enough space to extend backwards/left: ---------------------- If not, then what? -Keep track of this?
        if split_reg_pos >= start_extension_needed and split_region_start >= start_extension_needed then
    
          split_region:trim_to (
            Temporal.timepos_t(split_reg_pos - start_extension_needed), ----------------------------------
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
      --local split_reg_pos = split_entry.split_reg_pos
      local split_reg_sp = split_entry.split_reg_sp
      local discrepancy = get_discrepancy(split_reg_sp)
      --local split_reg_pos_new = split_reg_pos - discrepancy -- *Subtract* here, yes.

      local current_region_pos = split_region:position():samples() -- Get the CUURENT position, since it was moved earlier, potentially. --------------------
      local split_reg_pos_new = current_region_pos - discrepancy -- *Subtract* here, yes.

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
        local callback_ok = ARDOUR.LuaAPI.wait_for_process_callback(0, 1000)

        if not callback_ok then
          print("WARNING: Timed out waiting for audio process callback.")
        end

      end

    end

    if debug_pause and debug_pause_popup("SAC: Repositioning Regions") then return end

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

    ------------------------------------------------------------------------------------------------------------------------
    -------------------------------------------------- ADJUST TIME DOMAIN --------------------------------------------------
    ------------------------------------------------------------------------------------------------------------------------

    -- Flip all 'time domains' to BeatTime!  For now, this will be the 'standard' with this script...
--[[
    for _, split_entry in ipairs(split_regions) do

      local split_region = split_entry.split_region
      split_region:set_position_time_domain(1) -- 0 for AudioTime, 1 for BeatTime. o___o ... ~FINALLY, some simple code! :)

    end

    if debug_pause and debug_pause_popup("SAC: Adjust Time Domain") then return end
--]]
  end

  ------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- Option 5: Adjust Alignment -------------------------------------------------------
  ------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------------------------------------------------------------------------------------------

  if main_editing_option == "adj_align" then

    Session:save_state("", false, false, false, false, false)

    local some_region_has_multi_trans = false -- Need to detect if any selected region has multiple transient markers on it.
    local all_have_trans = true -- Check if all regions have transients; if not, we will ask to make a new selection!(?)
    local some_region_locked = false
    local locked_regions_table = {}
    local locked_regions = 0 -- Counter.

    -- Initial checks:
    for region in sel.regions:regionlist ():iter () do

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
    for region in sel.regions:regionlist ():iter () do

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
      for region in sel.regions:regionlist ():iter () do -- Re-lock/lock ALL selected regions...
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


  end

  --------------------------------------------------------------------------------------------------------------------------------------------------
  --------------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- Option 7: Manage Transient Markers -------------------------------------------------------
  --------------------------------------------------------------------------------------------------------------------------------------------------
  --------------------------------------------------------------------------------------------------------------------------------------------------

  if main_editing_option == "man_trans" then

    Session:save_state("", false, false, false, false, false)

    local trans_exist = false

    for region in sel.regions:regionlist ():iter () do
      if region:has_transients() then
        trans_exist = true
        break -- Break out of the loop.
      end
    end

    if trans_exist then

      local clear_all_dialog = LuaDialog.Dialog("Delete all existing transient markers?", {
        { type = "heading", title = "⚠ WARNING:"},
        { type = "label", title = "You are about to clear (i.e. erase) ALL transient" }, -- Spacer
        { type = "label", title = "markers present on the selected region(s)." },
        { type = "label", title = "" }, -- Spacer
        { type = "label", title = "Hit \"Cancel\" to return to the main window, or \"Okay\" to erase them." },
        { type = "label", title = " " } -- Spacer
        }
      )

      local confirm_result = clear_all_dialog:run()

      if confirm_result then
      
        for region in sel.regions:regionlist ():iter () do
          region:clear_transients()
        end

      else

        goto show_main_dialog -- Return to the main/initial window if the user hits Cancel.

      end
      
    else -- No transient markers were detected for the selected regions...

      LuaDialog.Message(
        "No existing transient markers!",
        string.format(
          "There are currently no (visible) transient markers\n" ..
          "on the selected region(s), and therefore none to clear.\n\n" ..
          "Press \"Close\" to return to the main window."
        ),
        LuaDialog.MessageType.Info,
        LuaDialog.ButtonType.Close
      ):run()

      goto show_main_dialog -- Return to the main/initial window.

    end

  end

  ------------------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- Option 8: Manage Overlaps & Crossfades -------------------------------------------------------
  ------------------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------------------------------------------------------------------------------------------------------

  if main_editing_option == "man_overlap_cross" then

    Session:save_state("", false, false, false, false, false)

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

      --{ type = "label", title = "• Option 1 lets you detect and mark transients onto the selected region(s)." },
      --{ type = "label", title = "• Option 2 will calculate how far 'off' all of the selected regions are" },
      --{ type = "label", title = "from the tempo map's ideal, and then shift them all, collectively," },
      --{ type = "label", title = "to acheive the most aligned result." },
      --{ type = "label", title = "• Option 3 lets you split the selection at a specified amount before each transient." },
      --{ type = "label", title = "• Option 4 aligns the selected regions to the tempo map according to their" },
      --{ type = "label", title = "transient markers, and by a specified 'stength' amount (0-100%)." },
      --{ type = "label", title = "• Option 5 creates and/or amends crossfade lengths and types between selected regions." }

end end

  -------------------------------------------------------------------------------------------------------
  ------------------------------------------ Development Notes ------------------------------------------
  -------------------------------------------------------------------------------------------------------

  --[[----------- Possible User-specified Variables --------------

  -- 'threshold' amount (-however it's used by Rhythm Ferret). .... -Might be postponing or just not including for now... :/
  -- 'sensitivity' amount (-however it's used by Rhythm Ferret). .... -Same.

  -- For 'global' alignment, I think nothing? -Any further adjustments should be done via *nudging*.(!)
      -- Would simply move the region (or regions(???)) and then report by how much (e.g. present some kiond of analysis).

  -- 'split_before' amount (-ms to split *before* each transient marker, to *absolutely ensure* no split through a transient itself(!)).

  -- 'alignment_factor' amount (-from 0 to 1 (0-100%)).

  -- 'overlap_amount' (-ms amount to overlap and cross-fade regions by).
  -- 'fade_distance_from_trans' (-a guaranteed ms amount (i.e. 'buffer'/space) from the end of a crossfade to a transient marker).
      -- Ideally this matches the "split_before" ms amount!
  -- 'crossfade_type' (-the shape type to be used).
      -- We'd *always* lengthen/adjust the *latter* region's start accordingly.(?)
      -- Why? -To not end-up with potential *double-transients* in some potential cases...
      -- E.G. you could easily lengthen a region (at its end), then end-up with
      -- a transient at that region's end, and then immediately a repeat
      -- of that exact transient at the beginning of the next region. -Not good! -MUST avoid!!! :O


  -------------- *Current* Ardour Workflow --------------

  -- 1. Use Rhythm Ferret to detect transients until satisfied with the result.
  -- 2. Use Rhythm Ferret to split into regions at *exactly* those detection points.
  -- 3. RMB -> Selected Regions -> Position -> Snap Position to Grid
  -- 4. Manually edit the rest (i.e. region-lengths, overlaps, and fades).

  -- Clearly, therefore, the most pressing (i.e. needed (i.e. greatly desired)) aspect here is
  -- the ability to automatically overlap and fade between selected regions.

  -- And then second, but just for me personally, a kind of 'global alignment' feature is desireable
  -- (but of course not critical), as the original timing from what I heard on headphones to what was
  -- actually being recorded in Audacity (o___o) is of course lost/completely unknown to me at this point.
  -- -Who knows how much latency there was, if any? -Etc...

  -- But then, 


  -------------- Differences in Workflow compared to Ardour's current, built-in Abilities --------------

  -- Trying to justify here why I should continue making this script...
  -- (I mean, if there's 'too' few differences, and the benefits won't be that obvious, then why do it?)

  -- 1. Transient markers are *persistent* here, and this is the most important difference.
      -- This allows for further transient-to-grid alignment operations in the future, *without re-determination of transients.*
      -- Thus, if you've already manually, painstakingly edited the existing transients markers, they will remain.
      -- Ensures crossfades remain at whatever specified (or updated) 'distance' from given transients.
  -- 2. Transient markers do NOT necessarily imply region split locations.
      -- Again, this...
  -- 3. 'Transient Analysis' is a convenient tool for checking overall transient 'tightness' from song-to-song or part-to-part.


  -------------- Other Ideas/Notes --------------

  1. You could have a persisent .tsv(?) log, one per project OR snapshot(???) to keep track of ORIGINAL split-region positions.
    - Might be useful if you aligned to 100% (from original positions), say, did a bunch
      of other editing, *then* decided you'd like to hear what 90%, etc., sound like.
    - Setting back to 0% aligned (i.e. original positions) would require either:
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
      one of more regions are backed-up. -DIFFICULT TO IMPLEMENT! -NOT REALLY WORTH IT (-for me personally)?



  In order to split into smaller regions (-i.e. ones with x1 TM (transient marker) and x1 SP (sync position)), we must:
  
  1. Ensure that the regions have been globally aligned (whether by this script, manually by the user, or simply because it was recorded
      with proper latency compensation, etc.).
    -If analysis shows this to likely have been skipped, just warn the user.
  2. Know what protect_before_tm_ms is.
  3. Know what the alignment_strength is??? Hmm...
  .....
    -Yes, I think we should prioritize *shrinking the time* (# of samples) from the beginning or end of a crossfade to the TM.
    -So if align_strength is 100(%), for example, then the SP and TM should overlap/correspond perfectly, and all you have is crossfade_ms + protect_before_tm_ms.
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

    --And so What does the above depend on?.. -> ACTUAL Alignment! -Alignment (and align_strength) *will* determine how long we
    need to lengthen latter regions (-to 'safely' fill gaps between regions), and therefore where to split them, etc.!

  -Now, should the SP be allowed to exist within the crossfade portion?  With further, manual editing, it
  feels a bit 'unsafe' to let it into that portion. -Because once the SP is accidentally out of view (due
  to region trimming), it seems to stop working, and even seems buggy upon the region actually (-from testing).
  Therefore, it's best to keep it right at the boundary (end) of a crossfade?

  Going backwards, and for a transient that was *early*, we have:
  1. The SP.
  2. The portion of the waveform between the SP and TM, if any.
  3. The actual transient audio (and TM). (-Again, this and the above might all occupy a single sample if align_strength = 100%.)
  4. The portion of the waveform before the TM that's explicitly "protected" by protect_before_tm_ms.
  5. Any additional portion of audio needed (if any; of the latter region) to reach the end of the previous region.
  6. Crossfade/overlap portion... --> Only HERE/now do we know where to split!

  ...
  So, new, potential workflow:
  0. Analyze (-out of curiosity).
  1. Add TMs.
  2. Manually position them. -Important! (-Fun! (-Maybe?)) :P :)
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




  "
  
  
  
  "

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

  Alignment for regions with multiple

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

  -----------------------------------------------------]]