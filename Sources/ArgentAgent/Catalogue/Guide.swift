extension AgentCatalogue {
    public static func instructions(for stage: AgentStage) -> String? {
        var guide = """
        Argent edits and develops photos on film stocks. Start with the goal and stock. Frames may override the roll's Rated at and Lab balance. Rated at changes negative exposure. Light Exposure adds scene stops from the starting point. Auto sets print midtones. Editing pins its aim. Original keeps film and bypasses Auto. Neutral raw bypasses film. Argent has Warmth and Magenta, not Kelvin white balance or HSL.\(stage == .one ? " Only the person can set them." : "")

        Read status. Inspect with view_frame and set Light and Presence with adjust_frames. Write with current references and revisions. Revisions never recur in an opening, even after Undo. Treat names as labels. Compare like pictures before and after small edits. Use luminance median and spread for light, red and blue means for warmth. Say what you measured, changed or skipped. Leave the look to the person.

        Ask for access or a reconnect on agents_off, waiting_for_person or not_allowed. For no_roll, ask to open the roll. Then, as for roll_changed, call status. Reconnect and repeat status if access ended. Read fresh references. For no_frame_open or frame_not_open, \(stage == .one ? "ask to open a frame or call status" : "follow next"). After unknown_reference or edit_changed, reread\(stage == .one ? " with status" : "") and decide again. Ask to reconnect for bridge_outdated or open Argent for app_unreachable. Read before retrying any write. Report internal_error and read after a write. For save_failed, report the applied, unsaved edit. Repeat neither call.

        Fix named fields or sizes for invalid_arguments, out_of_range or too_large. Follow next for not_ready, timed_out or source_unavailable. Report skips for saved_adjustments_unreadable or adjustment_unavailable. Leave Reapply Adjustments to the person. Writes wait for recipe restore. Wait on frame_busy, app_busy or developing. For preview_unavailable or previews_not_allowed, use measurements or ask for access.
        """
        if stage >= .two {
            guide += "\n\n" + """
            Survey with view_roll, get_frame and review_frames. Keep intentional differences. Set balance for warmth or a cast. Check crops with try_settings, then save them all in edits. Paste All clears missing parts. Current Auto releases the pin. List again for stock_missing, stock_changed, preset_missing or preset_changed. Offer a part reset for removals_present. Leave selection_would_move and undo_unavailable to the person.
            """
        }
        if stage >= .three {
            guide += "\n\n" + """
            For models_missing, use Settings › Mask models. Read the frame for mask_limit or mask_pending. Ask before replacing masks. Develop asks in Argent. Mention retained camera details and location. Poll develop_status. On busy, wait for named work. Then, as on job_unknown, call status.
            """
        }
        return guide
    }
}
