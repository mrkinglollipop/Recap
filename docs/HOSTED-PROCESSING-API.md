# Hosted processing API (proposed v1)

Hosted processing is an optional, account-scoped service, off by default. It does not replace phone-only, bring-your-own-key, or existing self-hosted processing. The phone still builds prompts, applies its privacy settings, and validates and saves results. The server chooses the upstream Chat Completions HTTPS endpoint, model, credential, reasoning effort and token caps from operator configuration; when the operator configures an ordered allowed host list, requests are pinned to that list and it never falls back outside it. The client never supplies any of those settings or selects server-side tools.

## Sign-in and availability

- Use the existing `POST /v1/auth/apple/nonce` and `POST /v1/auth/apple`. Add optional `inviteCode` to the existing sign-in JSON when the user supplies a code. The response is unchanged: `{token, accountId, created}`.
- Only after Apple verification and nonce acceptance may the server enroll the account and consume the code, in the same transaction as account creation (if needed) and session start. Missing code for a new identity on a closed server still returns `401 apple-signups-closed`; expired, revoked, used or unknown codes return the same `401 invite-invalid`. An existing account can sign in without a code; an unenrolled account can supply one to enroll. An already enrolled account signs in normally without spending another code, including after a lost sign-in reply (use a fresh Apple nonce).
- The operator creates a single-use code with `recap-server hosted-invite-create --expires-in-hours 168` and revokes an unused code with `recap-server hosted-invite-revoke <id>`. Set `RECAP_HOSTED=on` to permit redemption. Show the secret code only at creation; never include it in logs. With hosted processing off, sign-in ignores `inviteCode` and follows the existing rules.
- New `/v1/hosted/*` routes require the existing account bearer session, except for hosted deletion status below. For an older server or an unenrolled account, `GET /v1/hosted/usage` returns `404`; do not select hosted processing. An enrolled account receives `200` even when paused. `request_limits` may be empty until relay routes are available. The reply's `features` lists only implemented, enabled features (`audio`, `recap`, `ask`, `summary`), so an invitation or metering release does not advertise unfinished functionality. `stop_reason` is `null`, `hosted-disabled` or `spending-paused`. An empty `features` list is not permission to send.
- Turning hosted processing off stops new admissions and dispatches, not ordinary sign-in, capture, sync or personal processing. Already accepted jobs stay queued until possible dispatch or expiry. Their receipts, readable results and cleanup remain accessible. An in-flight send may have reached the provider; the switch is not evidence it did not.

## Recap and background jobs

All responses are `Cache-Control: no-store`. JSON fields use snake case on the hosted routes; timestamps ending in `_ms` are Unix milliseconds. Path IDs are phone-generated, lowercase UUIDs. Keep the ID and its immutable request locally before the first network call.

| Method and path | Request / successful response |
| --- | --- |
| `PUT /v1/hosted/jobs/{job_id}` | `{"kind":"recap","requests":[…]}`; `kind` is `recap` or `summary`. Add `replaces_expired_job_id` only for the automatic replacement described below. `202` with `{"job":{…}}` on admission; `200` with the existing job for a byte-identical repeat. |
| `GET /v1/hosted/jobs/{job_id}` | `200` with `{"job":{…}}`. Follow pending IDs after reopening the app; a lost `PUT` response is not a lost job. |
| `GET /v1/hosted/jobs/{job_id}/result/{part}` | `200` JSON with `choices[0].message.content` (the result string) and `choices[0].finish_reason: "stop"`. Parts are numbered from 1 in request order. |
| `POST /v1/hosted/jobs/{job_id}/ack` | `{"outcome":"applied"}` after validating and durably saving a usable result, or `{"outcome":"discarded"}` if unusable or no longer needed. A `ready` job returns `204`; repeating the same acknowledgement is safe. To discard before `ready`, use `DELETE`. |
| `DELETE /v1/hosted/jobs/{job_id}` | Empty request; `200` with `{"job":{…}}`. Discard this attempt and prevent any further sends even if the original `PUT` is still in flight. It does not undo an upstream send that already started. |

