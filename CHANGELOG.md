# Changelog

Release notes begin with the first published version ([ADR 0016](docs/adr/0016-record-unpublished-changes-in-adrs-not-a-changelog.md)). Present behavior lives in the design layer, and the reasons for each change live in the ADRs.

## Unreleased

### Breaking

- **LLM Wire needs HTTP Gun 0.6, and the body limit of the HTTP client applies to every call.** `http_gun.with_body_limit` bounded only a transcription. It now ends a generation stream and a classification reply too, with `error.LimitExceeded(limit.ResponseBodyBytes, ..)`. If one client carries file downloads and generation calls, set the limit on the view for the files. The call to `with_body_limit` loses an argument, so the compiler shows each place. See the [migration note](docs/MIGRATION.md) and [ADR 0038](docs/adr/0038-let-the-clients-body-limit-hold.md).
- **A transcription has a response limit of its own, 8 MiB by default.** The new `transcribe.with_response_limit` changes it. If you raised the limit of the HTTP client above 8 MiB for transcriptions, raise this one too. The compiler does not show this change. See the [migration note](docs/MIGRATION.md).
- **A transcription has a timeout of its own, 600 seconds by default.** The new `transcribe.with_timeout` changes it. The request timeout of the HTTP client, 30 seconds by default, and its idle timeout no longer bound a transcription; a deadline or a cancellation of the client still does. If you set a shorter time on the client with `http_gun.with_timeout`, set it here too. The compiler does not show this change. See the [migration note](docs/MIGRATION.md) and [ADR 0040](docs/adr/0040-give-a-transcription-its-own-timeout.md).
- **`error.DeadlineExceeded(timeout)` is now `error.TimedOut(timeout)`.** It says that a timer of the call expired, and another call may succeed. HTTP Gun uses the name `DeadlineExceeded` for the opposite case, a deadline of the application after which no call through that client succeeds. The compiler finds every place that matches or builds it. `error.name` changes with it, from `deadline_exceeded.whole_call` to `timed_out.whole_call`, in logs and stored records too. See the [migration note](docs/MIGRATION.md) and [ADR 0042](docs/adr/0042-name-the-timers-of-a-call-timed-out.md).
- **A passed deadline of your HTTP client is `error.Http`, and `llm_wire.advise` answers `WillNotHelpUnchanged` for it.** It was `error.DeadlineExceeded(error.WholeCall)` with `MayHelp`, as when the call's own timeout expires. No later call through a client whose `http_gun.with_deadline` has passed can succeed. The compiler shows where your code matched the old error, but not that this case has moved. See the [migration note](docs/MIGRATION.md) and [ADR 0041](docs/adr/0041-keep-the-applications-deadline-apart.md).
- **A classification or transcription reply over its response limit is `error.LimitExceeded(limit.ResponseBodyBytes, ..)`, as in generation.** It was `error.Http` with the kind `TooLarge`. `error.kind` and `error.name` change with it. The compiler does not show this change. See the [migration note](docs/MIGRATION.md) and [ADR 0037](docs/adr/0037-report-every-failed-call-the-same-way.md).
- **`usage` is the first field of every `llm_wire.Outcome`.** `outcome.usage` now reads it without a `case` over the five endings. It was the last field. Code that names the fields does not change. See the [migration note](docs/MIGRATION.md).
- **`transcribe.run` returns a `transcribe.Outcome`.** It returned the text. The outcome has the text and the usage that the provider counted.
- **A custom classification wire says what a reply cost, also when it refuses the reply.** The decoder returned a `Result`. It now returns `classify.decoded(model, answers, usage)` or the new `classify.undecodable(detail, usage)`, which fails the call with `error.Protocol(detail)`.
- **A custom adapter's step says what one event showed.** This changes `llm_wire/provider` for everyone who wrote an adapter; other callers change no code. `provider.reducer` takes a state and one function, which answers with `provider.continue`, `provider.end` or `provider.reject`. `provider.end` takes the final usage, which the endings such as `provider.text` took before. `provider.reducer` also asks for `starts_hosted_tool`, which says whether an event shows that the provider runs a tool itself. `provider.step`, `provider.terminal` and `provider.event` are gone. Read the [migration note](docs/MIGRATION.md) and [ADR 0035](docs/adr/0035-let-a-step-state-what-its-event-showed.md).
  - **An adapter no longer builds an `error.Error`.** `provider.failed(code, message)` is `error.Provider`, the new `provider.filtered(stage, reason)` is `error.ContentFiltered`, and `provider.reject(detail, progress)` is `error.Protocol`. An adapter could report a deadline that never passed or a cancellation that nobody made.
- **`provider.Event` has no `id` and `retry`.** They serve a client that reconnects to a stream, and a provider call never reconnects. A custom adapter that read them must stop. See the [migration note](docs/MIGRATION.md).
  - A frame with only an `id` line is no longer an event, as in the server-sent events standard.
