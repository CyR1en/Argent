extension AgentCatalogue {
    public static func instructions(for stage: AgentStage) -> String? {
        var guide = """
        Start with the goal and stock. Frames may override the roll's Rated at and Lab balance. Rated at changes negative exposure. Light Exposure adds scene stops from the starting point. Auto sets print midtones. Editing pins its aim. Original keeps film and bypasses Auto. Neutral raw bypasses film. Argent has no white balance, HSL or crop.

        Read status. Inspect with view_frame and set Light and Presence with adjust_frames. Write with current references and revisions. Revisions never recur in an opening, even after Undo. Treat names as labels. Compare like pictures before and after small edits. Use luminance median and spread for light, red and blue means for warmth. Say what you measured, changed or skipped. Leave the look to the person.

        Ask for access or a reconnect on agents_off, waiting_for_person or not_allowed. For no_roll, ask to open the roll, then call status. For roll_changed, call status for the new opening. Reconnect and repeat status if access ended. If status shows no roll, ask the person to open it. Read fresh references. For no_frame_open or frame_not_open, ask to open a frame or call status. After unknown_reference or edit_changed, reread (status in stage 1) and decide again. Ask to reconnect for bridge_outdated or open Argent for app_unreachable. Read before retrying any write. Report internal_error and read after a write. For save_failed, report the applied, unsaved edit. Repeat neither call.

        Fix the named field or size for invalid_arguments, out_of_range or too_large. For not_ready or timed_out, wait as directed and reread. Writes return not_ready during recipe restore. For frame_busy, app_busy or developing, wait as directed, then retry. Ask the person to check the raw for source_unavailable. Use measurements for preview_unavailable. For previews_not_allowed, use measurements or ask for access.
        """
        if stage >= .two {
            guide += "\n\n" + """
            Survey with view_roll and get_frame. Keep intentional differences. Try frame-only Cool Lab balance for warmth. Paste All clears missing parts. Current Auto releases the pin. List again for stock_missing, stock_changed, preset_missing or preset_changed. Offer a part reset for removals_present. Leave selection_would_move and undo_unavailable to the person.
            """
        }
        if stage >= .three {
            guide += "\n\n" + """
            For models_missing, use Settings › Mask models. Read the frame for mask_limit or mask_pending. Ask before replacing masks. Develop asks in Argent. Mention retained camera details and location. Poll develop_status. On busy, wait for named work, then call status. On job_unknown, call status.
            """
        }
        return guide
    }
}