- Use the existing current-writer requirement for queued jobs, including status, result, acknowledgement and cancellation. After a lost sign-in reply or reinstall, check `GET /v1/me`: signing in again does not transfer writer rights. If the user chooses to make this phone the writer, use the existing fresh-proof flow and `POST /v1/me/writer`; never transfer silently. Receipts follow the account through a writer change. Unknown and foreign job IDs both return `404 {"error":"hosted-job-not-found"}` on reads. An unknown-ID `DELETE` can make a cancelled receipt only in the caller's account; a late `PUT` returns that receipt without a send.
- Example job: `{"job_id":"00000000-0000-4000-8000-000000000001","kind":"recap","state":"queued","part_count":2,"error":null,"expires_at_ms":1800000000000}`. `kind` and `expires_at_ms` can be `null` and `part_count` zero on a cancellation receipt made before submission.
- `queued` (accepted), `sending`, and `uncertain` (the original send may have happened) are not permissions to send again. `ready` means **all** result parts are available; its `expires_at_ms` is seven days after it became ready. `failed` has a stable `error` code; `acknowledged`, `expired` and `cancelled` have no retrievable payload. Expiry of a previously `ready` result uses `result-expired`; expiry of unsent input uses `request-expired`. An unresolved send that ends without a result uses `send-unconfirmed` and retains its spending hold, not the user's quota unit.
- The server works independently of the phone after admission. A logical recap can contain 1–64 requests; a `summary` job has one. A multipart recap uses one unit. Persist send and reply receipts per part: a crash may resume parts proven unsent, but may never send a possibly sent part again. A result read before `ready` returns `409 result-not-ready`; after acknowledgement, expiry or cancellation it returns `410 result-expired`. A failed job's result read returns `409` with the job's error. A reply cut off by `length` fails with `output-truncated`, refunds the unit, and keeps its known cost; do not retry it automatically. If a streamed `recap` or `summary` reply runs into a long whitespace-only tail, the relay stops reading early: already-complete JSON is kept as the result (with unknown cost left as an unresolved spending hold); otherwise the job fails with `output-runaway`, refunds the unit, and keeps any known cost or unresolved hold. `output-runaway` is the one failed job error the phone may retry once automatically with a fresh job ID (not a replacement of an expired unread result).
- After an unconfirmed admission, look up the original ID. Only a `404` with this API's JSON `error: "hosted-job-not-found"` permits the phone to retry the byte-identical submission under the **same ID**, for up to seven days after its first attempt. A proxy or generic `404`, an ambiguous send or a lost reply never justifies a new ID.
- Admission binds an ID to the digest of its exact request bytes. The same ID and bytes return its existing receipt, including under concurrent submissions; different bytes return `409 idempotency-conflict`. Keep the ID, digest and minimal receipt until hosted erasure, beyond the phone's retry window. Purging a result never makes the job unknown: job lookup still returns its receipt, and the result route answers `410 result-expired`.
- If a `recap` or `summary` expired unread (`expired` / `result-expired`) and the input is still current, the phone may submit one automatic replacement with a fresh ID and `replaces_expired_job_id` set to the expired job's ID. The server verifies ownership, kind and expiry, and admits at most one replacement per expired result (`409 replacement-exists` if already admitted). The original unit is refunded before replacement admission, so only the usable replacement counts. Uncertain sends, acknowledged results, obsolete input and Ask are never replaced automatically.

Relay acceptance tests must cover concurrent same-ID admission, a lost admission response, different bytes under the same ID, retained expiry receipts, and one refunded replacement for each queued kind.

### Request subset

