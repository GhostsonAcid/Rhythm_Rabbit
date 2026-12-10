ardour {
  ["type"] = "EditorAction",
  name = "Rhythm Rabbit",
  license = "GPL",
  author = "Joseph K. Lookinland",
  description = [[       This script lets you more efficiently align
  and edit recorded drum audio to the project's tempo map.
  (v1.0 Pre) (2026-12-15?)]]
}

function factory () return function ()

  --------------------------------------------------------------------------------------
  -------------- Step 0: Initial Checks and Establish Global Functions ---------------
  --------------------------------------------------------------------------------------

  local sel = Editor:get_selection()
  local region_list = sel and sel.regions and sel.regions:regionlist()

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

  local function differentiate_transients (region)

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
    print("Our temporary transient marker temp_trans_mark: " .. temp_trans_mark) ------------------------ Convert to a 'debug print'.

    local transients = region:transients() -- List of detected transient posisions (in samplepos_t).

    -- Tables for storing *current, user-defined transient markers*, and Ardour-detected ones:
    local user_transients = {}
    local ardour_transients = {}

    local user_trans_logged = false -- Flipped to true once all user_transients are logged.

    for transient in transients:iter() do

      if not user_trans_logged then

        if transient ~= temp_trans_mark then
          table.insert(user_transients, transient)
          print("User transient marker: " .. transient) ------------------------ Convert to a 'debug print'.
        else
          user_trans_logged = true -- And ignore our temp_trans_mark.
          print("USER TRANSIENT MARKERS LOG COMPLETE; temp_trans_mark reached.") ------------------------ Convert to a 'debug print'.
        end

      else -- All *true* user-created markers logged... hopefully:

        table.insert(ardour_transients, transient)
        print("Ardour-detected transient marker: " .. transient) ------------------------ Convert to a 'debug print'.

      end

    end

    region:remove_transient(temp_trans_mark) -- Now remove our temp one...
    return user_transients, ardour_transients -- And return the differentiated lists.

  end

  ----------------------------------------------------------
  -------------- Step 1: Manifest Main Popup ---------------
  ----------------------------------------------------------

  ::show_main_dialog:: -- For returning from viewing "Workflow Recommendations, Etc.".

  local main_popup = LuaDialog.Dialog(
    "Rhythm Rabbit (v1.0 Pre)",
    {
    { type = "heading", title = "What editing option would you like to achieve?" },
    { type = "dropdown",
      key = "editing_option",
      title = "Options",
      values = { -- Some might need additional spaces, FYI: ------------------
      ["Option 1: Mark Transients"] = "mark_trans", -- Mark, then manual checking & editing of markers, almost certainly.
      ["Option 2: Align Globally"] = "align_globally", -- 'Global alignment-to-tempo-map' action.
      -- Should then inform user about the max and minimum, and perhaps average(?) deviation after 'global' alignment.
      -- Would be useful for the next step, maybe.(?)
      ["Option 3: Split Into Regions"] = "split_into_regions", -- 
      ["Option 4: Align Transients"] = "align_trans", -- 
      ["Option 5: Overlap and Crossfade"] = "overlap_and_cross", -- This should also *'amend'/alter* existing overlaps? Hmm...
      ["Option 6: Clear All Transient Markers"] = "clear_all",
      ["Workflow Recommendations, Etc."] = "help"
      },
      { type = "heading", title = "Descriptions:\n" },
      { type = "label", title = "• Option 1 lets you detect and mark transients onto the selected region(s)." },
      { type = "label", title = "• Option 2 will calculate how far 'off' all of the selected regions are\n" ..
      "from the tempo map's ideal, and then shift them all, collectively, to acheive the most aligned result." },
      { type = "label", title = "• Option 3 lets you split the selection at a specified amount before each transient." },
      { type = "label", title = "• Option 4 aligns the selected regions to the tempo map according to their\n" ..
      "transient markers, and by a specified 'stength' amount (0-100%)" },
      { type = "label", title = "• Option 5 creates and/or amends crossfade lengths and types between selected regions." },
    },

    }
  )

  local main_popup_result = main_popup:run()
  if not main_popup_result then return end -- Safeguard; not really necessary? -----------------

  local option = tostring(main_popup_result["editing_option"])


  -------------- Possible User-specified Variables --------------

  -- 'threshold' amount (-however it's used by Rhythm Ferret).
  -- 'sensitivity' amount (-however it's used by Rhythm Ferret).

  -- For 'global' alignment, I think nothing? -Any further adjustments should be done via *nudging*.(!)
      -- Would simply move the region (or regions(???)) and then report by how much (e.g. present some kiond of analysis).

  -- 'split_before' amount (-ms to split *before* each transient marker, to absolutely ensure no split through a transient itself(!)).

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


  -------------------------------------------------------------------
  -------------- Show "Workflow Recommendations, Etc." --------------
  -------------------------------------------------------------------

  if option == "help" then

    -- Copied from AudioClipboard, obviously...
    -- Will update later!
    local part1 =
      "                    How to use AudioClipboard:\n\n" ..
      "         Step 1: Select mono and/or stereo audio regions that you would like to copy, and then use the \"Copy Regions\" " ..
      " function.\n\n         Step 2: In the project snapshot you would like to paste into, select an audio track and use the " ..
      "\"Pre-Paste Files\" function.  This step ensures that all of the necessary audio source files are embedded or imported " ..
      "into the current session as required. (-TIP: Always use \"View File List\" before pre-pasting to ensure proper file usage, " ..
      "and consider using the \"Manually Select Files to Use\" feature to redirect pasted regions to different/better sources!)\n\n" ..
      "         Step 3: Select the audio track you wish to paste onto and use the \"Paste Regions\" function.  --> Click OK and watch " ..
      "your regions appear! ~Done!\n\n\n" ..
      "                              ⚠ WARNING:\n\n" ..
      "         Due to the way in which sources and regions are handled via this script, if \"Move relevant automation when " ..
      "audio regions are moved\" (-under Preferences > Editor) is turned ON during a use of Pre-Paste or Paste into an area with " ..
      "ANY automation on the track (e.g. fader, pan, plugin, etc.), repeated sliding and ultimately destruction of original automation " ..
      "curves will occur. Therefore, if you MUST leave that setting on but want to avoid this destruction, then simply paste your " ..
      "regions onto an empty, throwaway track, and then just move them on from there."
  
    LuaDialog.Message("Instructions (1 of 2)", part1, LuaDialog.MessageType.Info, LuaDialog.ButtonType.Close):run()
  
    local part2 =
      "                             How This Script Works:\n\n" ..
      "         In short, AudioClipboard works by externally logging all relevant and available data for the copied regions into " ..
      "a file called \"AudioClipboard.tsv\" in a temporary folder offered by your computer.  Then, during Pre-Paste, it scans for " ..
      "already-present, usable sources, creates a local Region ID Cache (-another, more permanent .tsv file), and ultimately imports" ..
      "/embeds the remaining sources needed for successful pasting.  And finally, during Pasting, it then clones new audio regions " ..
      "into existence via IDs provided by the local cache, and utilizes the data in AudioClipboard.tsv to apply all of the saved, " ..
      "original traits to the clones to recreate the copied regions accordingly.\n\n" ..
      "                                    Other Notes:\n\n" ..
      "         Please be aware that currently AudioClipboard does NOT copy/paste original region transient markers, region cue markers, " ..
      "or ANY 'RegionFX'/'Region Effects' used, the latter being a completely new feature to Ardour 9.  Hopefully in the future I will " ..
      "address this!\n\n" ..
      "         This script can be used in conjunction with Ardour's built-in track-template-creator (-right-click on an audio mixer " ..
      "strip's name, then use \"Save As Template...\") to achieve full track and region duplication from one session/snapshot into another.\n\n" ..
      "         Also, if you experience any bugs with this script, please submit an \"Issue\" on the GitHub page for AudioClipboard, and/or " ..
      "post about it on the Ardour forum and link @GhostsonAcid in your comment, and I will try to address it. ~Thank you and enjoy!"

    LuaDialog.Message("Etc. (2 of 2)", part2, LuaDialog.MessageType.Info, LuaDialog.ButtonType.Close):run()
    goto show_main_dialog

  end

  ----------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- MARK TRANSIENTS LOGIC ----------------------------------------------------------
  ----------------------------------------------------------------------------------------------------------------------------------------

  if option == "mark_trans" then

    ---------------------- Need to wrap in a rev command!

    -- Ideally, all of this would instead include the logic and settings that the "Rhythm Ferret" uses.(!)
    -- However, for simplicity and lack of needing to submit a PR for TransientDetector bindings,
    -- this basic logic will do (as inspired by Robin's "_region_transients.lua" snippet):
    local sel = Editor:get_selection ()

    local erasure_choice = "irrelevant" -- Soon mutated to something other than "irrelevant" *if* at least one transient marker is seen.

    -- Establish a length of time where if a detected trans. marker is this close to an existing one, we won't create one there.
    -- Will potentially mutate soon, and convert to samples later:
    local ignore_thresh_ms = 50 -- Default.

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
          { type = "number", key = "ignore_thresh_ms", title = "Threshold in ms",  min = 0, max = 5000, step = 1, digits = 0, default = 50 }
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
            { type = "number", key = "ignore_thresh_ms", title = "Threshold in ms",  min = 0, max = 5000, step = 1, digits = 0, default = 50 }
          }
        )

        local thresh_dialog_result = thresh_dialog:run()
        if not thresh_dialog_result then return end

        ignore_thresh_ms = erasure_result["ignore_thresh_ms"]

      end

    end

    print("Final ms for ignore_thresh_ms: " .. ignore_thresh_ms)

    local trans_mark_added_counter = 0 -- For keeping track of added markers.
    local trans_mark_not_added_counter = 0 -- For keeping track of non-added markers (due to 'positional conflict').
    local region_counter = 0 -- Counter for number of selected regions processed.

    -- Now convert the desired ignore_thresh_ms to samples:
    local sample_rate = Session:nominal_sample_rate()
    local ignore_thresh_samp = sample_rate * (ignore_thresh_ms / 1000) -- Convert to samples given the current project's SR.

    if erasure_choice == "add_to" or erasure_choice == "preserve" then

      for region in sel.regions:regionlist ():iter () do

        if region:has_transients() and erasure_choice == "preserve" then
          -- Do nothing (except count it below); -the user wants it entirely preserved!
        else

          local user_transients, ardour_transients = differentiate_transients(region) -- Differentiates the transients (user (i.e. marks) vs detected ones) on this region.

          -- Subsequent loop to add *new* markers, and ONLY ones not 'too' close to any other ones logged:
          for _, proposed_transient in ipairs(ardour_transients) do

            -- These define the 'safe space' around the current, proposed/detected transient location:
            local prop_trans_space_before = proposed_transient - ignore_thresh_samp
            local prop_trans_space_after = proposed_transient + ignore_thresh_samp

            local safe = false

            for _, exist_trans in ipairs(user_transients) do

              if   proposed_transient ~= exist_trans then -- Skip ALL identicals...

                if proposed_transient < exist_trans then

                  if prop_trans_space_after <= exist_trans then
                    safe = true
                  else
                    safe = false
                    --print("Safe = false 1") ------------------------ Convert to a 'debug print'.
                    break -- Breaks out of the loop once a 'too-close' existing marker has been spotted.
                  end

                elseif proposed_transient > exist_trans then

                  if prop_trans_space_before >= exist_trans then
                    safe = true
                  else
                    safe = false
                    --print("Safe = false 2") ------------------------ Convert to a 'debug print'.
                    break -- Breaks out of the loop once a 'too-close' existing marker has been spotted.
                  end

                end

              else
                safe =false
                --print("Safe = false 3") ------------------------ Convert to a 'debug print'.
                break -- Breaks out of the loop if SOMEHOW they're exactly equal (-very unlikely, but possible o___o).
              end
              
            end

            print("FINAL SAFE IS?: " .. tostring(safe))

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

        region_counter = region_counter + 1 -- Count the region.

      end

    elseif erasure_choice == "erase" or erasure_choice == "irrelevant" then -- Treat these as the same, because the outcome should be the same...

      local prev_trans_mark = 0 -- Used to compare a previous, successfully-created (i.e. "safe") transient marker to the current one in the loop...

      for region in sel.regions:regionlist ():iter () do

        region:clear_transients() -- Doing this to *all* regions, even if some don't have them; should be harmless.

        local transients = region:transients() -- List of *detected* transient positions (in samplepos_t).

        for proposed_transient in transients:iter() do

          local safe = false
          local prev_trans_mark_space_after = prev_trans_mark + ignore_thresh_samp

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

        region_counter = region_counter + 1 -- Increase the region counter, once per region.

      end

    end

    -- Introduce conditional popups, as always... -__________________-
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
          region_counter,
          trans_mark_not_added_counter
        ),
        LuaDialog.MessageType.Info,
        LuaDialog.ButtonType.Close
      ):run()

    elseif trans_mark_added_counter == 0 and erasure_choice == "preserve" then

      if region_counter > 1 then 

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

  ---------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- ALIGN GLOBALLY LOGIC ----------------------------------------------------------
  ---------------------------------------------------------------------------------------------------------------------------------------

  if option == "align_globally" then

    local sel = Editor:get_selection()
    local trans_exist = false

    for region in sel.regions:regionlist ():iter () do
      if region:has_transients() then
        trans_exist = true -- Only need one!
        break -- Break out of the loop.
      end
    end

    if trans_exist then

      local user_transients = {} -- A table for storing *current, existing transient markers* for the entire selection.

      -- Initial loop to find and log *current* transient markers across the whole section:
      for region in sel.regions:regionlist ():iter () do

        --region:maybe_invalidate_transients()

        local transients = region:transients() -- List of detected transient positions (in samplepos_t).
        local current_trans_mark = 0

        for transient in transients:iter() do

          -- Again, user-defined transients *come first* here, thus:
          if transient >= current_trans_mark then
            table.insert(user_transients, transient)
            current_trans_mark = transient -- Update this for the next iteration...
          else
            break -- Breaks from further checking.
          end

        end

      end

      for i, transient in ipairs(user_transients) do ------------------------ Informative...
        print(i, transient)
      end

    else -- No transient markers were detected for the selected regions...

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

  end

  -------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- SPLIT INTO REGIONS LOGIC ----------------------------------------------------------
  -------------------------------------------------------------------------------------------------------------------------------------------

  if option == "split_into_regions" then
  end

  -----------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- ALIGN TRANSIENTS LOGIC ----------------------------------------------------------
  -----------------------------------------------------------------------------------------------------------------------------------------

  if option == "align_trans" then
  end

  ----------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- OVERLAP AND CROSSFADE LOGIC ----------------------------------------------------------
  ----------------------------------------------------------------------------------------------------------------------------------------------
  
  if option == "overlap_and_cross" then
  end

  ----------------------------------------------------------------------------------------------------------------------------------------------------
  ------------------------------------------------------- CLEAR ALL TRANSIENT MARKERS LOGIC ----------------------------------------------------------
  ----------------------------------------------------------------------------------------------------------------------------------------------------

  if option == "clear_all" then

    local sel = Editor:get_selection ()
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

end end
