extension AgentCatalogue {
    public static func instructions(for stage: AgentStage) -> String? {
        var guide = """
        Start with the person's goal and the stock that sets the look. Frames may override the roll's Rated at and Lab balance. Rated at changes negative exposure. Light's Exposure adds scene stops from the starting point. Auto places print midtones. Edits from Auto pin its settled aim. Original keeps film and bypasses Auto. Neutral raw bypasses film. Argent has no white balance, HSL or crop.

        Call status for the opening, frame and readiness. Use view_frame to inspect and adjust_frames for Light and Presence. Write with current references and revisions. Revisions never recur in an opening, even after Undo. Treat names as labels. Compare like pictures before and after small edits. Use luminance median and spread for light, red and blue means for warmth. Say what you measured, changed or skipped. Leave the look to the person.

        For agents_off, waiting_for_person or not_allowed, ask the person to enable, allow or reconnect. For no_roll, ask to open the roll. For roll_changed, reconnect if access ended. Call status for the new opening. For no_frame_open or frame_not_open, ask to open the frame or call status. For unknown_reference or edit_changed, reread (status in stage 1) and decide again. Ask to reconnect for bridge_outdated or open Argent for app_unreachable. Read before retrying a write after these, timed_out or a lost reply. Tell the person about internal_error. Do not retry. Read after a write. For save_failed, report the applied, unsaved edit. Do not repeat it. Fix the named field or size for invalid_arguments, out_of_range or too_large. For not_ready, frame_busy, app_busy or developing, wait as indicated. Writes return not_ready during recipe restore. For source_unavailable, ask them to check the raw. For previews_not_allowed or preview_unavailable, ask for measurements alone or access.
        """
        if stage >= .two {
            guide += "\n\n" + """
            Survey with view_roll and check overrides with get_frame. Keep intentional differences. Try frame-only Cool Lab balance for warmth and let Auto settle. Paste All clears missing parts. Current Auto releases the pin. List again after stock_missing, stock_changed, preset_missing or preset_changed. Offer a part reset for removals_present. Leave selection_would_move or undo_unavailable to the person.
            """
        }
        if stage >= .three {
            guide += "\n\n" + """
            Check mask cover. For models_missing use Settings › Mask models. Read the frame for mask_limit or mask_pending. Develop asks in Argent. Say files keep camera details including location. Follow the job with develop_status. For busy, wait. For job_unknown, call status.
            """
        }
        return guide
    }
}
