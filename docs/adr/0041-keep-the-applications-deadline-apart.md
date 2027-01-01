# Keep the application's deadline apart from the call's timers

<a id="adr-0041"></a>

Superseded in part by [ADR 0042](0042-name-the-timers-of-a-call-timed-out.md): the error of an expired timer is named `TimedOut`.

## Context

HTTP Gun reported a passed absolute deadline and an expired request timeout with one reason. LLM Wire sets the request timeout from the call's own budget, and an application can set a deadline on the client it passes. Both reached the caller as `error.DeadlineExceeded(error.WholeCall)`, and `llm_wire.advise` answered `MayHelp`.

For the call's own budget that answer is right: another call has the whole budget again. For the application's deadline it is wrong: every later call through that client is refused before it is sent. HTTP Gun 0.6 names the two apart.

## Decision

- `error.DeadlineExceeded` names a timer of the call, and only that.
- When the deadline of the application's client ends a call, the error is `error.Http` with HTTP Gun's failure, whose reason is `DeadlineExceeded`. This holds for generation, classification and transcription.
- `llm_wire.advise` takes its answer for an `error.Http` from `http_gun/error.is_retryable`, for an idempotent request. It had its own table of HTTP Gun's kinds.

## Alternatives

- **A fourth `error.Timeout` for the client's deadline.** Rejected. Each `Timeout` names a setting of LLM Wire that the caller can raise, and code that answers every `DeadlineExceeded(_)` with another attempt would still do so.
- **Keep the table in `advise` and add the deadline to it.** Rejected. HTTP Gun decides which of its failures can pass with time. A second copy of that rule is what let the wrong answer in.

## Consequences

- Code that looks for the client's deadline in `error.DeadlineExceeded` no longer finds it. The compiler does not show this. `error.name` is `http.deadline_exceeded`; the kind stays `Transport`.
- An error reply whose body the deadline cuts off stays an `error.Status`, because the provider's answer is the more specific fact, and `advise` answers from the status. Another attempt is then refused before it is sent, with the error above.
- Whether a repeated call can repeat an effect stays the caller's question, answered from `Failure.sent`.

## Verification

`test/llm_wire_transport_failure_test.gleam` holds the timeout and the deadline apart for a generation, `test/transcription_test.gleam` for a transcription, and `test/llm_wire_advise_test.gleam` the advice.
