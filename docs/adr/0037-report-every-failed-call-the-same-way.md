# Report every failed call the same way

<a id="adr-0037"></a>

The owner of the project chose the three options below on 2026-12-28. The merge of the pull request that adds this record accepts the text.

ADR 0035 and ADR 0036 made a failed generation call say what it cost, whether something may have happened, and what the provider asked for. Classification and transcription still lost three of these facts:

- **The provider's code and message.** A transcription refused with Google's `quota_exceeded` was a 429 without a code, and `advise` said that a retry may help. That quota lasts until the next day.
- **The part of an error that arrived.** Both called `http_gun.send`, which drops the bytes it holds when a body breaks off.
- **The cost.** A TypeSafe reply with an answer that could not be read lost its usage. A transcription never reported usage, not even when it succeeded.

## Decision

- **One reader for error replies.** Generation, classification and transcription read an error body with the same code, up to 64 KiB, and one function builds the failure of every call type. `error.UnreadBody` is gone: a body is `WholeBody` or `CutBody`.
- **LLM Wire reads the replies of classification and transcription itself.** Whoever reads the reply decides what is left when it breaks off.
- **The size limit of a transcription reply is `transcribe.with_response_limit`,** 8 MiB by default, as classification has its own. The body limit of the HTTP client applies only to replies that HTTP Gun collects, and LLM Wire cannot read it from a client. The client keeps the deadline, cancellation, trust and destinations.
- **A transcription returns `transcribe.Outcome(text, usage)`.** An application can then count the tokens of a call that succeeded as well as of one that failed.
- **A classification wire answers with `classify.decoded` or `classify.undecodable`,** and both take the usage. An author who refuses a reply is asked what it cost. `None` says that the reply does not tell.
- **`advise` knows the codes of Google's Interactions API,** which transcription calls ([list of codes](https://aistudio.google.com/docs/api-errors)). `quota_exceeded` will not help, with `Backoff`, for the reason in ADR 0029.

## Costs

- A body limit on the HTTP client of a transcription stops having an effect, and the compiler does not show it. An application that set one moves the number to `with_response_limit`.
- `error.Http` holds no response headers. HTTP Gun attaches them only in `send`. An error status has its `Retry-After`; other headers of a reply that broke off, such as a request id, are lost, as they were in generation.
- An error body between 64 KiB and the old limit was read whole and is now cut, with `MaybeSent`.
- The 429 of a transcription whose body was cut is now `Unknown`, as in ADR 0036.
- The body of an error can quote the request. It now reaches the caller in these two call types too. `llm_wire.describe_failure` leaves it out.

## Rejected

- Keep `http_gun.send` and report a cut body as `CutBody("")`: the client's limit stays, and the code is lost although it had arrived.
- Let HTTP Gun keep the bytes in its failure: every HTTP Gun failure could then hold response text, which ends up in logs, and transcription stays the one call type with its limit elsewhere.
- Return a `String` from a transcription and usage only from its failures: adding it later breaks the same callers.
- Repair only the TypeSafe wire: the next custom wire can forget the cost, and nothing shows it.