The objects in `requests` are text-only Chat Completions requests. Both queued requests and Ask accept a `messages` array and optional positive integer `max_tokens` up to `max_output_tokens`. For both queued jobs and Ask, the relay uses its full configured output cap because thinking shares it; a phone's smaller answer budget does not lower that cap. Queued messages have `system`, `user` or `assistant` roles and string `content`, with optional `response_format` on the request (`json_object` or inline `json_schema`). The server sends only one completion per request. Read `request_limits[feature]` from usage (`max_body_bytes`, `max_part_bytes`, `max_input_tokens`, `max_output_tokens`, `max_parts`) and split long recaps to fit the per-part limits before upload; the whole encoded submission must fit `max_body_bytes`. Unsupported fields, including `model`, `stream`, `reasoning_effort`, endpoint, upstream headers, non-text inputs and provider tool types, are rejected rather than forwarded or silently dropped. The phone must not silently switch to a different paid service. The relay adds its operator-configured per-kind `reasoning_effort` (high for recaps by default; low for summaries and Ask) to every upstream request; `max_tokens` covers both visible output and any thinking. For request sizing, `max_input_tokens` uses the app's split estimate of 256 + 16 per message + ceil((UTF-8 content bytes + encoded `response_format` bytes) / 3) tokens, and `max_part_bytes` is the encoded request size. Spending reservations use a conservative upper bound of 256 + the UTF-8 bytes of all message contents and `response_format` + 32 per message tokens, because a token is never smaller than a byte.

## What uses each allowance

| Allowance | Phone workloads |
| --- | --- |
| `recap` | Conversation extraction and recap writing, including first versions, explicit redos and automatic rewrites after inputs change. Transport batching does not add quota units. |
| `summary` | Day and week rollups and rewrites; topic summaries and Organize grouping proposals; people and pet profile learning and paragraphs; template suggestions, drafts and text rendering. These jobs never draw from `recap`. |
| `ask` | Text Ask exchanges and their phone-side tool rounds, including questions scoped to a recap, day or topic. Condense older tool results locally rather than using a separate paid compaction request. |
| `audio` | Hosted transcription and requested retranscription of captured conversation audio. On-device transcription and local transcript edits are unchanged. |
| Not offered by hosted v1 | Automatic Related Links (requires provider web search); whole-library Topic Tidy (larger than the summary cap); Ask web search, paid compaction and generated media/files; photo-assisted recap enrichment and other non-text AI; live cloud dictation; external routine webhooks; provider model advice, catalogs, key checks, balances and batch APIs. The existing local and own-key paths stay available. |

Some current own-key request shapes exceed the hosted `summary` caps: day/week rollups, profile learning and paragraphs, Organize grouping, and larger template results. The phone must bound or split those inputs and outputs before switching each workload to hosted routing. Do not silently route it through the `recap` allowance or spend from an own-key account.

Inventory sources: [queued processing](../Core/Processing/ProcessingQueue.swift), [usage ledger](../Core/Processing/ClaudeLedger.swift), [Related Links](../Core/Processing/RelatedLinks.swift), [Topic Tidy](../Core/Processing/TopicTidy.swift), [Ask](../Core/Ask/AskToolLoop.swift) and [cloud dictation](../Core/Transcribe/CloudDictation.swift).

## Ask streaming

`PUT /v1/hosted/ask/{exchange_id}/rounds/{round}` accepts one request object. `round` starts at 0; the server admits at most 12 rounds per exchange, in order, and permits a continuation only after a completed round with `finish_reason: "tool_calls"`. Round 0 reserves one Ask exchange; subsequent rounds reserve spend but not extra exchange units. An intentional new question or retry as a new exchange has a fresh ID.

On Ask requests, `tools` may declare phone functions (`type: "function"` with `function.name`, `description` and inline `parameters`); the phone replays `assistant` messages with `tool_calls` (`content` may be `null`) and supplies `tool` messages with `tool_call_id` and string `content` on the next round. Only the phone executes tools. The relay neither fetches URL inputs nor runs provider web search, code execution or other provider-hosted tools.