- **`error.Status` says how much of the body arrived.** Its `body` was a `String` and is now an `error.ErrorBody`: `WholeBody(text)` or `CutBody(arrived)`. The compiler finds every place that reads or builds the body. See the [migration note](docs/MIGRATION.md).
- **An error reply that breaks off keeps its status and its wait.** When a deadline, a dropped connection or a size limit cut the body of an error reply, the error was `DeadlineExceeded`, `Http` or `LimitExceeded`. It is now `error.Status` with the `Retry-After` and the part of the body that arrived, in every call type ([ADR 0036](docs/adr/0036-report-an-error-reply-from-its-head.md)).
  - **What it costs:** for a 429 whose body was cut, also before its first byte, `llm_wire.advise` answers `Unknown`, because the lost part may say that a quota is used up. When the error had arrived whole and has a code that `advise` knows, that code decides. It answered `MayHelp` after a deadline or a dropped connection. A caller who retries only on `MayHelp` stops retrying there. The wait is in the advice. A TypeSafe classification still answers `MayHelp`, because `advise` does not judge the codes of a custom provider.
  - The error no longer says what cut the body. `error.kind` and `error.name` change with it, in logs and stored records too.
  - **`Failure.sent` is `Completed`.** It was `MaybeSent`. The status had already refused the call, so code that holds a `MaybeSent` call as uncertain no longer holds this one.
- **`UsageUpdate` is a running total, and a read gets the newest.** Code that adds the updates together must take the last one instead. An update no longer takes a place in the progress queue, so a full queue cannot fail a call because of it. A slow reader sees fewer updates, and one can come before text that arrived earlier.

### Added

- **`llm_wire.call_timeout(config)` reads the bound that `with_call_timeout` sets.** A caller with less time left can shorten one call without lengthening it.

### Changed

- **A classification or transcription error carries the provider's code, message and body.** `Status.code` and `Status.message` were `None` and the body was `""`. The body can quote your request, so do not log it by default; `llm_wire.describe_failure` leaves it out. At most 64 KiB is read, and a longer body is `CutBody`.
- **`llm_wire.advise` knows the error codes of Google's Interactions API, which transcription calls.** A daily quota that is used up (`quota_exceeded`) is `WillNotHelpUnchanged`. It was `MayHelp`, as for a passing rate limit.
- **`error.Http` holds no response headers.** A classification or transcription failure held them when the reply had started. An error status still has its `Retry-After`.
- **Telemetry reports `RequestSent` for a classification or transcription as soon as the reply starts.** It was missing when the body then broke off.
- **An Anthropic stream reports its input tokens at the start.** It sends one more `UsageUpdate`, before the text, with a very small output count. A caller who closes the stream midway can now know them.
- **The documentation says what is not reported.** `llm_wire.close` does not report the cost of a call. `Sent` names the hosted tools that LLM Wire does not see, such as Anthropic's `mcp_tool_use`; a successful outcome never says that a hosted tool ran.

### Fixed

- **An OpenAI `error` event is read in both shapes that OpenAI publishes.** Its reference has `code` and `message` at the top level of the event, and only the shape with an `error` object was read. The other failed with `error.Protocol("Malformed error event payload")`, so the code was lost and `advise` answered `Unknown`.
- **An application can cancel a generation through its HTTP client.** LLM Wire attached its own cancellation token and removed the one that the application had set with `http_gun.with_cancellation`, so the call ran on until its own timeout. HTTP Gun 0.6 keeps both.
- **A negative token count no longer fails a classification.** A complete, valid reply failed with `error.Protocol("negative classifier token usage")`. Its answer now arrives with `usage: None`, as in generation.
- **A refused transcription or classification says what it cost.** `Failure.usage` was always `None` for a transcription. It was also `None` for a TypeSafe reply whose answers or model could not be read.
- **`error.describe` and `llm_wire.describe_failure` always give one line.** A line break or another control character in a provider's own text, or in the name of a custom provider, is now a space. The text in the error itself is unchanged.
- **`Failure.sent` is `MaybeSent` after every hosted tool that LLM Wire recognises.** It was `Completed` when the reply finished and was then refused, for example because its text did not decode.
- **`Failure.partial_output` is `False` when no output had arrived.** It was `True` when OpenAI finished without text and the output did not decode.
- **A custom adapter's usage report with a negative count is ignored,** as the documentation of `message.Usage` says. The report before it stands. It reached the caller, in a `UsageUpdate` and in the result.
- **Malformed counts no longer fail a finished OpenAI reply.** `usage` is then the last readable report, or `None`.

## 0.8.0

### Breaking

