# Give a transcription its own timeout

<a id="adr-0040"></a>

The owner of the project chose this on 2026-12-30, after an independent review of the changes since 0.8.0. It amends [ADR 0009](0009-bounded-inline-transcription.md) and [ADR 0025](0025-keep-the-whole-call-finite.md), which let the HTTP client bound a transcription.

A generation call and a classification each have a whole-call timeout of 600 seconds that the caller sets on their own configuration. A transcription used the request timeout of the client, 30 seconds unless the application set another there. The same client therefore bounded one kind of call and not the other two, and nothing in `llm_wire/transcribe` said so.

## Decision

- **`transcribe.with_timeout` bounds a transcription,** from the send to the end of the reply. The default is 600 seconds. `prepare` refuses a value that is not positive.
- **The client's request timeout does not apply,** as in the other two call types.
- **The client's idle timeout does not apply either.** Google sends nothing until the whole transcript is ready. HTTP Gun's idle timeout, 30 seconds by default, also counts the wait for the first byte, so it would end long audio whatever the timeout of the call says.
- **A deadline and a cancellation token on the client still end the call.** They are how an application bounds the work of a library.
- **A usage with a negative count is no usage, in a classification too.** The reply was complete and its answers valid, and the call failed with `Protocol` because of a count. Generation already ignored such a report ([ADR 0028](0028-count-cached-tokens-as-input.md)). A TypeSafe reply without its mandatory counts is still refused.

## Costs

- A shorter time that an application had set on the client stops applying, and the compiler does not show it. The migration guide names the search.
- A provider that never answers holds the caller for up to 600 seconds by default, where it was 30.

## Rejected

- Keep the client's timeout and document it: the same setting would still mean two things on one client.
- Take the shorter of both timeouts: the client's default of 30 seconds would then bound every transcription, and LLM Wire cannot tell a default from a choice.

## Evidence

- `test/transcription_test.gleam` runs a transcription over TLS against a provider that answers after 300 ms. It outlives a request timeout and an idle timeout of 100 ms on the client, and ends at its own timeout, at a deadline and at a cancellation.
- `test/llm_wire_http_gun_test.gleam` and `test/classification_transport_test.gleam` cancel a generation and a classification through the client.
- `test/classification_test.gleam` covers a negative count from a custom wire and from TypeSafe.