- `200 text/event-stream` sends `data:` frames with Chat Completions chunks (`choices[0].delta.content` or `delta.tool_calls[]` with `index` and fragments of `id` and `function.{name,arguments}`, followed by `choices[0].finish_reason`). A relay may include `reasoning_content` in assistant deltas for replay on the next round’s assistant message, not for display. `data: [DONE]` is sent only after the round receipt is recorded. Do not run tools or commit a final answer from a partial stream without that marker.
- After saving the usable final answer, `POST /v1/hosted/ask/{exchange_id}/ack` with `{"outcome":"applied"}`; send `{"outcome":"discarded"}` for a rejected answer or an abandoned exchange. The same acknowledgement is idempotent (`204`); changing it returns `409 idempotency-conflict`. An unacknowledged exchange is released seven days after admission. The server also releases exchanges that definitively end without a usable result. Tool rounds do not acknowledge the exchange.
- Before headers, a refusal is an HTTP error with JSON; after headers the relay sends `data: {"error":"<code>"}` and closes without `[DONE]`. A dropped connection or EOF before the marker is not proof of no send.
- `GET /v1/hosted/ask/{exchange_id}/rounds/{round}` returns `200` with `{"state":"sending","finish_reason":null,"error":null}` when accepted, or `404 not-found` when unknown or owned by another account. States: `sending`, `uncertain`, `completed`, `failed`. On `completed`, `finish_reason` is `stop`, `tool_calls` or `length`; the latter is incomplete, not permission for a new round. The server stores the receipt, not a replayable stream. A duplicate `PUT` for an accepted round returns `409 round-already-accepted`; no second stream starts. A changed request under the same ID and round returns `409 idempotency-conflict`. If the client cannot recover a missed stream, show the interruption and leave starting a new exchange to the user.

## Usage, pauses and retention

`GET /v1/hosted/usage` returns this account's allowance, not provider pricing or other accounts' usage:

```json
{
  "features": ["audio", "recap", "ask", "summary"],
  "stop_reason": null,
  "request_limits": {
    "recap": {"max_body_bytes": 1000000, "max_part_bytes": 524288, "max_input_tokens": 131072, "max_output_tokens": 131072, "max_parts": 64},
    "ask": {"max_body_bytes": 1000000, "max_part_bytes": 524288, "max_input_tokens": 131072, "max_output_tokens": 32768, "max_parts": 1},
    "summary": {"max_body_bytes": 1000000, "max_part_bytes": 65536, "max_input_tokens": 16384, "max_output_tokens": 16384, "max_parts": 1}
  },
  "audio": {"used": 0, "reserved": 0, "limit": 216000000, "reset_at_ms": 1800000000000},
  "recap": {"used": 0, "reserved": 0, "limit": 300, "reset_at_ms": 1800000000000},
  "ask": {"used": 0, "reserved": 0, "limit": 300, "reset_at_ms": 1800000000000},
  "summary": {"used": 0, "reserved": 0, "limit": 400, "reset_at_ms": null}
}
```

