# Leads API

Access to one tenant's leads for an automated follow-up assistant: reads, plus writes (create a
lead, edit it, add a note, change status). No delete.

**Base URL:** `https://awifckxssybwiheveqqv.supabase.co/functions/v1/leads-api` (HTTPS only)
**Auth:** `Authorization: Bearer <TOKEN>` on every request. Static, one tenant. Reads need any
valid token; writes need the token's write permission (`can_write`), else `403 forbidden`.
**Rate limit:** 120 requests per minute per token, reads and writes together → `429 {"error":"rate_limited"}`.
**Code:** `client/supabase/functions/leads-api/index.ts`, migrations `20261017100000_leads_read_api.sql`,
`20261017120000_leads_api_write.sql` and `20261019100000_leads_api_patch.sql`.

## Endpoints

### `GET /leads`

| Query | Meaning |
|---|---|
| `status` | Stage name as shown on the board (e.g. `ליד חדש`), or a kind: `open` / `won` / `lost` |
| `source` | `website`, `referral`, `social_media`, `phone`, `whatsapp`, `other` |
| `created_from` | ISO 8601, inclusive |
| `created_to` | ISO 8601, exclusive |
| `updated_since` | ISO 8601, inclusive — poll with the time of your last run |
| `page` | 1-based, default 1 |
| `page_size` | 1–100, default 50 |

Sorted by `updated_at` descending. Response:
```json
{ "data": [ <lead>, ... ], "page": 1, "page_size": 50, "total": 14 }
```

### `GET /leads/{id}`

One `<lead>`, or `404`.

### `GET /leads/{id}/activities`

History, newest first: notes, calls, emails, meetings, stage changes.
```json
{ "data": [ { "id": "…", "type": "status_changed", "body": "…", "occurred_at": "…",
              "from_status": "ליד חדש", "to_status": "יצרנו קשר" } ] }
```
`type` ∈ `note`, `call`, `email`, `meeting`, `status_changed`. `from_status`/`to_status` are
null except on stage changes.

### `POST /leads` (write)

```json
{ "name": "דנה כהן", "phone": "050-1234567", "email": "dana@example.co.il", "company": "כהן בע\"מ",
  "source": "whatsapp", "status": "ליד חדש", "note": "ביקשה הצעת מחיר" }
```
Only `name` is required. `source` defaults to `other`; `status` (stage name or `open`/`won`/`lost`)
defaults to the first stage on the board; `note` becomes the first note. Any other field is
ignored. Lengths: name/company 120, phone 32, email 254, note 4000.
`201` with the created `<lead>`.
`409 {"error":"duplicate","id":"…"}` when a lead with the same phone (digits only, `+972` = `0`)
or the same email (case-insensitive) already exists; `id` is the existing lead.

### `POST /leads/{id}/notes` (write)

`{"body": "…"}` (required, up to 4000). `201` with
`{"id","lead_id","type":"note","body","occurred_at"}`. Bumps the lead's `updated_at`.

### `PATCH /leads/{id}/status` (write)

`{"status": "יצרנו קשר"}` — a stage name from the board, or `open` / `won` / `lost`
(`open` = first open stage). `200` with the updated `<lead>`. Writes a `status_changed`
activity with `from_status`/`to_status` and runs the stage's automations, exactly as a move on
the board does. Same stage as now: `200`, nothing written. Unknown name:
`400 {"error":"validation","field":"status","allowed":["ליד חדש", …, "open","won","lost"]}`.

### `PATCH /leads/{id}` (write)

Partial update — send only what changes; any field not in the body is left as it is.
```json
{ "phone": "052-7654321", "company": "כהן ובניו", "status": "יצרנו קשר",
  "qualification": { "budget": "yes", "timeline": "unknown", "authority": null } }
```
| Field | Rule |
|---|---|
| `name` | string, 1–120; can't be cleared |
| `company` | string up to 120; `null` or `""` clears it |
| `phone` | digits, spaces and `+ ( ) . -`, up to 32 chars, 7–15 digits; `null` or `""` clears it |
| `email` | valid address up to 254, stored lower-case; `null` or `""` clears it |
| `source` | a `source` filter value |
| `status` | as `PATCH /leads/{id}/status` — same stage-change activity and automations |
| `qualification` | object of items `interest` `need` `budget` `authority` `timeline` → `yes` / `no` / `unknown`; only the items sent change; `null` removes that answer |

