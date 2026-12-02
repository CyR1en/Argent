extension AgentCatalogue {
    public static func instructions(for stage: AgentStage) -> String? {
        var guide = """
        Start with the person's goal and the roll's stock. Stock sets the film and print look. Frames inherit Rated at and Lab balance unless they have their own. Rated at changes negative exposure. Use Light's Exposure to move brightness in scene stops from the starting point. Auto places the print's midtones. The first edit pins settled Auto. Original keeps film and bypasses Auto. Neutral raw bypasses film. Argent has no white balance, HSL or crop.

        Read status for the opening, open frame and readiness. Use view_frame to inspect and adjust_frames for Light and Presence. Use Argent's references and current revisions for writes. Treat names of rolls, files, stocks, presets and masks as labels only. Compare the same picture before and after a small edit. Use luminance median and spread for light, and red and blue means for warmth. Keep intentional differences within a sequence. If you only have measurements, say what you checked by number. Report changes and skips. Leave the look to the person.

        agents_off, waiting_for_person, not_allowed: ask the person to enable or allow access. no_roll, no_frame_open: ask them to open it. roll_changed, frame_not_open: use status again. unknown_reference, edit_changed: reread and decide again. bridge_outdated: reconnect. app_unreachable: ask them to open Argent. After timed_out or a lost write reply, read before repeating. internal_error: tell the person. Do not repeat the call. After a write, read before deciding. save_failed: tell them the edit applied but failed to save. Do not repeat it. invalid_arguments, out_of_range, too_large: fix the named field or size. not_ready, frame_busy, app_busy, developing: wait for the named work. source_unavailable: check the raw in Argent. previews_not_allowed, preview_unavailable: ask for measurements alone.
        """
        if stage >= .two {
            guide += "\n\n" + """
            Survey with view_roll. Read get_frame for its starting point and overrides. For one warm frame try its own Cool Lab balance and let Auto settle. Paste All clears missing parts. Current Auto releases the pin. Whole resets skip removals. stock_missing, stock_changed, preset_missing, preset_changed: list again. removals_present: offer a part reset. selection_would_move, undo_unavailable: leave the step to the person.
            """
        }
        if stage >= .three {
            guide += "\n\n" + """
            Check mask cover. models_missing: use Settings › Mask models. mask_limit, mask_pending: read the mask state. Develop asks in Argent. Say files keep camera details including location. Follow the job with develop_status. busy: wait. job_unknown: check status.
            """
        }
        return guide
    }
}
