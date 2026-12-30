# Hosted processing API (proposed v1)

Hosted processing is an optional, account-scoped service, off by default. It does not replace phone-only, bring-your-own-key, or existing self-hosted processing. The phone still builds prompts, applies its privacy settings, and validates and saves results. The server chooses the upstream Chat Completions HTTPS endpoint, model, credential and token caps from operator configuration; it does not fall back to another region or provider. The client never supplies any of those settings or selects server-side tools.

## Sign-in and availability

- Use the existing `POST /v1/auth/apple/nonce` and `POST /v1/auth/apple`. Add optional `inviteCode` to the existing sign-in JSON when the user supplies a code. The response is unchanged: `{token, accountId, created}`.
- Only after Apple verification and nonce acceptance may the server enroll the account and consume the code, in the same transaction as account creation (if needed) and session start. Missing code for a new identity on a closed server still returns `401 apple-signups-closed`; expired, revoked, used or unknown codes return the same `401 invite-invalid`. An existing account can sign in without a code; an unenrolled account can supply one to enroll. An already enrolled account signs in normally without spending another code, including after a lost sign-in reply (use a fresh Apple nonce).
- The operator can create a single-use code with an expiry and revoke an unused code by its operator ID. Show the secret code only at creation; never include it in logs. With hosted processing off, sign-in ignores `inviteCode` and follows the existing rules.
- New `/v1/hosted/*` routes require the existing account bearer session. For an older server or an unenrolled account, `GET /v1/hosted/usage` returns `404`; do not select hosted processing. An enrolled account receives `200` even when paused. The reply's `features` lists only implemented, enabled features (`audio`, `recap`, `ask`, `day_summary`), so an invitation or metering release does not advertise unfinished functionality. `stop_reason` is `null`, `hosted-disabled` or `spending-paused`.
- Turning hosted processing off stops new admissions and dispatches, not ordinary sign-in, capture, sync or personal processing. Already accepted jobs stay queued until possible dispatch or expiry. Their receipts, readable results and cleanup remain accessible. An in-flight send may have reached the provider; the switch is not evidence it did not.

## Recap and day summary jobs

All responses are `Cache-Control: no-store`. JSON fields use snake case on the hosted routes; timestamps ending in `_ms` are Unix milliseconds. Path IDs are phone-generated, lowercase UUIDs. Keep the ID and its immutable request locally before the first network call.

| Method and path | Request / successful response |
| --- | --- |
| `PUT /v1/hosted/jobs/{job_id}` | `{"kind":"recap","requests":[…]}`; `kind` is `recap` or `day_summary`. `202` with `{"job":{…}}` on admission; `200` with the existing job for the same request. |
| `GET /v1/hosted/jobs/{job_id}` | `200` with `{"job":{…}}`. Follow pending IDs after reopening the app; a lost `PUT` response is not a lost job. |
| `GET /v1/hosted/jobs/{job_id}/result/{part}` | `200` JSON with `choices[0].message.content` (the result string) and `choices[0].finish_reason: "stop"`. Parts are numbered from 1 in request order. |
| `POST /v1/hosted/jobs/{job_id}/ack` | Empty request; `204` for a `ready` job after the phone has saved or discarded its results. Repeating the acknowledgement is safe; to discard before `ready`, use `DELETE`. |
| `DELETE /v1/hosted/jobs/{job_id}` | Empty request; `200` with `{"job":{…}}`. Discard this attempt and prevent any further sends even if the original `PUT` is still in flight. It does not undo an upstream send that already started. |