All or nothing: one bad field and nothing is written. Any other key → `400` with that key as
`field`; empty body → `400 field=body`. Changing phone/email to another lead's →
`409 duplicate` (same matching as `POST`). Unknown stage → `400` with `allowed`, as `/status`.
Bumps `updated_at`. `200` with the updated `<lead>`.

### `<lead>`

| Field | Notes |
|---|---|
| `id` | uuid |
| `name`, `company`, `phone`, `email` | as entered; any may be null except `name` |
| `source` | see filter values |
| `status` | current stage name |
| `created_at`, `updated_at` | ISO 8601 |
| `last_contact_at` | latest call / email / meeting; null if none |
| `notes` | `[{ "body", "occurred_at" }]`, newest first |
| `requested_service` | always `null` for now — LeadFlow has no such field yet |
| `qualification` | `{interest, need, budget, authority, timeline}` → `yes` / `no` / `unknown`, `null` = not answered. Only on single-lead responses (`GET /leads/{id}` and the writes), not in the list |

Demo leads and internal fields (owner, assignee, deal value, lost reason, files, tenant) are
never returned.

## Errors

`401 unauthorized` (missing, wrong, expired or revoked token) · `403 forbidden` (write without
write permission) · `400 {"error":"validation","field":…}` (also for a body that is not a JSON
object) · `404 not_found` · `405 method_not_allowed` · `409 duplicate` · `429 rate_limited` · `500 internal`.

## Example

```bash
curl -sS "https://awifckxssybwiheveqqv.supabase.co/functions/v1/leads-api/leads?status=open&updated_since=2026-10-01T00:00:00Z&page_size=20" \
  -H "Authorization: Bearer $LEADFLOW_READ_TOKEN"
```

```bash
curl -sS -X POST "https://awifckxssybwiheveqqv.supabase.co/functions/v1/leads-api/leads/<id>/notes" \
  -H "Authorization: Bearer $LEADFLOW_READ_TOKEN" -H "Content-Type: application/json" \
  -d '{"body":"חזרתי אליה, מחכה לתשובה עד יום ה׳"}'
```

## Operating it

Every call is logged to `public.api_request_log`: method, path, query, status, ms, IP, token,
`actor` (the token's label) and `lead_id` (the lead read or changed). Bodies are never logged.
What the assistant changed:
```sql
select created_at, method, path, status, lead_id from public.api_request_log
 where actor = 'follow-up assistant' and method <> 'GET' order by id desc limit 50;
```
In the app, API-made notes and stage changes have no author.

**Mint** (SQL editor, as postgres). Generate the token where it will be stored and insert only
its hash — the raw value never needs to pass through the database:
```bash
TOKEN=$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=')
HASH=$(printf %s "$TOKEN" | shasum -a 256 | cut -d' ' -f1)
```
```sql
insert into public.api_read_tokens (tenant_id, token_hash, label, expires_at, can_write)
values ('<tenant uuid>', decode('<HASH>', 'hex'), 'follow-up assistant', now() + interval '180 days', false);
```

**Write permission:** `update public.api_read_tokens set can_write = false where label = 'follow-up assistant';`
(`true` to give it back). Reads keep working.
**Revoke:** `update public.api_read_tokens set revoked_at = now() where label = 'follow-up assistant';`
**Rotate:** mint a new one, switch the assistant over, revoke the old one. Nothing renews automatically.

**Deploy:** `supabase functions deploy leads-api --no-verify-jwt` after the migration is applied.
**Local:** `supabase functions serve leads-api --no-verify-jwt`, token `local-read-token` with write (seed.sql).
