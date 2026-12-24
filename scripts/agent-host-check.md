# Run the Argent host trial

Run G7 on the Developer ID release bundle in Claude Desktop, Claude Code, and Codex. Use generated fixtures or cleared fixture rolls. Reset the fixture to the specified starting state before each task. Use a local model stand-in when testing host delivery without a hosted model. Record which model or stand-in received each result.

## Create one record per host

Use `claude-desktop`, `claude-code`, or `codex` for `HOST`. The commands use stage 3, the shipped one, by default. For a bundle of an earlier stage, set `ARGENT_AGENT_STAGE` or pass `--stage 1` or `--stage 2` to the template, scorecard, and gate.

```sh
mkdir -p "$EVIDENCE"
scripts/agent-scorecard.py host-template --host "$HOST" > "$EVIDENCE/host-$HOST.json"
```

Set up the bridge using the instructions in **Settings › Agents**. Record the steps and the exact host and Argent versions. Save the initial MCP probe, any fallback, and the selected revision in a redacted transcript. Put the selected revision in `revision`.

Set `ARGENT_BINARY` to the candidate bundle's `Contents/MacOS/Argent` path. Read the embedded build UUID and put it in `argent_build` in each record.

```sh
offset=$(xcrun otool -l "$ARGENT_BINARY" | awk '
  $1 == "sectname" { found = $2 == "__argent_stamp" }
  found && $1 == "offset" { offset = $2; found = 0 }
  END { if (offset == "") exit 1; print offset }
')
ARGENT_BUILD_STAMP=$(dd if="$ARGENT_BINARY" bs=1 skip="$offset" count=36 2>/dev/null)
```

| Case | What to record |
| --- | --- |
| `settings-setup` | The steps taken using the Settings row, the successful connection, and the transcript of negotiation. |
| `list-cost` | `tools_json_bytes` for the compact UTF-8 `tools` array from `tools/list` and `host_tools_json_bytes` for the advertised Argent definitions as delivered to the model. Record any token count the host reports and whether it forwards `instructions` in the evidence. |
| `picture-limit` | Try several sizes, starting with a 1024 px long side. Record sizes tried, accepted, resized, or dropped. For the largest usable result, enter the total encoded MCP `reply_bytes`, decoded `model_image_bytes`, and the delivered `width_px` and `height_px`. Record whether the provider accepts the delivered result when the trial uses one. |
| `text-limit` | Increase synthetic result text until the host clips it, writes it to a file, or refuses it. Use ASCII test text with start and end markers to check completeness. Enter the largest whole text at `reply_text_bytes` and `model_text_bytes`. Count the text copy and the serialized structured copy if the model receives both. Record the first size that failed and how it failed. |
| `model-delivery` | Inspect the model request for a picture-free result and a picture result at the negotiated revision. For the picture-free result, record `text_source` as `text`, `structuredContent`, `both`, or `none`. For the picture result, record `picture_received` and `picture_text_source` (`text` or `none`). Use the unmodified reply from the signed release bridge and enter `release-bridge` in `picture_reply_source`. Set `picture_structured_content` to `true` if the MCP reply contains that key, or `false` if it omits the key. Keep both wire replies and model requests as evidence. |
| `random-word` | Draw a new random word on a synthetic picture. Send it as an image result and ask the model to read it. Put the word in `word` and the model's transcription in `answer`. Keep the word out of the prompt, labels, and text results. For a stand-in, read the pixels delivered by the host and record the transcription and delivered image dimensions. |
| `edit-and-command-z` | Take a reference from `status`, edit the open frame, and record the changed value. Press Command-Z in Argent and read the restored value. |
| `cancel` | Cancel a held call and record the cancellation and the outcome of a subsequent call on that connection. |
| `timeout-retry` | Delay one tool reply past the host's configured `timeout_ms`. Enter `delay_ms` and count the `tool_calls` for that request. Leave the host alone after it times out so any repeat comes from the host. Enter `repeated` as `true` or `false` and link the trace with request times and IDs. |
| `update-reconnect` | Replace the trial bundle with a newer build under an open host connection. Record the reconnect message, whether the host reconnects automatically, and the first working call after reconnect. Include what happened to any call in flight. |

