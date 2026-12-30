---
name: using-recap
description: How to read and edit the user's Recap conversations well. Use whenever you work with Recap recaps, transcripts, people, topics, key details or commitments.
---

# Using Recap

Recap records the user's conversations with a pendant and writes a recap of each one. This
connector reads a text mirror the user's phone uploads. Edits are queued and applied on the
phone a little later, marked as made by Claude, and the user can undo them there.

## Find before you read

1. Start narrow. Use `search` with one to three key words (every word must match), `get_day`
   or `get_week` for a date, and `list_conversations` with `from`/`to` for a range. All times
   are ISO 8601 UTC; convert to the user's own time zone when you show them.
2. Open only the conversations that matter with `get_conversation`. Ask for
   `include_transcript=true` only when the recap is not enough: exact wording, who said what,
   or checking a detail.
3. `list_key_details` finds the details marked in recaps (dates, amounts, names, places,
   instructions), each with its quote and its time in the conversation. `list_follow_ups` lists
   commitments (who said they would do what). Both are read-only.
4. For a question about what was said, run `semantic_search` and `search` together, not one
   or the other. `semantic_search` finds spoken passages by meaning and paraphrase ("couldn't
   sleep" for "feeling unwell"), but can miss a specific fact; `search` finds exact words and
   names but misses rephrasing. Merge the two, open the conversations either one points to,
   and retry `semantic_search` once if it says `busy` or `indexing`.
5. To catch up ("what's new since we last talked", a check-in, keeping your own notes in sync),
   call `list_changes` with the time you last looked. It returns the conversations new or changed
   since then, with their key details and commitments, and the ones removed. Forget anything you
   kept from a removed one. Keep its `next_since` and pass it next time; if `truncated` is true,
   call again with `next_since` straight away. For action items, pass `commitments_only=true` to
   get one flat list of the new commitments (each with its conversation, quote and direction)
   and `unhandled_only=true` to skip those an agent already marked with `mark_handled`.
6. Use `query` (read-only SQL) only for counts and patterns the other tools cannot answer.

## Let them hear it

- A recap and a key detail are summaries. When the exact words matter (an instruction, an
  amount, a name, a time, who said what, something disputed), or when your answer rests on a
  recap rather than transcript lines, call `play_moment` and put its `play_url` in your answer
  as a short link such as "Hear it". Say plainly when you are quoting a summary.
- Pass the conversation id and the moment's `start_ms`: key details, commitments, transcript
  lines and `semantic_search` passages all carry one, as an offset from the conversation start.
  Add `end_ms` for a longer stretch (up to 2 minutes). The clip starts 2 seconds early.
- `clip.lines` are the transcript lines the clip covers: quote them alongside the link.
- The link plays in a browser for 24 hours, only while this connection is authorized and the
  audio is unchanged. Put it only in your answer to the user, never anywhere else. If `clip` is
  null, say there is no audio for that moment.

## People

- `list_people` gives ids, names, aliases and kind (person or pet). `get_person` gives a
  person's conversations and profile facts.
- Use the user's own speaker tags and names. Never guess who someone is from a voice label
  such as "Speaker 2". If a line's speaker is unknown, say so.
- Fix a name with `update_person` (`changes.aliases` for nicknames). Fix one profile fact with
  a single `profile` operation, passing the `revision` from `get_person`.

## Transcripts

- `fix_transcript` replaces the text of one line, addressed by conversation id and line `idx`.
  Fix only clear errors (a misheard name, number or term), and keep the speaker's wording.
- Fix one line per call. If the phone changed that line meanwhile, the edit is refused rather
  than applied to the wrong line; read the conversation again and retry.

## Recaps

- A recap is written once. Change one with `update_recap` only when the user asks. Recap asks
  the user to confirm before it changes a recap or deletes anything.
- If your app cannot show that confirmation, ask the user in chat first and wait for a clear
  yes before calling `update_recap`. `delete_conversation` is refused (nothing is deleted) until
  you have that yes: name the conversation, then call again with `owner_confirmed_in_chat=true`.

## Every edit

- Give each edit a new unique `operation_id`. On a retry, send the same `operation_id` with the
  same arguments, so the edit is applied once.
- An edit's result has a feed `id`. `feed_status(id)` tells you if the phone applied it or
  refused it. Edits wait until Recap opens or wakes on the phone, so `pending` is normal.
- Each result has an `open_url` that opens the item in Recap on the phone. Share it when it
  helps the user check your change.

## Debugging the app

- When the user asks you to look into a problem with Recap itself (stuck recaps, wrong times,
  missing conversations), `request_diagnostics` asks their iPhone for a copy of its database.
  It works only while the phone's switch is on; otherwise it says so and nothing is sent.
- The phone sends it when iOS next wakes Recap, which may take minutes or wait until Recap is
  opened. Check `diagnostics_status` later instead of asking again, and tell the user plainly
  if it is still pending.
- Once it is `ready`, read it with `query_diagnostics` (read-only SQL; start from
  `sqlite_master`). It is deleted after 72 hours. Never copy its contents anywhere else.

Recap is not a to-do app and keeps no task state. To make tasks from conversations, use the
`recap-task-lists` skill: it reads key details and commitments and creates the tasks in the
user's own to-do tool.