- Use the existing current-writer requirement for queued jobs, including status, result, acknowledgement and cancellation. Receipts follow the account through a writer change. Unknown and foreign IDs both return `404 not-found` on reads. An unknown-ID `DELETE` can make a cancelled receipt only in the caller's account; a late `PUT` returns that receipt without a send.
- Example job: `{"job_id":"00000000-0000-4000-8000-000000000001","kind":"recap","state":"queued","part_count":2,"error":null,"expires_at_ms":1800000000000}`. `kind` and `expires_at_ms` can be `null` and `part_count` zero on a cancellation receipt made before submission.
- `queued` (accepted), `sending`, and `uncertain` (the original send may have happened) are not permissions to send again. `ready` means **all** result parts are available. `failed` has a stable `error` code; `acknowledged`, `expired` and `cancelled` have no retrievable payload. An unresolved send that reaches expiry stays counted and has `error: "send-unconfirmed"`. With no uncertainty, expiry uses `result-expired`. A cancelled job with a potentially sent part has `error: "send-unconfirmed"` until its outcome is known.
- The server works independently of the phone after admission. A logical recap can contain 1–64 requests, a day summary exactly one. A multipart recap uses one unit. Persist send and reply receipts per part: a crash may resume parts proven unsent, but may never send a possibly sent part again. A result read before `ready` returns `409 result-not-ready`; after acknowledgement, expiry or cancellation it returns `410 result-expired`. A failed job's result read returns `409` with the job's error.
- Retrying unchanged input uses the same ID and never purchases another generation. JSON whitespace and object key order do not affect identity. Changing the kind, a request or its position under that ID returns `409 idempotency-conflict`. An intentional new version needs a new ID and unit. Retain minimal account-scoped receipts after payload removal so old IDs cannot start new work.

### Request subset

The objects in `requests` are text-only Chat Completions requests. Both queued requests and Ask accept a `messages` array and optional positive integer `max_tokens` (a request for a lower cap, not an override). Queued messages have `system`, `user` or `assistant` roles and string `content`, with optional `response_format` on the request (`json_object` or inline `json_schema`). The server sends only one completion per request. A JSON body is limited to 16 MiB in total; token and output caps are enforced server-side. Unsupported fields, including `model`, `stream`, endpoint, upstream headers, non-text inputs and provider tool types, are rejected rather than forwarded or silently dropped.

## Ask streaming

`PUT /v1/hosted/ask/{exchange_id}/rounds/{round}` accepts one request object. `round` starts at 0; the server admits at most 12 rounds per exchange, in order, and permits a continuation only after a completed round with `finish_reason: "tool_calls"`. Round 0 reserves one Ask exchange; subsequent rounds reserve spend but not extra exchange units. An intentional new question or retry as a new exchange has a fresh ID.

On Ask requests, `tools` may declare phone functions (`type: "function"` with `function.name`, `description` and inline `parameters`); the phone replays `assistant` messages with `tool_calls` (`content` may be `null`) and supplies `tool` messages with `tool_call_id` and string `content` on the next round. Only the phone executes tools. The relay neither fetches URL inputs nor runs provider web search, code execution or other provider-hosted tools.

- `200 text/event-stream` sends `data:` frames with Chat Completions chunks (`choices[0].delta.content` or `delta.tool_calls[]` with `index` and fragments of `id` and `function.{name,arguments}`, followed by `choices[0].finish_reason`). A relay may include `reasoning_content` in assistant deltas for replay on the next round’s assistant message, not for display. `data: [DONE]` is sent only after the round receipt is recorded. Do not run tools or commit a final answer from a partial stream without that marker.
- Before headers, a refusal is an HTTP error with JSON; after headers the relay sends `data: {"error":"<code>"}` and closes without `[DONE]`. A dropped connection or EOF before the marker is not proof of no send.
- `GET /v1/hosted/ask/{exchange_id}/rounds/{round}` returns `200` with `{"state":"sending","finish_reason":null,"error":null}` when accepted, or `404 not-found` when unknown or owned by another account. States: `sending`, `uncertain`, `completed`, `failed`. On `completed`, `finish_reason` is `stop`, `tool_calls` or `length`; the latter is incomplete, not permission for a new round. The server stores the receipt, not a replayable stream. A duplicate `PUT` for an accepted round returns `409 round-already-accepted`; no second stream starts. A changed request under the same ID and round returns `409 idempotency-conflict`. If the client cannot recover a missed stream, show the interruption and leave starting a new exchange to the user.

## Usage, pauses and retention

`GET /v1/hosted/usage` returns this account's allowance, not provider pricing or other accounts' usage:

