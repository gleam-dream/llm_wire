# Name the timers of a call `TimedOut`

<a id="adr-0042"></a>

This replaces the name `error.DeadlineExceeded` in [ADR 0041](0041-keep-the-applications-deadline-apart.md). The rest of that decision stands.

## Context

`error.DeadlineExceeded` in LLM Wire meant that a timer of the call had expired, after which another call may succeed. `DeadlineExceeded` in HTTP Gun means that the application's deadline has passed, after which no call through that client succeeds. Both types reach the same `case`, because `error.Http` carries HTTP Gun's failure.

Code written for the application's deadline also still compiled after that case had moved to `error.Http`, and never matched again.

## Decision

- The error of an expired timer is `error.TimedOut(timeout)`, and `error.name` begins with `timed_out.`.
- `DeadlineExceeded` names only an absolute deadline, and only HTTP Gun reports one.

## Alternatives

- **Keep the name and document the difference.** Rejected. The reader who needs the difference is reading a `case`, not the documentation.
- **Accept the old stored name beside the new one.** Rejected. LLM Wire writes these names and never reads them.

## Consequences

- Every match on the old name stops compiling, which is where the reader has to decide which of the two cases was meant.
- Dashboards and queries over stored names must change, and the compiler does not show them.

## Verification

`test/llm_wire_transport_failure_test.gleam` holds the names of the timers and of the application's deadline apart.
