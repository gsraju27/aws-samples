# Ask CSS — Runtime Architecture

How the chat-first experience routes intent to the right backend, transforms responses
into rich UI, and works within the API Gateway 30-second limit — while reusing the IAM
portal's existing APIs, controls, DynamoDB data, and ServiceNow integration.

Companion to the interactive mockup in this folder (`index.html`).

---

## 1. The core problem

The portal exposes several unrelated backend families:

| Capability | How it's fulfilled today |
|---|---|
| IAM role / policy requests | Portal APIs: `POST /policies/generate`, `POST /policies/validate`, `POST /requests`, Step Functions, role-executor StackSets |
| SCP / access-denied diagnosis | scp-chat Lambda → Bedrock Knowledge Base |
| Cloud Security service requests | **ServiceNow only** — no direct service APIs; the RITM *is* the fulfillment |
| Auto remediation | resource-scanner findings + Step Functions remediation workflows |
| Documentation | Bedrock KB (docs corpus) |

A single chat message ("my deploy got denied", "I need a role", "enable GuardDuty on
this account") must be routed to the right family, with the right parameters, and the
response must come back as clean UI — under an API Gateway that times out at 30 seconds.

## 2. Intent routing: Bedrock tool use, not a hand-built classifier

There is **no separate NLU/intent service**. The Ask CSS orchestrator Lambda calls
Bedrock (Claude) via the Converse API with a set of **tool definitions** — one per
backend capability:

```
diagnose_scp_denial        → scp-chat / Bedrock KB flow
create_iam_role_request    → POST /policies/generate → /policies/validate → POST /requests
create_servicenow_request  → SNOW integration (catalog item + fields)
get_request_status         → GET /requests/{id}  (requests table, StatusIndex)
get_findings               → resource-scanner cache (global-registry RES# rows)
run_remediation            → Step Functions remediation workflow
search_security_docs       → Bedrock KB retrieval
```

The model does three jobs in one loop:

1. **Picks the tool** — "this is an SCP question, not a role request."
2. **Extracts parameters** from the conversation — account ID, app name, permissions,
   use case. Multi-turn: details given earlier in the conversation are reused.
3. **Asks instead of guessing** — if a required parameter is missing, the model asks
   the user a follow-up question rather than calling the API.

The cloud selector (AWS / GCP / Azure) scopes which tool set is offered — each provider
has its own adapter exposing the equivalent tools with provider-specific vocabulary.

Guardrails stay where they are: the model *requests* `create_iam_role_request`, but
request-processor and the CSS controls (e.g., CSS-CTRL-004 auto-deny of administrative
IAM permissions) still validate and can reject — the chat cannot bypass governance,
it can only explain the rejection well.

> **Build choice:** hand-rolled Converse-API loop in the orchestrator Lambda
> (recommended — full control, works with the existing Bedrock Guardrail), or Bedrock
> Agents with action groups (managed loop, faster to stand up, less control).

## 3. Response transformation: typed blocks, not free-form prose

The model never invents UI. Every assistant message is stored and returned as:

```json
{
  "text": "narrative written by the model",
  "blocks": [
    { "type": "policy_json",      "data": { "caption": "...", "json": { } } },
    { "type": "request_timeline", "data": { "requestId": "REQ-2026-08417", "steps": [ ] } },
    { "type": "snow_ticket",      "data": { "number": "RITM6248391", "title": "..." } },
    { "type": "finding",          "data": { "id": "CSS-F-31882", "severity": "HIGH" } },
    { "type": "denial",           "data": { "control": "CSS-CTRL-004", "reason": "..." } },
    { "type": "actions",          "data": { "items": [ ] } }
  ]
}
```

Tool results are the existing APIs' JSON; the orchestrator maps them into blocks; the
frontend renders each block type deterministically (the cards in the mockup). Benefits:

- Request IDs, ARNs, and statuses are never re-typed by the model → no garbling.
- Rendering is consistent across AWS/GCP/Azure — same block types, different data.
- New capabilities = new tool + (maybe) new block type. No prompt surgery.

## 4. The 30-second limit: three timescales, one async pattern

| Timescale | Example | Duration | Where it runs |
|---|---|---|---|
| Tool call | `POST /policies/validate` | < 30 s | Existing APIs — unchanged, each individually under the limit |
| Agent turn | reason → tool → reason → respond | 30–90 s | Worker Lambda (15-min limit) — **must not** sit behind a sync gateway call |
| Workflow | approval, StackSet apply, SNOW | minutes–days | Step Functions + requests table + DDB stream — **already async today** |

Only the middle row is new, and it's solved by making the message POST asynchronous:

```
user msg → API GW  POST /conversations/{id}/messages
             └─ thin Lambda: write user msg to DDB, enqueue job → 202 + messageId (~200 ms)
                     └─ SQS → orchestrator Lambda (Bedrock tool-use loop)
                              ├─ progress states written to the conversation record
                              │    ("Validating with Access Analyzer…")
                              ├─ tool calls → existing APIs (each < 30 s)
                              └─ final assistant message + blocks → DDB
frontend ← polls GET /conversations/{id}/messages?after=…   (or WebSocket push)
```

- The gateway call returns **202 in under a second** — the 30 s limit is never in play.
- The UI polls every ~2 s (fits the existing REST + SAML setup), or an API Gateway
  **WebSocket API** pushes messages/progress (WebSocket idle timeout is 10 min,
  connection limit 2 h — no 30 s constraint).
- Long-running outcomes (approval granted, remediation finished, SNOW state change)
  land in open conversations via the **existing DynamoDB stream → notification-handler**
  path: the handler now also appends a status block to the linked conversation.

**Token-by-token streaming (later, optional):** API Gateway REST cannot stream; if
ChatGPT-style streaming is wanted, use a Lambda response-streaming Function URL behind
CloudFront (Lambda@Edge handles auth). Not needed for v1 — polling with progress states
gives the same perceived experience for this workload.

## 5. Persistence: `ask-css-conversations`

One new table, modeled on `scp-analytics`:

| Attribute | Type | Notes |
|---|---|---|
| `conversationId` | S, HASH | |
| `sk` | S, RANGE | `META` for the conversation record; `MSG#<timestamp>#<messageId>` for messages |
| `userEmail` | S, GSI HASH | `UserEmailIndex` (userEmail / lastActivity) — powers "resume where I left off" |
| `provider` | S | `aws` \| `gcp` \| `azure` — powers the sidebar cloud filters |
| `linkedRequestIds` | SS | REQ / RITM / INC ids — lets the DDB-stream handler find the conversation to update |
| `status`, `title`, `lastActivity` | S | sidebar metadata |

No TTL on conversations (they're the analytics corpus for identifying what users ask,
where they struggle, and which services to build next). KMS CMK + PITR like the other
tables. Identity handling follows the existing rule: `userEmail` lowercased via
`normalize_email`.

## 6. ServiceNow-only services

For services with no fulfillment API, the tool's action *is* creating the RITM with
pre-filled fields (the model gathers them conversationally). Status tracking reads
whatever the portal already syncs into the requests table; the escalation flow
(`create_servicenow_request` with an auto-generated conversation summary) reuses the
same tool — the user never re-explains the problem.

## 7. Multi-cloud: the same five capabilities, each cloud's vocabulary

Provider adapters expose the same tool *shapes* with provider-specific implementations.
The conversation schema, block types, async flow, persistence, and governance path are
identical; AWS ships first, GCP and Azure plug into the same loop.

| Capability (one tool each) | AWS | GCP | Azure |
|---|---|---|---|
| Identity & role creation | IAM role · `POST /policies/generate` → `/validate` → `POST /requests` · StackSet apply via `IAM-Executor-Role` | Service account · scoped IAM binding · Workload Identity Federation · applied by the provisioning SA at the `prod` folder | RBAC role · managed identity · PIM eligibility · applied by `mi-css-provisioner` at `mg-prod` |
| Denial diagnosis | SCP explicit deny → permission boundary → resource policy | Org Policy constraint (folder inheritance) → IAM deny policy | Azure Policy deny (management-group inheritance) → RBAC deny assignment |
| Findings & auto remediation | resource-scanner + Security Hub · Step Functions runbooks | Security Command Center · same runbooks through the GCP adapter | Defender for Cloud + Azure Policy compliance · same runbooks through the Azure adapter |
| Cloud Security Support Request (ServiceNow) | Anything the portal cannot do itself: **service vetting** (a new service needs architecture + security review before the allowlist SCP / org policy / Azure Policy admits it), exceptions, baseline services, escalations. Ask CSS fills the catalog item and attaches the conversation; the RITM is the fulfillment and its status flows back into the chat. | same | same |
| Documentation | One Bedrock Knowledge Base, three doc corpora. Answers cite the passage; unresolved questions escalate with a summary. | same | same |

The mockup's capability chips and "try asking" prompts follow this table row for row,
so a user who learned the AWS flow recognizes the GCP and Azure flows immediately.