```json
{
  "features": ["audio", "recap", "ask", "day_summary"],
  "stop_reason": null,
  "audio": {"used": 0, "limit": 216000000, "reset_at_ms": 1800000000000},
  "recap": {"used": 0, "limit": 300, "reset_at_ms": 1800000000000},
  "ask": {"used": 0, "limit": 300, "reset_at_ms": 1800000000000},
  "day_summary": {"used": 0, "limit": 1, "reset_at_ms": 1799971200000}
}
```

- Defaults are 60 hours of audio in milliseconds, 300 recap generations and 300 Ask exchanges per 30-day period anchored to enrollment. Day summaries default to one admission per UTC calendar day, separate from recaps; the date being summarized does not choose the window. Defaults are configurable. The server's clock determines the period at reservation; completion or retry after reset does not move a reservation into the next period.
- `used` includes committed and reserved units. Reserve allowance and worst-case upstream cost in one transaction before sending. Settle cost against the original hold; release a logical unit only if no part or round was accepted or possibly charged. An ambiguous send keeps its reservation. One account's quota stops only that feature. The operator's combined spending ceiling covers spend and holds across all accounts; it stops new spend, with no automatic reset, and fails closed if a send cannot be priced conservatively. The operator report shows per-account counts, cost and unresolved holds, not content or identities beyond opaque account IDs.
- Audio uses the existing `/v1/processing` upload and job feed, not a new upload route. Count the whole job's retained speech from decoded server-side samples after silence removal, before starting any transcription call; do not trust client durations or charge overlapping samples twice. On quota or hosted stop, emit the existing `retry_wait` state with additive `hosted_pause: {"error":"quota-exceeded","reset_at_ms":1800000000000}` on the job event (`reset_at_ms` is `null` for untimed stops). A job too large for even a full allowance uses `audio-too-long` with no reset time. Keep the audio and job intact; no partial run to fill a quota, no automatic release due to a hosted pause, and no re-upload required. Requeue cannot bypass a pause. A retry uses the same job; an explicitly requested new transcription is new work. The pause does not mark audio as processed or trigger a silent switch to another paid service.
- Encrypt queued prompt and result payloads at rest with the account's key. Delete them on acknowledgement, cancellation, account deletion or 72 hours after job acceptance, whichever comes first. Reject expired reads even if physical cleanup is pending. This deadline does not expire recordings. Deletion also removes account-scoped receipts and usage; anonymous global spending totals and holds remain counted. No prompt, reply, tool content, invitation code or upstream credentials in logs or reports.

### Machine-readable errors

JSON errors have `{"error":"<code>"}` and optional `fields` (fixed field names only) for invalid input. Quota errors also include `feature` and `reset_at_ms`; the phone must not parse human-readable strings to decide what to do.

| HTTP | `error` | Client action |
| --- | --- | --- |
| `401` | `signed-out`, `apple-refused`, `apple-signups-closed`, `invite-invalid` | Sign in, restart Apple verification, or request a valid invite as appropriate. |
| `404` | `not-found` | Do not assume an older server supports hosted processing. On a supported route, use the same ID when retrying an unconfirmed admission. |
| `409` | `not-writer`, `idempotency-conflict`, `result-not-ready`, `round-already-accepted`, `round-limit`, `round-out-of-order` | Resolve writer/ID or poll the existing receipt; do not start an automatic replacement. |
| `410` | `result-expired` | No payload remains. Do not retry this job as a new one automatically. |
| `413` / `422` | `too-large` / `invalid` | Fix the input before attempting admission again. |
| `429` | `quota-exceeded` | Pause only the named feature until its `reset_at_ms`. |
| `503` | `hosted-disabled`, `spending-paused`, `busy` | Hold hosted work for the operator, or follow `Retry-After` on `busy` using the same ID. |
| Audio job | `quota-exceeded`, `audio-too-long`, `hosted-disabled`, `spending-paused` | Keep the recording and show why transcription is waiting. |
| Job / SSE | `provider-refused`, `provider-invalid-reply`, `send-unconfirmed` | Show a safe failure/interruption; never convert it into an automatic new send. If known before SSE starts, provider refusal or invalid reply returns HTTP `502`; an uncertain send returns `503 send-unconfirmed`. |

No deployment, subscription, shared worker queue or app changes are part of this contract.
