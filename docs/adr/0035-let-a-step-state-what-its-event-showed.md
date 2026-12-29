# Let a step state what its event showed

<a id="adr-0035"></a>

Proposed with the change that adds it; the pull request's merge accepts it.

A call that fails must say what it cost, whether something may already have happened, and whether a reader has seen part of the answer. These facts were stored in the value that said how the call ended. An ending built elsewhere had to fetch them again, and some forgot: after a hosted tool ran, a reply whose text did not decode was reported as `Completed`; an Anthropic caller who closed midway never learned the input tokens.

## Decision

- **A step says three things:** the progress its event showed, usage included; whether a provider-hosted tool started; and what happens next, which is `Continue`, `Ended` or `Rejected`. An event that is refused still states its facts.
- **An ending carries no facts,** and leaves no state. Nothing can be read after it, so the separate `terminal` function is gone.
- **The owner keeps the facts,** and one function builds every `Failure` of a stream from them. A hosted tool makes `sent` `MaybeSent`, however the call then fails.
- **`provider` breaks once.** A custom adapter answers with `continue`, `end` or `reject`.
- **An author states what the provider sent, not an `Error`.** `failed(code, message)` is `Provider`, `filtered(stage, reason)` is `ContentFiltered`, and `reject(detail, progress)` is `Protocol`. A deadline, a cancellation, a limit, an HTTP failure and an error status are observed by the runtime, so a custom adapter cannot report one. The built-in reducers keep the internal functions that take an `Error`, because they enforce limits while they read.
- **An author cannot leave a fact out.** `end` takes the final usage, and `None` says that the provider sent none. `reducer` takes `starts_hosted_tool`, which LLM Wire asks about every event. It is not part of the step, because a step that forgets it would say `Completed`, the unsafe answer.
- **Usage is a running total, and only the newest waits for a reader.** It takes no place in the progress queue, so a full queue cannot fail a call because of it. A slow reader sees fewer updates, and one can come before text that arrived earlier. The owner of the project ruled this on 2026-12-23.
- **The owner checks the counts.** An update with a negative count is ignored for every adapter, and the update before it stands. ADR 0028 stated this for the built-in providers only, and the counts of a custom adapter were not checked. The Anthropic and Google reducers also check the parts that they add together, because a sum can hide a negative one.
- **Closing a stream still reports no cost.** `close` answers `Closed` or `AlreadyEnded`. A second function can report it later without a break.

## Limits

- An adapter whose `starts_hosted_tool` is wrong is still wrong. ADR 0030 lists what the built-in reducers recognise. Anthropic's `mcp_tool_use`, Gemini's code execution and grounding, and unknown kinds of tool are documented and not reported, because LLM Wire has no option that turns them on.
- A successful outcome does not say that a hosted tool ran.
- Classification and transcription do not use this step.

## Rejected

- A usage inside every ending: six places for one fact, and `reject` has no ending.
- `failed` and `reject` that take any `Error`: an adapter could report a deadline that never passed or a cancellation that nobody made, and `advise` would then answer for it. The custom adapters and wires that we knew of on 2026-12-28 reported only `Provider` and `Protocol`.
- A mark that a step sets, `hosted_tool_started(step)`: the author can forget it, and nothing shows that.
- Facts beside the ending, with `terminal` kept: it breaks the same authors and leaves two routes for one fact.
- One more condition in each path that forgets: the next path can forget again.
- Skip a usage update that meets a full queue: a slow reader sees old counts, and a caller who closes may never see the newest.
