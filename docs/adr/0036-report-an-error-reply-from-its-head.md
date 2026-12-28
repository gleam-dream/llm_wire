# Report an error reply from its head

<a id="adr-0036"></a>

Proposed with the change that adds it; the pull request's merge accepts it.

A provider that refuses a call says so in the status line, and may ask for a wait in `Retry-After`. Both arrive before the body. When the body then broke off, the call reported what broke it instead: `DeadlineExceeded`, `Http` or `LimitExceeded`. The status and the wait were lost, and for a body over the limit `advise` said that a retry would not help.

## Decision

- **An error status is reported from the response head,** in every call type, whatever then happens to the body.
- **The code that reads the body says how much of it there is:** `WholeBody`, or `CutBody` with the part that arrived, up to its last whole character. This changes the type of `Status.body` from `String`.
- **An error status is `Completed`,** also when its body was cut. The provider answered, and its answer refused the call. A caller who holds a `MaybeSent` call as uncertain would otherwise hold a 401 or a 429 whose body broke off, and `CutBody` already says that the reply is incomplete. The function that builds the status error also gives this delivery, so no call type can differ.
- **The caller's own cancellation outranks it.** The caller knows why the call ended, and `sent` stays `MaybeSent`.
- **`advise` answers `Unknown` for a 429 whose body was cut,** on a built-in provider, unless the part that arrived is a complete error with a code that `advise` knows. The code is in the body, and without it a used-up quota looks like a passing rate limit. All three providers answer both with a 429: OpenAI `insufficient_quota`, Google a per-day quota, and Anthropic its [spend cap](https://platform.claude.com/docs/en/api/errors). The wait the provider asked for stays.

## Costs

- The error no longer says that the deadline passed, the connection dropped or the limit was reached.
- A caller who retries only on `MayHelp` stops retrying when a deadline or a dropped connection cuts the body of a 429.
- `Completed` does not prove that no work was done. A gateway can answer 504 for a request that the provider still processes. This was already so for a 504 whose body arrived whole, so `MaybeSent` for a cut body did not protect against it.

## Rejected

- Look at the text to see whether it was cut: a body cut before its first byte looks like an empty one, and the reader already knew.
- Read the code from the part that arrived: OpenAI writes a long `message` before the code, so this fails in the case that costs money, and it needs a second JSON reader.
- `MaybeSent` when the body was cut, to say that the reply did not arrive whole: `CutBody` already says that, and the caller would hold a refused call as uncertain.
- Keep `LimitExceeded` for a body over the limit: the status is lost, and the advice is wrong for a passing rate limit.
