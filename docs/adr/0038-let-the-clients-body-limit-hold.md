# Let the client's body limit hold

<a id="adr-0038"></a>

The owner of the project chose this on 2026-12-28. It replaces one part of [ADR 0037](0037-report-every-failed-call-the-same-way.md), that the body limit of an HTTP client has no effect on a call. The rest of ADR 0037 stands.

LLM Wire reads every reply itself. HTTP Gun 0.5 applied the body limit of a client only to replies that it collected, so a limit that an application set on its client was ignored without an error. ADR 0037 accepted that and asked the application to move the number. Nothing showed the applications that did not.

HTTP Gun 0.6 applies the limit however a reply is read.

## Decision

- **The limit of the client holds in every call type,** generation streams included. LLM Wire adds nothing for it: HTTP Gun ends the reply.
- **A reply must fit both limits.** The limits of LLM Wire stay as they are: `with_response_limit`, and `limit.ResponseBodyBytes` in generation. A larger limit on the client does not raise them. The error names the limit that was passed first, and the client's when one chunk passes both, because HTTP Gun counts the chunk before LLM Wire reads it.
- **One limit has one error.** A successful reply over the client's limit is `LimitExceeded(ResponseBodyBytes, ..)` with the client's number, as for LLM Wire's own limit. An error reply over it stays a `Status`, with the part that arrived. Bytes that follow the provider's terminal never change the outcome (ADR 0019), so passing the limit there keeps the answer.
- **LLM Wire needs HTTP Gun 0.6.** With 0.5 the limit would be ignored again.

## Costs

- An application that lends one client with a small body limit to its file downloads and to its generation calls sees long answers end at that limit. It sets the limit on the view that it uses for the files.
- `limit` in the error no longer always names a setting of LLM Wire. `limit_value` tells the two apart.

## Rejected

- Keep ADR 0037 as it was: the application states a limit and nobody applies it.
- Lift the client's limit for generation streams: a library would then widen what its caller allowed. HTTP Gun offers no way to do that, for that reason.

## Evidence

- `test/transcription_test.gleam` shows the client's limit in a transcription, on a success and on an error reply. `test/llm_wire_cassette_test.gleam` shows it on a generation stream.