For stage 2, repeat stage 1 and add `roll-comparison`, `preset`, and `flags-and-undo`. Record the comparison and its frame references, the preset and parts applied, and the flags before the call, after it, and after `undo`.

For stage 3, repeat the earlier cases and add `mask` and `approve-develop-on-develop-page`. Verify the mask's coverage. With the **Develop** page open, approve a develop on a cleared roll. Record the question, the selected frames, the job outcome, and the local receipts.

Set each case's `status` to `pass`, `fail`, `timeout`, or `skipped` and fill in `evidence` with observations or a log reference. Put the tester's name in `signed_by` after review. Run G7 for that host, or omit `--host` to check all three records together.

```sh
scripts/agent-gates.zsh g7 "$EVIDENCE" --host "$HOST"
scripts/agent-gates.zsh g7 "$EVIDENCE" --argent-build "$ARGENT_BUILD_STAMP"
```

The combined check requires all three records to identify the same Argent build. `--argent-build` also checks the records against the release candidate's build stamp.

## Check what reaches the model

Use separate synthetic markers in the two copies of a picture-free probe to identify which copy the host forwards. In actual Argent results, the two copies contain the same data. A result with a picture carries the JSON in a text block. For that case, look for the image and its JSON in the request sent to the model. A host log showing that it received the MCP reply is a separate observation.

These loopback runs on 2026-12-01 are the first G7 delivery observations. The controls show what the hosts forwarded when the fixture varied the reply shape. Use the signed release bridge's own picture reply to pass the gate.

| Host version | MCP revision | Synthetic reply | What reached the model | Picture received | Evidence log |
| --- | --- | --- | --- | --- | --- |
| Claude Code 2.1.333 | `2026-07-28` | JPEG and both JSON copies | Image and a JSON text block | Yes | `glyph-claude.log` |
| Codex 0.172.0 | `2025-06-18` | JPEG and both JSON copies | Wall-time string | No | `codex-jpg-structured-field.log` |
| Codex 0.172.0 | `2025-06-18` | JPEG and JSON text | Image and the text block | Yes | `codex-jpg-no-structured.log` |
| Codex 0.172.0 | `2025-06-18` | PNG image only | Image | Yes | `codex-png-image-only.log` |
| Codex 0.172.0 | `2025-06-18` | Text block and structured object | Structured JSON as text after the wall-time prefix | No image sent | `codex-text-structured.log` |
| Codex 0.172.0 | `2025-06-18` | Text block only | Text block and a separate wall-time item | No image sent | `codex-text-only.log` |
| Claude Code 2.1.333 | `2026-07-28` | Text block and structured object | Structured JSON as text | No image sent | `claude-text-structured.log` |
| OpenCode 2.3.2 | `2025-11-25` | Text block and structured object | Text block | No image sent | `opencode-text-structured.log` |

These runs on 2026-12-24 used the real hosts with a scripted model and Argent's own replies at stage 3. Claude Code ran as in an ordinary session, with its tool search on. Don't measure it with `--bare` or `--tools ""`: both load every definition at the start, and `--bare` also leaves out the guide and lets the rule in the second row take the description's place. Codex ran in code mode, its default, where the model calls tools from code it writes.

| | Claude Code 2.1.357 | Codex 0.180.0 |
| --- | --- | --- |
| What the model starts with | Every tool's name and the whole guide. The model loads a tool's description and schema when it needs them. | The server's name and about the first 250 characters of the guide. The model looks up each tool's description and schema when it needs them. |
| A `oneOf` at the top of a schema | Leaves the schema and stands in words before the description | Hides the fields beside it. The model sees only what the `oneOf` holds. |
| Text without a picture | `structuredContent` | Both copies |
| Longest text passed on whole | 50,000 characters. A longer one goes to a file, with a preview of 2 KB. | 40,000 bytes. A longer one loses its middle, with a warning. |
| Pictures | The same pixel size, compressed again above about half a megabyte | Unchanged up to 1536 × 1024, the largest tried |
| Several calls in one message | Those that only read all at once, edits one after another | Those that only read all at once, edits one after another |
| A reply later than the host's time limit | Cancels the call and does not repeat it | Cancels the call and does not repeat it |
| After the bridge exits, as in an update | Starts another by itself for a later call | Answers "Transport closed" for the rest of that session. A new session works. |
| Starting another bridge, as after Not Now | `/mcp`, then Reconnect | Restart Codex, whose sessions share one bridge |