- Defaults are 60 hours of audio in milliseconds, 300 recap generations and 300 Ask exchanges per 30-day period anchored to enrollment. Background `summary` jobs share a separate default of 400 in a rolling 24 hours, with smaller per-request caps (shown above). `reset_at_ms` for this bucket is when the oldest counted unit rolls off, or `null` when empty; there is no midnight cutoff. Defaults are configurable. The example request caps include the default 1,000,000-byte submission/body limit; read `request_limits` from usage for the server's actual values. The server's clock assigns a reservation to its original window; completion or retry does not move it.
- `used` counts received units; `reserved` counts work not yet settled. Admission checks `used + reserved`. Reserve allowance and worst-case upstream cost in one transaction before sending. For recap, summary and Ask, keep the unit only for a usable result acknowledged by the phone; refund the unit if refused, invalid, discarded, expired unread or terminally unconfirmed. Refunds never erase upstream cost or release an unresolved spending hold. One account’s quota stops only that feature. The combined spending ceiling (`RECAP_HOSTED_BUDGET_MICROUSD`, default zero) covers spend and holds across all accounts, with no automatic reset. Refuse a new admission if it cannot be priced conservatively or its hold would breach the ceiling. Run `recap-server hosted-usage-report` for per-account counts, cost and unresolved holds, not content or identities beyond opaque account IDs.
- The hosted app uses its issuing origin and membership bearer for `/v1/processing`. It requires `hosted_audio_scope: true` in the existing capabilities reply before sending audio or forgets, then sends `X-Recap-Processing-Scope: hosted` on processing requests. Marked requests use only hosted data and unmarked requests use only ordinary data, even for the same signed-in account. This includes uploads, settings, the job feed and its cursor, results, voiceprint routes and forgets. A partial forget also discards overlapping staged hosted chunks from an interrupted upload, without deleting non-forgotten audio from a completed copy.
- Audio uses the existing `/v1/processing` upload and job feed, not a new upload route. Count the whole job's retained speech from decoded server-side samples after silence removal, before starting any transcription call; do not trust client durations or charge overlapping samples twice. Hosted audio never reaches third-party cloud ASR, even when the shared worker has cloud transcription enabled: it uses the configured first-party Mac mini relay and local server transcription only. Local server speech has no upstream cost, so cloud-audio pricing (RECAP_HOSTED_AUDIO_MICROUSD_PER_HOUR) is not required; the hosted-disabled and spending-paused stops still pause the job. On quota or hosted stop, emit the existing `retry_wait` state with additive `hosted_pause: {"error":"quota-exceeded","reset_at_ms":1800000000000}` on the job event (`reset_at_ms` is `null` for untimed stops). A job too large for even a full allowance uses `audio-too-long` with no reset time. Keep the audio and job intact; no partial run to fill a quota, no automatic release due to a hosted pause, and no re-upload required. Requeue cannot bypass a pause. A retry uses the same job; an explicitly requested new transcription is new work. The pause does not mark audio as processed or trigger a silent switch to another paid service.
- Encrypt queued prompt and result payloads at rest with the account's key. Keep reply payloads until acknowledgement, cancellation, account deletion or seven days after the result is ready, whichever comes first. Purge prompt payloads when no longer needed and never queue them more than 72 hours. Reject expired reads even if physical cleanup is pending. These deadlines do not expire recordings. Deletion also removes account-scoped receipts and usage; anonymous global spending totals and holds remain counted. No prompt, reply, tool content, invitation code or upstream credentials in logs or reports.

## Restore after a backup

Restore never revives hosted enrollments, jobs, requests, results or scoped audio. Stop the API and workers before taking
the live spending snapshot and restoring. The restored spending total is the greater of live and backed-up settled
spend, plus the ceilings on any live sends with unsettled costs. Holds for work known not to have sent are released.
If the live ledger cannot be read, hosted spending stays paused even after a restart or a budget increase.
Check `recap-server hosted-usage-report`, then run `recap-server hosted-spending-confirm <microusd>` with the verified
cumulative amount spent or possibly spent. The amount cannot be less than the restored known total; the configured
budget still applies.

## Delete hosted account and data

Leaving hosted mode only disables routing on the phone. Hosted deletion is separate: one identity may have both hosted and ordinary Recap data, and a different hostname alone does not prove isolation. Do not send hosted deletion to `/v1/me/deletion`.