- **Requires `json_blueprint >= 5.0.0 and < 6.0.0`** (was `>= 4.0.0 and < 5.0.0`). An application that writes its own codecs converts them: a record opens with `use <- codec.record` and ends in `codec.build`, where it ended in `codec.success`. `codec.try_map` and `codec.custom` have no `placeholder`, and `codec.try_map` checks what it writes. See JSON Blueprint's [migration guide](https://github.com/gleam-dream/json_blueprint/blob/main/docs/MIGRATION.md#from-4x-to-50). LLM Wire's own functions and types are the same.
  - A schema given to `tool.from_json_schema` or `tool.from_contract` that allows `null` twice is sent in a shorter form, which accepts the same values: `{"anyOf": [{"type": "null"}, {}]}` goes as `{}`. If both levels have a `description`, only the outer one is sent. Every other schema is sent as before.
- **A transcription deadline or cancellation has the same error as in the other call types.** It is now `error.DeadlineExceeded(error.WholeCall)` or `error.Cancelled`, where it was `error.Http(_)`. Other HTTP failures, connect and idle timeouts included, are still `error.Http(_)`. The compiler does not show the change. See the [migration note](docs/MIGRATION.md).
  - When the deadline passes while the response body is being read, the response's status and headers are no longer in the error. `llm_wire.advise` then gives `Backoff` where it gave the provider's `Retry-After` as `ProviderDelay`. In every other case the advice is the same as before.
  - `error.name` changes from `http.deadline_exceeded` to `deadline_exceeded.whole_call` and from `http.cancelled` to `cancelled`. `error.kind` of a cancellation changes from `Transport` to `Ended`.
- **A tool receives the same JSON value that the model wrote, for Gemini too.** The promise is the value, not its text. Gemini's arguments passed through a float, so `9007199254740993.0` reached the tool as `9007199254740992.0`, with no error, and `1e400` failed the whole call. Every number is now exact, however long, also in what goes back to Gemini.
  - **What to change:** an argument sent as `20.0` can come back as `20` in `ToolCall.arguments_json`, `-0` as `0`, and an integer of more than 50 digits with an exponent, such as `1.2345e69`. Code that reads that text itself, compares it or stores a hash of it must work with the value. `tool.decode_arguments` needs no change. See the [migration note](docs/MIGRATION.md) and [ADR 0034](docs/adr/0034-give-a-tool-the-value-the-model-wrote.md).
  - A Gemini reply that repeats a name inside one JSON object now fails with `error.Protocol`. One of the two values was dropped before, with no error. Google's own service is not known to send such a reply.
  - A call with `1e400` was sent back to Gemini or Anthropic as `{"unparsed_arguments": ...}` and now goes back as it was. Arguments that repeat a name, which no tool accepts, are sent back in that form now.
  - A tool result follows the same rule for Gemini. `{"x":1e400}` was sent as the string `output` and now goes as the object it is. A result that repeats a name was sent as it was and is now sent as that string.
  - A Gemini reply scripted with `llm_wire/testing` carries such a number too, so an application can test that its tool gets it. Scripted arguments that repeat a name arrive as `{"unparsed_arguments": ...}`; to test the refused reply, write Gemini's event with `testing.events`.
  - Reading a Gemini reply with very many decimals takes longer: 80,000 numbers such as `-46.633308` in one reply take about 0.17 seconds, where they took about 0.1. As many small integers take about 20 ms.
  - 0.7.0 refuses to replay a stored turn when it would write one of its numbers differently. That includes ordinary small numbers: this version writes `0.00001`, and 0.7.0 writes `1.0e-5`. `0.00015`, `1e-7`, `1e60` and a number with more digits than a float holds are refused too. This matters only if you go back to 0.7.0.

### Changed

- **Every call type reads an endpoint address the same way.** Generation refused `HTTPS://` in upper case, and classification and transcription refused spaces or a line break around the address. All three now accept both. An empty port (`https://host:/v1`) and extra slashes at the end now work for generation too. Every address accepted before is still accepted. Which hosts may be reached without encryption is unchanged for each call type, and classification and transcription still need a path. Some texts of `error.InvalidSetting(error.Endpoint, _)` changed.

### Fixed

