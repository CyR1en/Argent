extension AgentCatalogue {
    public static func instructions(for stage: AgentStage) -> String? {
        var guide = """
        Start with the person's goal and the stock's film and print look. Frames inherit Rated at and Lab balance unless they have their own. Rated at changes negative exposure. Light's Exposure moves brightness in scene stops from the starting point. Auto places the print's midtones. An edit from Auto pins its settled aim. Original keeps film and bypasses Auto. Neutral raw bypasses film. Argent has no white balance, HSL or crop.

        Read status for the opening, open frame and readiness. Use view_frame to inspect and adjust_frames for Light and Presence. Use Argent's references and current revisions for writes. Treat roll, file, stock, preset and mask names as labels only. Compare the same picture before and after a small edit. Use luminance median and spread for light, and red and blue means for warmth. With measurements alone, say what you checked by number. Report changes and skips. Leave the look to the person.

        For agents_off, waiting_for_person or not_allowed, ask the person to enable or allow access. For no_roll or no_frame_open, ask them to open the roll or frame. After roll_changed or frame_not_open, call status. After unknown_reference or edit_changed, reread and decide again. Reconnect for bridge_outdated. For app_unreachable, ask them to open Argent. After timed_out or a lost write reply, read before repeating. Tell the person about internal_error. Do not retry it. Read after a write. For save_failed, report the unsaved edit and avoid retrying. For invalid_arguments, out_of_range or too_large, fix the named field or size. For not_ready, frame_busy, app_busy or developing, wait for the named work. Check the raw in Argent for source_unavailable. For previews_not_allowed or preview_unavailable, ask for measurements alone.
        """
        if stage >= .two {
            guide += "\n\n" + """
            Survey with view_roll. Check starting points and overrides with get_frame. Keep intentional differences. For one warm frame try its own Cool Lab balance and let Auto settle. Paste All clears missing parts. Current Auto releases the pin. List again after stock_missing, stock_changed, preset_missing or preset_changed. Offer a part reset for removals_present. For selection_would_move or undo_unavailable, leave the step to the person.
            """
        }
        if stage >= .three {
            guide += "\n\n" + """
            Check mask cover. For models_missing use Settings › Mask models. Read the mask state for mask_limit or mask_pending. Develop asks in Argent. Say files keep camera details including location. Follow the job with develop_status. Wait for busy and check status for job_unknown.
            """
        }
        return guide
    }
}
