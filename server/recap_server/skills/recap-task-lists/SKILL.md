---
name: recap-task-lists
description: Turn what was said in Recap conversations into tasks in the user's own to-do tool. Use when the user asks for to-dos, action items, commitments or follow-ups from their conversations.
---

# Action items from Recap conversations

Recap is the source of what was said, not a to-do app. It keeps two things you can read:

- **Key details**: dates, amounts, names, places and instructions worth finding again, each with
  its quote and its time in the conversation. Read them with `list_key_details`.
- **Commitments**: who said they would do what. Read them with `list_follow_ups`. Each has its
  `quote` (the spoken words), `start_ms` (its time in the conversation, like a transcript line)
  and `direction`: `i_owe` (the user promised or was told to do it), `owed_to_me` (someone
  promised the user) or `none`. These are null for conversations the phone has not synced since
  it began sending them; then read the conversation for the source.

Both are read-only. Recap is not a to-do app: it keeps no task list, and you never write task state
into it (no "done" notes, no status edits). The one thing you may write is the handled marker in
section 3. The owner can press Done on a commitment in Recap's Today; that reads back as `handled`
with `by` "owner", so skip it like any other handled item.

## 1. Find the candidates

- `list_key_details` with `from` and `to` for the period. Narrow with `person` (id or name) or
  `conversation_id`.
- Commitments since a time: `list_changes` with `since`, `commitments_only=true` and
  `unhandled_only=true` is one call that returns the new commitments with their conversation,
  quote and direction, leaving out those already handled.
- Commitments for a period: `list_follow_ups` bounds filter by due date, not by when something
  was said, and hide undated rows. Call it without dates (add `handled=false` to skip the handled
  ones) and keep those whose `conversation_id` is one of the period's conversations
  (`list_conversations` with `from` and `to`).
- Key details and commitments carry `handled`: null, or an object when an agent or run marked it
  (`by` "agent"), or when the owner marked a commitment Done in Recap (`by` "owner"). Skip those
  unless the user asks about them again.
- For context or exact wording, `get_conversation` with `include_transcript=true`. A key
  detail's `start_ms` is the offset into that conversation, like a transcript line's.

Not a task: ideas, maybes, wishes, hypotheticals ("we should probably someday..."), things
already done in the same conversation, and anything said in a song, a video or overheard. A
key detail that is only a fact ("Move-in is December 3.") is not a task either, unless it
carries an instruction or a deadline. When unsure, leave it out and mention it to the user as a
possible task.

## 2. Create tasks in the user's to-do tool

- Use the user's own to-do tool: Apple Reminders through Recap's `create_reminder` when it is
  available, or another to-do tool the user has connected. If there is none, give the list in
  chat and say so.
- Check that tool for an existing task first, and compare by meaning, not wording ("Send Dana
  the forms" and "Email forms to Dana" are the same task). Do not create a duplicate.
- Write each task verb first, specific and self-contained: "Send Dana the signed lease forms".
  Name the other person.
- Set a due date only when a date or time was said or clearly implied ("by Friday" means the
  Friday after that conversation's date). Use ISO 8601 with the user's time zone offset.
- Make tasks for `direction: i_owe` unless the user asks about what others owe them. For
  `owed_to_me`, offer a "waiting on" reminder only if the user wants those. Do not guess the owner
  when `direction` is null. Use the speaker's name only when the transcript tags it.
- Put the source in the task's notes: the conversation title, its local date and time, and the
  quoted line. With `create_reminder`, pass the conversation id, so the reminder links back.

## 3. Mark what you handled

After you create a task (or decide it is already covered), call `mark_handled` with the ids
(`kind` is `follow_up` for commitments, `key_detail` for key details) and a short `note` such as
where you made it. Later runs and other agents then skip it with `unhandled_only` or `handled=false`.
Marking a commitment also removes it from the Commitments section on the owner's Today (as if they
tapped Done), so mark one when you have dealt with it, not before. Marking a key detail changes
nothing in the app. Still check the to-do tool for an existing task by meaning, because a marker may be missing or
another tool may have made the task. `done=false` clears a marker you set by mistake; it does not bring the commitment back on Today.

## 4. Report

Tell the user what you created and where, each with its source (conversation, local date and
time, quoted line), and list the possible tasks you left out.

## Checking things off

Do that in the to-do tool, not in Recap. Recap can only show evidence: search later
conversations (`search`, with `from` set to the source conversation's start) for a line that
says it happened ("I sent the forms this morning", "Got the forms, thanks"), and quote it to
the user. A plan ("I'll send them tomorrow") is not proof.

## Running on a schedule

When this runs regularly, call `list_changes` with the last run's `next_since`, `commitments_only=true`
and `unhandled_only=true`, then read key details for the new conversations with `list_key_details`
(`conversation_id`, `handled=false`). Save the new `next_since` for next time, and mark what you
handled as in section 3. If `truncated` is true, call again with `next_since` straight away.