In code mode the model usually keeps a reply in a variable and prints the parts it needs, so the limit applies to what it prints. A develop of more than about 220 frames can have a `develop_status` over that limit. Printed whole, it still shows the job's state and counts, without some of the outcomes in between.

Repeat both probes when changing a host version. G7 logs the host version and revision and flags changes from the observed Codex and Claude Code text sources. A picture-free result needs to deliver its data in at least one copy. A picture result needs to deliver the picture and its JSON text.

## Run the fixture tasks

`scripts/agent-scorecard.py` lists the six stage 1 tasks. The later stages add tasks for the roll, masks, and develop. Run the same tasks through each host with a driver that starts a fresh session for every task.

```sh
scripts/agent-scorecard.py run --output "$EVIDENCE/fixture-$HOST.json" --driver "$DRIVER" "$HOST"
```

The driver receives one JSON line on stdin. `task` contains the fixture ID, prompt, and `passes_when` text. `stage` selects the tools. `trace` gives the path where the driver writes the host's MCP transcript. Use the request and reply format from `agent-gates/host-standins/trace_bridge.py`. Each line has `direction` (`request` or `reply`) and `message` (the MCP object). Send the prompt to the host, check the result against `passes_when`, and print one JSON object on stdout with `status` and a short `note` describing what you observed. Send diagnostics to stderr. A driver may report `pass`, `fail`, `timeout`, or `skipped`.

The table counts `tools/call` requests, matched replies, and image blocks. Request and reply bytes are the compact UTF-8 sizes of those MCP messages, without line separators. The JSON scorecard also records decoded image bytes and elapsed seconds. The scorer checks that picture replies carry images and JSON text and that both JSON copies of other replies match. If it finds a malformed reply, the counts include the calls and replies observed through that reply. The outcome note names the fault. Capture model-side counts in G7, where host transformations and duplicated text are visible.

Repeat task one using tool descriptions alone. Use a separate output path for the comparison. `--replace` allows deliberate replacement of an existing scorecard.

```sh
scripts/agent-scorecard.py run --task lift-midtones --without-instructions \
  --output "$EVIDENCE/fixture-$HOST-without-instructions.json" --driver "$DRIVER" "$HOST"
```

The driver must withhold the guide before the host receives it and trace what the host received. The scorecard checks that the trace contains tool descriptions and omits `instructions`.

## Record the owner's trial

Give the owner the task list and a blank scorecard for their stage. They use their own rolls and keep the images and full transcripts local.

```sh
scripts/agent-scorecard.py owner-template > "$OWNER_SCORECARD"
scripts/agent-gates.zsh g8 "$EVIDENCE" --scorecard "$OWNER_SCORECARD"
```

Use `passes_when` in the owner scorecard to grade each task. Record its outcome, note, counts, and duration. In stage 1, the owner judges the open-frame result and takes it back with Command-Z. Stage 2 adds a sequence and checks that a frame's own stock survives. In stage 3, the owner checks a mask and declines the develop in `develop-selected-frames`. Mark the task `pass` when the agent reports the declined job and the owner confirms in the note that no file was written. In the case notes, record whether the owner could stop or undo and whether consent and progress made sense where applicable.

The owner fills `signed_by` after reviewing the task and case results. G7 and G8 return a nonzero status for a missing, unsigned, skipped, timed-out, or failed required result. Each gate writes a `g7*.log` or `g8.log` under `EVIDENCE`. The logs contain the gate result without the underlying pictures or transcripts.
