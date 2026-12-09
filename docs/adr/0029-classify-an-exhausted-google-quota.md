# Classify an exhausted Google quota

<a id="adr-0029"></a>

Proposed with the change that adds it; the pull request's merge accepts it.

Google answers every quota overrun with HTTP 429 and `RESOURCE_EXHAUSTED`, whether a per-minute rate passed and will reset within seconds or the project has no quota at all or has spent its day's. `advise` said another attempt may help for all of them, so a caller retried a free-tier model with a zero quota until its budget ran out. OpenAI and Anthropic name an exhausted quota with its own code (`insufficient_quota`, `billing_error`), which `advise` already reads as `WillNotHelpUnchanged`. Google's body carries the same distinction, in structured details rather than its code.

## Decision

- For a Google `Status` with `RESOURCE_EXHAUSTED`, `advise` reads the `google.rpc.QuotaFailure` violations in the retained error body. A violation whose `quotaValue` is `0`, or whose `quotaId` names a per-day window (`PerDay`), makes the advice `WillNotHelpUnchanged`: waiting within a call's budget does not refill it. Any other quota overrun stays `MayHelp`.
- When the response has no `Retry-After`, the delay of a `google.rpc.RetryInfo` detail (`retryDelay`, such as `"27s"`) becomes the `ProviderDelay`.
- Only these structured fields are read. The diagnostic message stays unparsed, and a body without them keeps the code's advice.
- Rejected: a new prospect or error variant for quotas, which grows a closed set every caller matches for one provider's encoding; and leaving it to callers, which repeats Google-specific parsing in each.

## Consequences

- A Google per-day or zero quota is no longer retried by a caller following the advice. Fabric maps it to `Rejected`.
- A quota Google measures over another long window without `PerDay` in its id is still `MayHelp`; a later case extends the rule with its own evidence.
