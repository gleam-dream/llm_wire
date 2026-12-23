# Report an error reply from its head

<a id="adr-0036"></a>

Proposed with the change that adds it; the pull request's merge accepts it.

A provider that refuses a call says so in the status line, and may ask for a wait in `Retry-After`. Both arrive before the body. When the body then broke off, the call reported what broke it instead: `DeadlineExceeded`, `Http` or `LimitExceeded`. The status and the wait were lost, and for a body over the limit `advise` said that a retry would not help.

## Decision

- **An error status is reported from the response head,** in every call type, whatever then happens to the body. `Status.body` holds the part that arrived, up to its last whole character.
- **The caller's own cancellation outranks it.** The caller knows why the call ended.
- **`advise` answers `Unknown` for a 429 whose JSON body was cut,** on a built-in provider. The code is in the body, and without it a used-up quota looks like a passing rate limit. The wait the provider asked for stays.

## Costs

- The error no longer says that the deadline passed, the connection dropped or the limit was reached.
- A caller who retries only on `MayHelp` stops retrying when a deadline or a dropped connection cuts the body of a 429.
- When nothing of the body arrived, the advice is still `MayHelp`, also for a used-up quota.

## Rejected

- Read the code from the part that arrived: OpenAI writes a long `message` before the code, so this fails in the case that costs money, and it needs a second JSON reader.
- Keep `LimitExceeded` for a body over the limit: the status is lost, and the advice is wrong for a passing rate limit.