- **A stored Gemini turn replays however its tool arguments are written.** `prepare` compared the turn's `arguments_json` with Gemini's raw part as text, so it refused the turn when the two wrote the same arguments differently: `1e60` or `1.0e60`, a space after a colon, or the keys in another order. It now compares them as JSON values. Arguments with another value are still refused.
- **A failed call keeps the usage that arrived with the failure.** `Failure.usage` was `None` when the provider reported usage in the event that ended the response, such as OpenAI's `response.failed`, an Anthropic error after `message_start`, a prompt Google blocked, or a custom adapter's `provider.failed(error, usage)`. It also lost an earlier `UsageUpdate` when the output did not decode (`error.InvalidOutput`) ([#60](https://github.com/gleam-dream/llm_wire/pull/60)).
  - After an Anthropic error that follows `message_start`, the output count is partial: it is what Anthropic had reported by then.
- **Usage survives however a call ends.** `Failure.usage` holds the last counts the provider sent also when the connection drops, a deadline passes, a limit is exceeded, or an OpenAI or Gemini event carries counts that can be read and is refused for another reason. A classification whose answers can be read but do not fit the questions reports its usage too. After an Anthropic stream that breaks off, the output count is partial.
  - The counts are still lost with an Anthropic `message_start` or `message_delta` that is refused, and with a TypeSafe reply whose answers cannot be parsed.
- **Every other result reports the last usage too.** `Answer`, `NeedsTools`, `OutputLimited`, `Refused` and `UnrecognizedStop` had `usage: None` when a custom adapter sent a `UsageUpdate` and then ended the response without usage. They now report that update. Usage in the ending event still replaces an earlier update. The built-in adapters report the same usage as before.
- **A classification error keeps its status when its body cannot be read.** A 503 with a compressed or binary body was reported as `error.Protocol`, without the status or `Retry-After`. It is now `error.Status`, and `llm_wire.advise` says that a retry may help.
- **A transcription error keeps its status when its body is truncated.** With a client that truncates long bodies (`http_gun.with_body_limit(_, _, Truncate)`), a 429 with a long body was reported as `error.Protocol("truncated transcription response")`, without the status or `Retry-After`. It is now `error.Status`, and `llm_wire.advise` passes on the wait the provider asked for. `Failure.sent` is still `MaybeSent`. A truncated successful reply is still `error.Protocol`.
- **A large streamed event no longer costs time that grows with the square of its size.** Such an event, for example long tool arguments sent whole, was copied again for every network chunk. On one machine, reading one event took 32 ms at the default limit of 1 MiB and 550 ms at 4 MiB, in chunks of 1 kB. It now takes 4 ms and 15 ms. Results and limits are unchanged.

## 0.7.0

This release lets a tool answer with images and files. It breaks only code that matches `message.Message` without a `_` arm. The [migration guide](https://github.com/gleam-dream/llm_wire/blob/main/docs/MIGRATION.md) shows what to change.

### Breaking

- **`message.Message` gains `ToolResultParts(call_id:, parts:)`.** A `case` over `Message` without a `_` arm stops compiling and needs an arm for it. A custom adapter also receives the variant in `provider.Request.messages`; one that cannot carry parts refuses it from its encoder ([ADR 0033](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0033-carry-content-parts-in-a-tool-result.md)).

### Added

- **Tool results made of content parts.** `llm_wire.tool_result_parts(call, parts)` answers a call with text, images and files, such as a screenshot or a PDF report. The parts stay inside the result of the call that produced them ([ADR 0033](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0033-carry-content-parts-in-a-tool-result.md)).
  - OpenAI sends them as `function_call_output` items and Anthropic as `tool_result` blocks, both in order. Google joins the text into the `functionResponse` response and sends the images and files as its `parts`, which Gemini 3 and later read.
  - `llm_wire.prepare` refuses the parts it refuses in a user message: an image URL on Anthropic and Google, and a document other than a PDF on Anthropic.
  - A result with no parts is sent as an empty text result. A text-only tool keeps `llm_wire.tool_result`, whose requests are unchanged.
  - Media are sent again with every later request of the conversation and count toward `limit.RequestBytes`, 1 MiB by default. Raise it with `llm_wire.with_limit`.
- **Content parts from bytes.** `message.inline_image(mime_type:, bytes:)` and `message.inline_file(mime_type:, file_name:, bytes:)` base64-encode the bytes, for user messages as well as tool results.

### Compatibility

- Messages stored by earlier versions decode unchanged. An earlier version cannot decode a stored `ToolResultParts`.
- The dependency ranges are unchanged.

## 0.6.1

This release accepts HTTP Gun 0.5. It has no code changes.

### Compatibility

- **Accepts `http_gun >= 0.4.0 and < 0.6.0`** (was `>= 0.4.0 and < 0.5.0`). The other ranges are unchanged.

## 0.6.0

This release requires JSON Blueprint 4 and builds without deprecation warnings on current versions of `gleam_stdlib`. LLM Wire's own API is unchanged.

### Breaking

- **Requires `json_blueprint >= 4.0.0 and < 5.0.0`** (was `>= 3.0.0 and < 4.0.0`). An application that uses JSON Blueprint directly moves to 4.0 with this release; read its own guide. The other ranges are unchanged.

### Fixed

- **No deprecation warnings from `gleam_stdlib` 1.3.** LLM Wire called `string.byte_size`, which 1.3 deprecates, so an application that built its dependencies with `--warnings-as-errors` could not build. Sizes are measured the same way as before, in UTF-8 bytes.

### Documentation

- The README maps each call result to done, failed or uncertain, for a caller that records attempts at an outside effect.

## 0.5.1

This release fixes Anthropic tool rounds after earlier content changed. It has no breaking changes.

### Fixed

- **An Anthropic tool turn no longer sends thinking that Anthropic refuses after earlier content changed.** Anthropic binds a thinking block's signature to the content before it, and answered a request whose earlier content had changed, such as a tool result the application shortened after the turn, with 400 "Invalid `signature` in `thinking` block. The block is bound to a different conversation." A turn's replay data now records the digest of the system text and messages it answered, cache marks left out. When the content before the turn differs in a later request, the turn is sent without its thinking and redacted thinking blocks and keeps its text and calls ([ADR 0032](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0032-leave-out-anthropic-thinking-whose-prefix-changed.md)).
  - Replay data stored by 0.5.0 and earlier has no digest and sends its blocks as before. The turn codec is unchanged.

## 0.5.0

This is a breaking release. The [migration guide](https://github.com/gleam-dream/llm_wire/blob/main/docs/MIGRATION.md) gives before and after code for each change.

### Breaking

- **`provider.Request` gains `cache_breakpoints: List(cache.CacheBreakpoint)`.** A custom adapter that builds `provider.Request` or matches it without `..` stops compiling; one that reads fields by label is unaffected ([ADR 0031](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0031-mark-prompt-cache-breakpoints-on-the-request.md)).

### Added

- **Prompt-cache breakpoints.** `llm_wire.with_cache_breakpoints(request, breakpoints)` sets a list of `cache.CacheBreakpoint(after:, ttl:)`, with `cache.CacheTtl` `FiveMinutes` or `OneHour`, and `llm_wire.cache_breakpoints` reads it. A breakpoint's prefix covers the tools, the system prompt and the first `after` messages; `after: 0` ends it after the system prompt and the tools ([ADR 0031](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0031-mark-prompt-cache-breakpoints-on-the-request.md)).
  - Anthropic marks the last block of each prefix with `"cache_control": {"type": "ephemeral"}`, or `{"type": "ephemeral", "ttl": "1h"}` for `OneHour`. `after: 0` marks the system prompt, sent as a list of one text block while marked, or the last tool when there is no system text. A message sent as a string becomes one marked text block.
  - OpenAI and Google leave breakpoints out: their request bytes are the same with and without them. Breakpoints are an output-neutral hint, the one exception to refusing what a provider cannot carry.
  - `llm_wire.prepare` refuses an invalid list on every provider with `error.InvalidRequest(error.InvalidCacheBreakpoint(problem))`: `TooManyBreakpoints` (more than 4), `BreakpointOutOfRange`, `DuplicateBreakpoint` (two that cover the same messages, system messages aside), `BreakpointsNotAscending`, `OneHourAfterFiveMinutes` and `NothingToCache` (an empty prefix). On Anthropic, `UnmarkableBlock` refuses a prefix that ends on an empty text block, a thinking block or a replayed block of an unknown type.
  - The cache reads and writes a breakpoint produces were already in `message.Usage` (0.4.0).

### Compatibility

- **The dependency ranges are unchanged:** `http_gun >= 0.4.0 and < 0.5.0`, `sinal >= 0.2.0 and < 0.4.0` and `json_blueprint >= 3.0.0 and < 4.0.0`.
- Fabric's requirement for 0.4 does not admit this release. Fabric widens it to adopt breakpoints.

## 0.4.0

This is a breaking release. The [migration guide](https://github.com/gleam-dream/llm_wire/blob/main/docs/MIGRATION.md) gives before and after code for each change, ordered by how many applications it affects.

### Breaking

- **`message.Usage` gains `cache_read_tokens: Option(Int)` and `cache_write_tokens: Option(Int)`.** Every construction of `message.Usage(...)` that does not name the new fields stops compiling, positional or labelled, and so does a pattern that lists the fields without `..`. Code that reads fields by label, or matches with `..`, is unaffected ([ADR 0028](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0028-count-cached-tokens-as-input.md)).
- **`input_tokens` counts every input token, cached ones included, on every built-in provider.** OpenAI and Google already counted cached input there. Anthropic reported only uncached input; its `input_tokens` now adds the cache reads and cache writes, and its `total_tokens` is that input plus output. An Anthropic call with prompt caching reports a larger input than before, so budgets and dashboards built on Anthropic input change in value ([ADR 0028](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0028-count-cached-tokens-as-input.md)).
- **Classification checks the state on every wire, not only TypeSafe.** `classify.prepare` and `classify.receipt_codec` admit only text, object or array state, without duplicate object keys and nested at most 128 levels; other state fails preparation with `InvalidClassificationContent`. A custom wire's encoder receives the state as the shared JSON parser reads it, not the caller's original value. A stored custom-wire receipt whose state is null, a number or a boolean, holds a duplicate key, or nests deeper than 128 no longer decodes. TypeSafe callers see no change.

### Added

- **Cache counts from each provider.** `cache_read_tokens` comes from OpenAI's `input_tokens_details.cached_tokens`, Google's `cachedContentTokenCount` and Anthropic's `cache_read_input_tokens`; `cache_write_tokens` from Anthropic's `cache_creation_input_tokens`. OpenAI and Google report no writes, so theirs is always `None`. A field the provider sends as zero is `Some(0)`; an absent one is `None`.
- **`testing.with_usage` lowers the cache counts into each provider's wire.** On Anthropic the scripted input is sent as uncached input with the cache parts beside it, so `testing.events_for` panics on Anthropic usage whose cache reads and writes exceed its input tokens.

### Changed

- **`llm_wire.advise` reads the structured details of a Google `RESOURCE_EXHAUSTED` error status** ([ADR 0029](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0029-classify-an-exhausted-google-quota.md)).
  - A `QuotaFailure` violation whose `quotaId` names a per-day window (`PerDay`) gives `WillNotHelpUnchanged` with `Backoff`, even when the response carried `Retry-After`: waiting within a call's budget does not refill the quota. A free-tier model with a zero quota names such a window and is no longer retried by a caller that follows the advice.
  - Any other Google quota overrun stays `MayHelp`. Without a `Retry-After`, its `RetryInfo` delay (such as `"27s"`) is the `ProviderDelay`, where it was `Backoff`. A scheduler that snoozes on a provider delay without spending an attempt must cap its snoozes.
  - A zero quota whose violations name only per-minute windows is still `MayHelp`, because Google omits a zero quota value from the body. An in-stream `RESOURCE_EXHAUSTED` error carries no body and keeps `MayHelp` with `Backoff`.
- **A failure the provider reports after one of its own hosted tools started has `sent: MaybeSent`, not `Completed`** ([ADR 0030](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0030-report-maybesent-only-after-a-provider-hosted-tool.md)). Hosted tools are Anthropic `server_tool_use` and OpenAI's `web_search_call`, `file_search_call`, `code_interpreter_call`, `image_generation_call` and `mcp_call` items; the provider runs them, so their effect may already have happened. Gemini recognises none. Application function calls never make a failure `MaybeSent`, other provider-reported failures stay `Completed`, and HTTP, timer and limit failures keep their own classification. `llm_wire.advise` is unchanged.
- **An Anthropic `message_delta` that restates the input or its cache counts replaces the counts from `message_start`.**

### Fixed

- **OpenAI and Anthropic ignore a usage report with a negative count**, input, output, total, thought or cache, as Google already did. The previous report, if any, stands.
- **Anthropic reports no usage from a `message_delta` whose input is unknown.** Without a valid `message_start` report, a delta with only an output count used to report an input of 0 that nobody measured.

### Compatibility

- **The dependency ranges are unchanged:** `http_gun >= 0.4.0 and < 0.5.0`, `sinal >= 0.2.0 and < 0.4.0` and `json_blueprint >= 3.0.0 and < 4.0.0`.
- Fabric's requirement `>= 0.3.0 and < 0.4.0` does not admit this release. Fabric widens it and adds the cache fields where it builds `message.Usage` or matches it positionally.

## 0.3.1

This release corrects the retry advice for one Anthropic error and accepts Sinal 0.3. No signature changes.

### Fixed

- **`llm_wire.advise` answers `WillNotHelpUnchanged` for an Anthropic 409 `conflict_error`, where it answered `Unknown`.** Anthropic's error reference says to resolve the conflict before retrying, so the unchanged request does not help. A caller that retries when the prospect is `Unknown` no longer retries this error; it changes the request, or stops. A scripted Anthropic 409 from `testing.http_status` carries `conflict_error` instead of `api_error`, so a test that matched on `api_error` there sees `conflict_error`.

### Compatibility

- **Accepts `sinal >= 0.2.0 and < 0.4.0`** (was `>= 0.2.0 and < 0.3.0`). Sinal 0.3.0 is breaking only for code that calls Erlang's `:telemetry` directly, and LLM Wire uses only the Sinal API that 0.2 and 0.3 share. An application gets Sinal 0.3 once every package it depends on accepts it. The `http_gun` and `json_blueprint` ranges are unchanged.
- Fabric's requirement `>= 0.3.0 and < 0.4.0` admits this release.

## 0.3.0

This is a breaking release. The [migration guide](https://github.com/gleam-dream/llm_wire/blob/main/docs/MIGRATION.md) gives before and after code for each change, ordered by how many applications it affects.

### Breaking

- **Requires `http_gun >= 0.4.0 and < 0.5.0`, `sinal >= 0.2.0 and < 0.3.0` and `json_blueprint >= 3.0.0 and < 4.0.0`.** Each is a breaking release; read its own guide.
- **`llm_wire.with_call_timeout` and `classify.with_timeout` take a `Duration`, not a `Bound`.** The whole call is always finite ([ADR 0025](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0025-keep-the-whole-call-finite.md)).
- **`error.Status(status:, code:, message:, body:, retry_after:)` replaces `Status(code:, body:, retry_after:)`.** The HTTP status is the field `status`; `code` and `message` are the provider's own ([ADR 0023](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0023-carry-the-provider-error-code-on-an-error-status.md)). `llm_wire.advise` reads a known permanent code before the status.
- **`llm_wire.Outcome` and `telemetry.Outcome` gain `UnrecognizedStop`.** A stop reason this version does not know ends the call with it, not with a provider failure ([ADR 0022](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0022-end-an-unrecognized-stop-reason-with-its-own-outcome.md)).
- **`message.ProviderExtension(provider:, event_name:)` is now `message.UnrecognizedEvent(provider:, name:)`.** It also reports unknown block, delta and item types, which no longer fail the call.
- **`error.ThinkingInToolRound` is removed.** An Anthropic `NeedsTools` turn keeps its thinking, redacted thinking and unknown content blocks in `provider_data`, and the next request replays them unchanged ([ADR 0024](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0024-replay-anthropic-thinking-blocks-in-tool-rounds.md)).

### Added

- `provider.unrecognized_stop` and `testing.unrecognized_stop`.

### Changed

- An owner failure no longer ends the process that created the stream; it reaches the caller as a typed read error.
- A reader other than the creator that exits clears only its own read; only the creator's exit ends the call.
- Tool arguments, replay data and classification responses are parsed with JSON Blueprint's default limits (1 MiB, 128 levels); replay data and transcription responses allow 64 levels.
- Every HTTP Gun request is finite. Transcription runs under the client view's timeout, 30 seconds unless set.

### Fixed

- Anthropic: a stop sequence ends the message with an answer, and an unknown delta inside a redacted thinking block is skipped.
- Gemini: reading a tool argument with a large array or object takes time proportional to its size.

## 0.2.1

This release lets an application use OpenAI's Responses API with documents, codecs with optional fields, and responses OpenAI does not keep ([ADR 0021](docs/adr/0021-send-files-optional-answer-fields-and-unstored-responses.md)). No signature changes.

### Added

- **`message.InlineFilePart(mime_type:, file_name:, base64_data:)`, a stored file such as a PDF or a photo.** A document is sent as the provider's file:
  - **OpenAI:** `input_file` with `filename` and a base64 data URL in `file_data`.
  - **Google:** `inlineData`, as for an inline image. Gemini has no field for the file name.
  - **Anthropic:** a base64 `document` block titled with the file name. Only `application/pdf` is admitted as a document.
  - `message.to_json` and `message.decoder` store it as `{"type": "inline_file", ...}` in the existing `llm_wire.message.v1` format.
  - A file part with an image media type is sent as the provider's image, exactly as an `InlineImagePart`, so photos and PDFs can travel as one kind of part. No provider has a field for an image's name.
- **`error.FileTypeUnsupported(media_type:)`:** Anthropic refuses a file part that is neither a PDF nor an image during preparation. `error.describe_prepare_error` describes it.
- **`openai.with_store(options, store)` sends `"store": store` on every Responses request.** Without it the field is left out and OpenAI's default (stored for 30 days) applies, as before.

### Changed

- **OpenAI and Anthropic structured output admits optional fields.** A codec with `codec.optional_field`, at any depth (nested records, list items, union payloads), used to fail preparation with `error.UnsupportedSchema`. Such a field is now sent as required and nullable, which OpenAI's and Anthropic's strict mode demand. Google's schema is unchanged.
- **A `null` for an optional field is removed from the answer before it is decoded, on every provider.** Only a field whose own codec is not `nullable` (or `codec.value()`) loses its `null`; a nullable field keeps it.
  - `Answer.text` is the cleaned JSON when a member was removed: compact, with members in the codec's field order and exact numbers. Otherwise it is the provider's text unchanged.
  - `error.InvalidOutput.raw_output` is cleaned the same way when the text is JSON, so a correction turn can decode it with the same codec. Text that is not JSON stays as the provider sent it.
- **OpenAI function tools are sent with `"strict": false`.** Before, the field was absent and OpenAI normalized a tool schema into strict mode when it could. Now the caller's schema is used as given: optional arguments stay optional, and arguments reach the caller exactly as the model wrote them.

### Fixed

- **OpenAI tool calls no longer fail as "Duplicate tool block completion".** OpenAI streams `response.function_call_arguments.done` before `response.output_item.done` for every function call, and 0.2.0 treated both as the call's completion, so every real OpenAI tool call failed with a protocol error. The arguments event now only confirms the arguments, and the scripted OpenAI replies of `llm_wire/testing` send it as OpenAI does.

### Compatibility

- **Requires `json_blueprint` 2.2.0 or later** (was 2.1.1). An application still locked to 2.1.x must upgrade it with this release; 2.2.0 codecs copy at about their own size between processes.
- `message.Content` and `error.RequestProblem` each gain variants. Both are documented to gain variants and to be matched with a `_` arm; a `case` over either without one stops compiling. Fabric 0.4.0 and dash-crm have none.
- Fabric's requirement `>= 0.2.0 and < 0.3.0` admits this release.

### Who must change

- **dash-crm:**
  - Send stored originals, PDFs and photos alike, as `message.InlineFilePart` instead of `message.InlineImagePart` with `application/pdf`, which OpenAI refuses as an image.
  - Raise `limit.RequestBytes` with `llm_wire.with_limit` to fit the files it sends; the default is 1 MiB.
  - Add `openai.with_store(False)` to its OpenAI options.
  - Its agent codecs with optional fields now prepare on OpenAI, and `Answer.text` and `InvalidOutput.raw_output` decode with the same codec.
  - Its tools are sent non-strict on OpenAI, so optional arguments stay optional.

### Limits

- OpenAI's encrypted reasoning is not carried, by decision. Under `store: false`, a tool round replays its calls as new input without the earlier reasoning items, and the model loses that reasoning.

## 0.2.0

### Breaking

- **`message.Usage` gains `thought_tokens: Option(Int)`.** Every construction of `message.Usage(...)` that does not name the new field stops compiling, positional or labelled. Code that only reads fields by label, or matches with `..`, is unaffected. Add `thought_tokens: None` (or `, None` positionally) where you build a usage value, for example in a custom adapter's reducer or in a test that passes one to `testing.with_usage`.
- **`output_tokens` counts every generated token, thoughts included, on every built-in provider.**
  - OpenAI and Anthropic already counted reasoning there.
  - Google's figure now adds `thoughtsTokenCount` to `candidatesTokenCount`, so Gemini output counts grow.
  - `thought_tokens` holds the provider's thought count where it reports one.
  - Totals, budgets and dashboards built on Gemini `output_tokens` change in value, not in meaning: the value is now what the output limit bounds ([ADR 0020](docs/adr/0020-state-a-thinking-level-and-count-thought-tokens.md)).
- **`error.RequestProblem` gains `ThinkingUnsupported(problem: ThinkingProblem)`.** An exhaustive `case` over `RequestProblem` needs an arm for it. `error.describe_prepare_error` describes it.
- **`provider.Request` gains `thinking_level: Option(thinking.Level)`.** Custom adapters that read the request by label are unaffected. One that cannot carry a level should refuse it from `encode` rather than drop it.

### Added

- **`generation.with_thinking_level` and `llm_wire.with_thinking_level` set a `thinking.Level`.** The levels are Minimal, Low, Medium, High, ExtraHigh and Max. Each built-in provider writes the level in its own form:
  - **OpenAI:** `reasoning.effort`.
  - **Google:** `thinkingConfig.thinkingLevel`.
  - **Anthropic:** adaptive thinking with `output_config.effort`.
- **Preparation refuses a level the provider has no value for:** Google `Max` and Anthropic `Minimal`. It also refuses a level on Anthropic while the conversation's last assistant message contains a tool call.
- **Anthropic thinking blocks are read as reasoning progress.** Before this, an Anthropic response with a thinking block failed as a protocol error.

### Who must change

- **Fabric:**
  - Widen its `llm_wire` requirement (`>= 0.1.0 and < 0.2.0`, in the root and in the `app`, `decision` and `writing` consumers) to admit 0.2.0.
  - Add the new field where its tests build `message.Usage(...)`: `test/fabric/llm_test.gleam` and `test/fabric/graph_llm_test.gleam`.
  - Its source reads usage by label and compiles unchanged. Gemini output counts reaching `run.TokenUsage` now include thoughts.
- **dash-crm:**
  - Widen its `llm_wire` requirement (`>= 0.1.1 and < 0.2.0`) to admit 0.2.0.
  - Its source reads usage by label and formats prepare errors with `error.describe_prepare_error`, so it compiles unchanged.
  - Its Gemini output counts now include thoughts.
  - To bound thinking, set `llm_wire.with_thinking_level(thinking.Low)` and leave headroom in `with_max_tokens`. The limit counts thought and visible tokens together, and no level reserves a visible share.
