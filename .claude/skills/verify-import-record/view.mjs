// What a state and a step of ImportRecord.tla are in the photographer's words, for a chart or a
// counterexample. Rolls a and b read as Kyoto and Tokyo, frames f1 and f2 as frame 1 and frame 2.
const ROLL = { a: "Kyoto", b: "Tokyo" };
const FRAME = { f1: "frame 1", f2: "frame 2" };
const list = (names) => names.length < 2 ? names.join("") : names.slice(0, -1).join(", ") + " and " + names.at(-1);
const frames = (ids) => list([...ids].sort().map((f) => FRAME[f] ?? f));

// The records of roll r that count: written for the roll in the library now, under its id.
const records = (store, v, r) =>
  Object.entries(store)
    .map(([key, rec]) => ({ roll: JSON.parse(key)["2"], ...rec }))
    .filter((rec) => rec.roll === r && rec.st !== "none" && rec.era === v.era[r] && v.library.includes(r));

const says = (recs) =>
  recs.length === 0 ? "nothing"
    : list(recs.sort((x, y) => x.f.localeCompare(y.f)).map((rec) => `${FRAME[rec.f]} ${rec.st === "live" ? "is here" : "was removed"}`));

function roll(v, r) {
  const isRoll = v.library.includes(r);
  const held = v.folder[r];
  const mem = records(v.mem, v, r), disk = records(v.disk, v, r);
  if (!isRoll && held.length === 0) return null;
  let text = isRoll ? ROLL[r] : `the folder ${ROLL[r]}, not a roll,`;
  if (!v.connected.includes(r)) text += ", not connected,";
  text += held.length ? ` holds ${frames(held)}` : " is empty";
  if (isRoll) {
    text += `; the record says ${says(mem)}`;
    if (says(mem) !== says(disk)) text += ` (saved: ${says(disk)})`;
    if (v.count[r] === 99) text += "; not counted";
  }
  return text;
}

function under(v) {
  const parts = [];
  if (v.copy.phase === "copying") parts.push(`a copy of ${frames(v.copy.todo)} to ${ROLL[v.copy.roll]} is under way`);
  if (v.copy.phase === "recording") parts.push(`the copy to ${ROLL[v.copy.roll]} waits to be recorded`);
  if (v.op.kind === "remove") parts.push(`${FRAME[v.op.f]} is being removed from ${ROLL[v.op.a]}`);
  if (v.op.kind === "move") parts.push(`${FRAME[v.op.f]} is being moved from ${ROLL[v.op.a]} to ${ROLL[v.op.b]}`);
  return parts;
}

function review(v) {
  if (!v.result.open) return [];
  const kinds = { new: "new", inRoll: "already in", notConnected: "imported into", removed: "removed from" };
  const lines = Object.entries(v.result.v).sort().map(([f, verdict]) => {
    const where = list([...verdict.rolls].sort().map((r) => ROLL[r]));
    const tail = verdict.kind === "notConnected" ? ", which is not connected" : "";
    return `${FRAME[f]} ${kinds[verdict.kind]}${where ? " " + where : ""}${tail}`;
  });
  return [`the review says ${lines.join("; ")}`];
}

export const state = (v) =>
  [...["a", "b"].map((r) => roll(v, r)).filter(Boolean), ...under(v), ...review(v)].join(". ") || "No rolls yet";

const STEP = {
  Lookup: "Import reads the card and looks for its frames",
  CloseReview: "you close the review",
  StartCopy: "you press Import",
  CopyOne: "a frame is copied",
  CopyStops: "the copy ends",
  CopyRecords: "Argent records the frames it copied",
  RemoveBegins: "you choose Remove from Roll",
  RemoveFinishes: "the removal is finished",
  MoveBegins: "you choose Move to Roll",
  MoveFinishes: "the move is finished",
  RemoveFromRolls: "you choose Remove from Rolls",
  AddRoll: "you add the folder as a roll",
  Recount: "Argent counts the roll again",
  Unplug: "a drive is unplugged",
  Replug: "a drive is plugged in",
  Save: "the record is saved",
  Crash: "Argent stops without warning",
  OutsideTakes: "a raw is taken out in Finder",
  OutsidePuts: "a raw is put in the folder in Finder",
};

export function step(action, from, to) {
  if (action === "RemoveFiles") return to.op.phase === "moved" ? "the raw goes to the Trash" : "the Trash refuses the raw";
  if (action === "MoveFiles") return to.op.phase === "moved" ? "the raw arrives" : "the raw stays where it was";
  return STEP[action] ?? action;
}

export const title = "The import record and the rolls' folders";
