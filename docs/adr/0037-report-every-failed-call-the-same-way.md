# Report every failed call the same way

<a id="adr-0037"></a>

The owner of the project chose this on 2026-12-28. It replaces these parts of earlier decisions, and the rest of them stands:

- ADR 0009: a transcription returned a String, and the caller's HTTP client limited the size of its reply.
- ADR 0023: classification and transcription did not read the body of an error.

ADR 0035 and ADR 0036 made a failed generation call say what it cost, whether something may have happened, and what the provider asked for. Classification and transcription still lost three of these facts:

- **The provider's code and message.** A transcription refused with Google's `quota_exceeded` was a 429 without a code, and `advise` said that a retry may help. That quota lasts until the next day.
- **The part of an error that arrived.** Both called `http_gun.send`, which drops the bytes it holds when a body breaks off.
- **The cost.** A TypeSafe reply with an answer that could not be read lost its usage. A transcription never reported usage, not even when it succeeded.

## Decision

- **Whoever reads a reply knows how much of it arrived.** LLM Wire therefore reads the replies of all three call types itself, error replies with one shared reader. "Not read" is no longer a state of an error body.
- **The operation that reads a reply owns the limit on its size.** The body limit of an HTTP client governs only the replies that HTTP Gun collects, and LLM Wire cannot read it from the client. The client keeps the deadline, cancellation, trust and destinations.
- **One limit has one error.** A successful reply over its limit is `LimitExceeded(ResponseBodyBytes, ..)` in every call type. HTTP Gun collects the reply of a classification or transcription, but the number comes from the setter of LLM Wire. HTTP Gun's other limits stay `Http`, because the application sets them on its client.
- **The cost of a reply does not depend on what LLM Wire makes of it.** Usage is read before the answer and stands beside it, in a success and in a refusal. The author of a classification wire is asked for it on both paths, and says so when the reply does not tell.
- **A wire that refuses a reply says why in words.** `classify.undecodable(detail, usage)` is always `Protocol(detail)`. The wire is given a reply that arrived, so it cannot have observed any other failure, for the reason in ADR 0035.
- **One function builds the failure of every call type,** so no call type can leave a fact out.
- **A used-up quota is not a passing limit, whatever the API calls it.** `advise` knows the codes of the Google API that transcription uses, for the reason in ADR 0029.

## Costs

- A body limit on the HTTP client of a transcription stops having an effect, and the compiler does not show it. An application that set one moves the number to `with_response_limit`.
- Code that finds the HTTP Gun kind `TooLarge` in a classification or transcription failure stops finding it, and the compiler does not show it.
- `error.Http` holds no response headers. HTTP Gun attaches them only in `send`. An error status has its `Retry-After`; other headers of a reply that broke off, such as a request id, are lost, as they were in generation.
- A long error body that was read whole can now be cut.
- The 429 of a transcription whose body was cut is now `Unknown`, unless a complete error with a known code had arrived, as in ADR 0036.
- The body of an error can quote the request. It now reaches the caller in these two call types too. `llm_wire.describe_failure` leaves it out.

## Rejected

- Keep `http_gun.send` and report a cut body as `CutBody("")`: the client's limit stays, and the code is lost although it had arrived.
- Let HTTP Gun keep the bytes in its failure: every HTTP Gun failure could then hold response text, which ends up in logs, and transcription stays the one call type with its limit elsewhere.
- Keep HTTP Gun's failure for a reply over the limit: the caller needs two branches for one limit, and nothing in the error names the setter that raises it.
- Return a `String` from a transcription and usage only from its failures: adding it later breaks the same callers.
- Repair only the TypeSafe wire: the next custom wire can forget the cost, and nothing shows it.

## Evidence

- `test/llm_wire_buffered_failure_test.gleam` plays replies that are whole, cut, too long, cancelled or refused through both call types, and checks the code, the part that arrived, `sent`, the usage and the advice. Its first cases failed before this change.
- `test/transcription_test.gleam` shows that the client's body limit has no effect and that a success reports its usage. The external consumer uses both APIs from outside.
- Google's codes and usage fields follow its [documentation](https://aistudio.google.com/docs/api-errors), read on 2026-12-28. No live error or transcription was recorded.