| Method and path | Authentication and result |
| --- | --- |
| `PUT /v1/hosted/deletion` | Account bearer with the existing fresh account proof. Body: `{"receipt":"<43-character base64url secret>"}`. The phone generates 32 random bytes, encodes without padding, and stores the secret securely **before** submitting. First acceptance returns `202` and `{"state":"deleting","finished_at_ms":null}`. Repeating with the same receipt returns the existing status (`202` while deleting, `200` when deleted) and never starts another deletion. |
| `GET /v1/hosted/deletion` | `Authorization: Bearer <receipt>` (not the account bearer). Returns `200` and the current state, or `404 not-found` for a missing, wrong or expired receipt. A lost `PUT` response is recovered here, even if hosted access has already been revoked. |

- In the acceptance transaction, fence the enrollment: every session immediately loses hosted access and new hosted work is refused. Stop hosted-only sessions, cancel hosted jobs and queued audio, and prevent late workers or provider replies from recreating data. Do not end unrelated ordinary Recap sessions. The operation remains available with hosted processing or spending paused.
- Purge server-held hosted recordings, transcripts, derived data, voice data, queued requests and replies, hosted keys and account-linked usage, including hosted copies in object storage. Use the existing purge machinery where it has the right ownership boundary. Never delete ordinary Recap data, the phone library or its saved keys. A request that already left for a provider cannot be recalled.
- Remain in `deleting` while any hosted purge is incomplete; a restart or transient failure resumes the purge. Report `{"state":"deleted","finished_at_ms":1800000000000}` only when the purge is finished. Retain only anonymous global counts/cost totals needed for the spending ceiling and the unlinked hash and state of this status receipt for seven days after completion; no account ID remains on the receipt.
- If the first reply is lost, query with the receipt secret; for up to seven days from first submission, if the receipt is still unknown and the account session is usable, retry the original `PUT` with the same secret, never a new one. After that window, do not automatically submit a deletion again. A different receipt while deletion is pending returns `409 deletion-in-progress`. Never pass the receipt in a URL or log it. If an older server lacks the scoped operation, do not fall back to whole-account deletion.

### Machine-readable errors

JSON errors have `{"error":"<code>"}` and optional `fields` (fixed field names only) for invalid input. Quota errors also include `feature` and `reset_at_ms`; the phone must not parse human-readable strings to decide what to do.

| HTTP | `error` | Client action |
| --- | --- | --- |
| `401` | `signed-out`, `apple-refused`, `apple-signups-closed`, `invite-invalid` | Sign in, restart Apple verification, or request a valid invite as appropriate. |
| `403` | `proof-needed` | Use the existing fresh proof flow before accepting a hosted deletion. |
| `404` | `not-found`, `hosted-job-not-found` | Only the hosted-job code permits a byte-identical same-ID retry of an unconfirmed job admission. |
| `409` | `not-writer`, `idempotency-conflict`, `result-not-ready`, `round-already-accepted`, `round-limit`, `round-out-of-order`, `deletion-in-progress`, `replacement-exists` | Resolve writer/ID or poll the existing receipt; do not start an automatic replacement. |
| `410` | `result-expired` | No payload remains. Only an unread `recap` or `summary` that expired may be replaced automatically, once per expired result. |
| `413` / `422` | `too-large` / `invalid` | Fix the input before attempting admission again. |
| `429` | `quota-exceeded` | Pause only the named feature until its `reset_at_ms`. |
| `503` | `hosted-disabled`, `spending-paused`, `busy` | Hold hosted work for the operator, or follow `Retry-After` on `busy` using the same ID. |
| Audio job | `quota-exceeded`, `audio-too-long`, `hosted-disabled`, `spending-paused` | Keep the recording and show why transcription is waiting. |
| Job / SSE | `provider-refused`, `provider-invalid-reply`, `output-truncated`, `output-runaway`, `send-unconfirmed` | Show a safe failure/interruption; never convert it into an automatic new send, except `output-runaway` may be retried once automatically with a fresh job ID (its unit is refunded; any cost stays known or held). If known before SSE starts, provider refusal or invalid reply returns HTTP `502`; an uncertain send returns `503 send-unconfirmed`. |

No deployment, subscription, shared worker queue or app changes are part of this contract.
