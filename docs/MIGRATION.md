# Migrating from LLM Wire 0.8 to 0.9

LLM Wire 0.9 is not released yet. This section describes what `main` changes.

| Change                                                                                                              | Who must act                                                                                                               |
| ------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------- |
| [A custom adapter's step says what one event showed](#a-custom-adapters-step-says-what-one-event-showed)            | Everyone who wrote an adapter with `llm_wire/provider`                                                                     |
| [`provider.Event` has no `id` and `retry`](#providerevent-has-no-id-and-retry)                                      | Custom adapters that read them                                                                                             |
| [An error reply that breaks off is a `Status`](#an-error-reply-that-breaks-off-is-a-status)                         | Code that reads `error.Status.body`, `Failure.sent`, `error.kind` or `error.name`, or retries only on `MayHelp`            |
| [The body limit of the HTTP client applies to every call](#the-body-limit-of-the-http-client-applies-to-every-call) | Everyone who calls `http_gun.with_body_limit`                                                                              |
| [A transcription has its own response limit](#a-transcription-has-its-own-response-limit)                           | Transcriptions with replies over 8 MiB; the compiler does not show it                                                      |
| [A transcription has its own timeout](#a-transcription-has-its-own-timeout)                                         | Transcriptions with a time set by `http_gun.with_timeout`; the compiler does not show it                                   |
| [`usage` comes first in every outcome](#usage-comes-first-in-every-outcome)                                         | Code that builds or matches an `llm_wire.Outcome` without naming the fields                                                |
| [A transcription returns its text and its usage](#a-transcription-returns-its-text-and-its-usage)                   | Everyone who calls `transcribe.run`                                                                                        |
| [A reply over the response limit is `LimitExceeded`](#a-reply-over-the-response-limit-is-limitexceeded)             | Code that reads the HTTP Gun kind `TooLarge` from a classification or transcription failure; the compiler does not show it |
| [A classification wire says what a refused reply cost](#a-classification-wire-says-what-a-refused-reply-cost)       | Everyone who wrote a wire with `classify.wire`                                                                             |
| [An expired timer is `TimedOut`](#an-expired-timer-is-timedout)                                                     | Code that matches or builds `error.DeadlineExceeded`, or reads `error.name`                                                |
| [A deadline of the HTTP client is `Http`](#a-deadline-of-the-http-client-is-http)                                   | Code that sets `http_gun.with_deadline` and matches `error.DeadlineExceeded`                                               |
| [A usage update is a running total](#a-usage-update-is-a-running-total)                                             | Code that adds `UsageUpdate` values together                                                                               |

## A custom adapter's step says what one event showed

**What changed.** `provider.reducer` takes a state, a function that reads an event, and `starts_hosted_tool`. The function that reads an event answers with one of three steps. There is no second function that is asked for the ending.

| The step returns                          | It means                                                                                        | `Failure.sent` |
| ----------------------------------------- | ----------------------------------------------------------------------------------------------- | -------------- |
| `provider.continue(state, progress)`      | the reply goes on                                                                               |                |
| `provider.end(terminal, usage, progress)` | the provider finished; with `provider.failed` or `provider.filtered`, it finished with an error | `Completed`    |
| `provider.reject(detail, progress)`       | the event is not acceptable, and the provider had not finished                                  | `MaybeSent`    |

`sent` is `MaybeSent` after `end` too when a hosted tool had started, or when the `progress` of that step exceeds a limit, such as a full queue.

`provider.text`, `tool_calls`, `output_limited`, `refused`, `unrecognized_stop` and `failed` take no usage; `provider.end` does. An adapter no longer builds an `error.Error`: it states what the provider sent, and each function makes one kind of error.

| The adapter calls                   | The call fails with                    | When                                                       |
| ----------------------------------- | -------------------------------------- | ---------------------------------------------------------- |
| `provider.failed(code, message)`    | `error.Provider(code, message)`        | the provider ended with an error                           |
| `provider.filtered(stage, reason)`  | `error.ContentFiltered(stage, reason)` | its safety system blocked the prompt or stopped the output |
| `provider.reject(detail, progress)` | `error.Protocol(detail)`               | the event breaks the protocol                              |

`starts_hosted_tool` is a function that says for each event whether it shows that the provider started a tool of its own. `provider.step`, `provider.terminal` and `provider.event` are gone.

**Why.** Usage could travel in two ways, and an ending could lose what an earlier event had shown. An adapter could also report an error that only LLM Wire can observe, such as a deadline that never passed or a cancellation that nobody made ([ADR 0035](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0035-let-a-step-state-what-its-event-showed.md)).

**What to do.** Merge the two functions into one, and drop the fields of the state that only remembered the ending:

```gleam
// Before: provider.reducer(State("", None, False), step, terminal)
fn step(state: State, event: provider.Event) {
  case event.event {
    Some("delta") ->
      Ok(#(State(..state, text: state.text <> event.data), [
        message.TextDelta("0", event.data),
      ]))
    Some("done") ->
      case read_usage(event.data) {
        Ok(usage) ->
          Ok(#(State(..state, usage: Some(usage), done: True), []))
        Error(Nil) -> Error(error.Protocol("done carries a token count"))
      }
    _ -> Ok(#(state, []))
  }
}

fn terminal(state: State) {
  case state.done {
    True -> Some(provider.text(state.text, state.usage))
    False -> None
  }
}

// After: provider.reducer("", step, starts_hosted_tool: fn(_) { False })
fn step(text: String, event: provider.Event) -> provider.Step(String) {
  case event.event {
    Some("delta") ->
      provider.continue(text <> event.data, [message.TextDelta("0", event.data)])
    Some("done") ->
      case read_usage(event.data) {
        Ok(usage) ->
          provider.end(provider.text(text), Some(usage), [])
        Error(Nil) ->
          provider.reject("done carries a token count", [])
      }
    _ -> provider.continue(text, [])
  }
}
```

An ending that is an error changes in the same way:

```gleam
// Before
Some(provider.failed(error.Provider(Some(code), message), usage))
Some(provider.failed(error.ContentFiltered(error.InOutput, reason), usage))

// After
provider.end(provider.failed(Some(code), message), usage, [])
provider.end(provider.filtered(error.InOutput, reason), usage, [])
```

If your adapter reported another error, such as `error.LimitExceeded` or `error.InvalidOutput`, choose between `failed`, when the provider reported it, and `reject`, when the adapter could not read the reply.

Two arguments ask for a fact that used to be easy to forget:

- **`usage`** is the final count. Pass `None` only when the provider sent none with its ending. The call then reports the last `UsageUpdate` before it. A report with a negative count is now ignored for a custom adapter too, as for the built-in ones, and the one before it stands.
- **`starts_hosted_tool`** is `fn(_) { False }` for a provider that runs no tools itself. Otherwise read the event, for example `fn(event) { event.event == Some("web_search") }`. LLM Wire asks about every event, also one that the step rejects.

**The compiler does not catch one thing:** `reject` where you mean `end(failed(..), ..)`, or the other way round. The first table shows what each says in `sent`.

Tests that called `provider.step` or `provider.terminal` run the adapter through a scripted client instead, with `llm_wire/testing`.

## `provider.Event` has no `id` and `retry`

**What changed.** The event a custom adapter's step receives has two fields, `event` and `data`. `id` and `retry` are gone. A frame that holds only an `id` line no longer reaches the step, so it no longer restarts the idle timer (`IdleGap`) either. A provider that keeps a quiet stream open with such frames alone can now run into that timer.

**Why.** The two fields tell a client how to reconnect to a stream. LLM Wire makes one attempt per call and never reconnects, so nothing used them.

**What to do.** Nothing, unless a custom adapter reads `event.id` or `event.retry`, or matches the event without `..`. Remove those reads. If your provider sends a value you need, read it from `event.data`.

## An error reply that breaks off is a `Status`

**What changed.** A provider can answer with an error status, and a deadline, a dropped connection or a size limit can then cut the body. The error was `DeadlineExceeded`, `Http` or `LimitExceeded`. It is now `error.Status`, with the status and the `Retry-After`. This holds for generation, classification and transcription.

The `body` of `error.Status` is no longer a `String`. It says how much there is:

| `body`                   | When                                      |
| ------------------------ | ----------------------------------------- |
| `error.WholeBody(text)`  | the whole body arrived                    |
| `error.CutBody(arrived)` | the body broke off; `arrived` can be `""` |

Classification and transcription read the body too, up to 64 KiB. It was always `""` there, and `code` and `message` were always `None`. The body can quote your request, so do not log it by default: `llm_wire.describe_failure` names the status and the code without it.

`Failure.sent` is `Completed` for every error status. It was `MaybeSent` when the body broke off. If your code holds a `MaybeSent` call as uncertain, it no longer holds a 401 or a 429 whose body was cut. A status does not prove that no work was done: a gateway can answer 504 for a request that the provider still processes. That was already so for a 504 whose body arrived whole.

**Why.** The status and the wait say what to do next, and they were lost ([ADR 0036](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0036-report-an-error-reply-from-its-head.md)).

**What to do.** Where your code reads the body, choose what to do with each form:

```gleam
// Before
error.Status(status:, body:, ..) -> refused(status, body)

// After
error.Status(status:, body: error.WholeBody(text), ..)
| error.Status(status:, body: error.CutBody(text), ..) -> refused(status, text)
```

A test that builds the error writes `error.Status(429, None, None, error.WholeBody("slow"), None)`.

Then decide what your code does with `Unknown`. For a 429 of OpenAI, Anthropic or Google whose body was cut, also before its first byte, `llm_wire.advise` now answers `Unknown`: the lost part may say that a quota is used up. This includes transcription. Only when the part that arrived is a complete error with a code that `advise` knows does that code decide. If you retry only on `MayHelp`, you stop retrying there. To go on as before, for a limited number of attempts:

```gleam
// Before
case advice.prospect {
  llm_wire.MayHelp -> retry_later(advice.delay)
  _ -> give_up()
}

// After
case advice.prospect {
  llm_wire.MayHelp -> retry_later(advice.delay)
  llm_wire.Unknown if attempts < 3 -> retry_later(advice.delay)
  _ -> give_up()
}
```

`error.kind` and `error.name` of such a failure change too, in logs and stored records.

In transcription, `advise` now also reads Google's code. A daily quota that is used up (`quota_exceeded`) is `WillNotHelpUnchanged`, where every 429 was `MayHelp`.

`error.Http` holds no response headers in any call type. Code that read `http_gun/error.headers` from a classification or transcription failure gets an empty list.

## The body limit of the HTTP client applies to every call

**What changed.** LLM Wire needs `http_gun >= 0.6.0 and < 0.7.0`. In HTTP Gun 0.6, `http_gun.with_body_limit` bounds every reply read through the client. Before, it bounded a transcription and was ignored without an error in generation. A generation stream that passes the limit before the provider ends the answer now fails with `error.LimitExceeded(limit.ResponseBodyBytes, limit_value, measured)`, where `limit_value` is the client's number ([ADR 0038](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0038-let-the-clients-body-limit-hold.md)).

**What to do.** The compiler shows each call, because `with_body_limit` no longer takes `http_gun.Fail` or `http_gun.Truncate`. At each one, look at which calls use that client:

```gleam
// Before: the limit was ignored in generation
let client = client |> http_gun.with_body_limit(1_048_576, http_gun.Fail)

// After: keep the limit away from long answers
let files = client |> http_gun.with_body_limit(1_048_576)
llm_wire.run(client, prepared)
```

A client that truncated long bodies made a transcription fail with `error.Protocol("truncated transcription response")`. That error is gone, and so is truncation.

## A transcription has its own response limit

**What changed.** LLM Wire reads the reply of a transcription itself, up to `transcribe.with_response_limit`, 8 MiB by default. The limit of the HTTP client still applies, and a reply must fit both. A larger reply fails with [`error.LimitExceeded`](#a-reply-over-the-response-limit-is-limitexceeded). HTTP Gun 0.6 has no `http_gun/config.with_max_response_body_bytes`.

**What to do.** Nothing when your limit is 8 MiB or less and set with `with_body_limit`. If you raised the limit above 8 MiB, or set it with `with_max_response_body_bytes`, set it here. **The compiler does not find it.**

```gleam
let config =
  transcribe.google(key) |> transcribe.with_response_limit(16_777_216)
```

The client's deadline, cancellation, trust and destinations apply as before.

## A transcription has its own timeout

**What changed.** `transcribe.with_timeout` bounds a transcription, 600 seconds by default. Before, the request timeout of the HTTP client did, 30 seconds unless `http_gun.with_timeout` set another. That timeout and the client's idle timeout no longer apply to a transcription, as in generation. An absolute deadline set with `http_gun.with_deadline` still does ([ADR 0040](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0040-give-a-transcription-its-own-timeout.md)).

**What to do.** Look at the client of each `transcribe.run`. **The compiler does not find it.** Without a change, a provider that does not answer now holds the caller for up to 600 seconds, where it was 30:

```gleam
// Before
let client = client |> http_gun.with_timeout(duration.seconds(90))

// After
let config =
  transcribe.google(key) |> transcribe.with_timeout(duration.seconds(90))
```

## `usage` comes first in every outcome

**What changed.** `usage` was the last field of `Answer`, `NeedsTools`, `OutputLimited`, `Refused` and `UnrecognizedStop`. It is the first. Gleam therefore reads `outcome.usage` whatever the ending is.

**What to do.** Nothing where you name the fields, as in `Answer(text:, usage:, ..)`. Where you do not, move the usage to the front. The compiler shows an outcome that you build. A pattern such as `Refused(reason, _)` still compiles alone, and `reason` is then the usage; the compiler reports it where you use `reason` as text. Name the fields there.

```gleam
// Before
llm_wire.Answer("Paris", "Paris", None)

// After
llm_wire.Answer(usage: None, output: "Paris", text: "Paris")
```

To record the cost of every call that ended without a failure:

```gleam
use outcome <- result.try(llm_wire.run(client, prepared))
record(outcome.usage)
```

A failure has its own `failure.usage`, as before.

## A transcription returns its text and its usage

**What changed.** `transcribe.run` returned `Ok(text)`. It returns `Ok(transcribe.Outcome(text:, usage:))`. `usage` is what Google counted, or `None` when the reply does not say. As in generation, the output tokens include the thought tokens. A failure has the usage too when the reply was refused, for example because it was `incomplete`.

**What to do.**

```gleam
// Before
use text <- result.try(transcribe.run(client, prepared))
save(text)

// After
use transcript <- result.try(transcribe.run(client, prepared))
save(transcript.text)
```

## A reply over the response limit is `LimitExceeded`

**What changed.** A classification or transcription reply that is larger than its response limit failed with `error.Http`, whose HTTP Gun kind was `TooLarge`. It fails with `error.LimitExceeded(limit.ResponseBodyBytes, limit_value, measured)`, as in generation. `Failure.sent` is still `MaybeSent`, and `llm_wire.advise` still answers `WillNotHelpUnchanged`. `error.kind` is `OverLimit`, where it was `Transport`, and `error.name` is `"limit_exceeded.response_body_bytes"`, where it was `"http.limit_exceeded.response_body_bytes"`.

HTTP Gun's other limits, such as the one on buffered bytes, are still `error.Http`. They belong to the client of the application.

**What to do.** **The compiler does not find this.** Search for code that reads `http_error.TooLarge` or `http_error.LimitExceeded` from a classification or transcription failure:

```gleam
// Before
error.Http(failure) ->
  case http_error.kind(failure) {
    http_error.TooLarge -> raise_the_limit()
    _ -> report(failure)
  }

// After
error.LimitExceeded(limit.ResponseBodyBytes, ..) -> raise_the_limit()
error.Http(failure) -> report(failure)
```

The limit is raised with `classify.with_response_limit` or `transcribe.with_response_limit`.

## A classification wire says what a refused reply cost

**What changed.** The decoder that you give to `classify.wire` returned `Result(classify.Decoded, error.Error)`. It returns `classify.Decoded`, built with `classify.decoded(model, answers, usage)` or with the new `classify.undecodable(detail, usage)`. A reply that your wire refuses always fails with `error.Protocol(detail)`.

**Why.** The provider charges for a reply that your wire then refuses. An `Error` had no place for the usage, so it was lost. The wire reads a reply that arrived, so an error such as a deadline or a cancellation is not its to report.

**What to do.** Read the usage first, and pass it on both paths:

```gleam
// Before
fn decode(raw: String) -> Result(classify.Decoded, error.Error) {
  use reply <- result.try(
    parse(raw) |> result.replace_error(error.Protocol("invalid reply")),
  )
  use answers <- result.map(
    read_answers(reply)
    |> result.replace_error(error.Protocol("invalid answers")),
  )
  classify.decoded(reply.model, answers, read_usage(reply))
}

// After
fn decode(raw: String) -> classify.Decoded {
  case parse(raw) {
    Error(_) -> classify.undecodable("invalid reply", None)
    Ok(reply) -> {
      let usage = read_usage(reply)
      case read_answers(reply) {
        Ok(answers) -> classify.decoded(reply.model, answers, usage)
        Error(_) -> classify.undecodable("invalid answers", usage)
      }
    }
  }
}
```

Pass `None` only when the reply does not say what it cost. Users of the built-in TypeSafe wire change nothing.

## An expired timer is `TimedOut`

**What changed.** `error.DeadlineExceeded(timeout)` is `error.TimedOut(timeout)`. It has the same meaning for a timer of the call: the whole call, the first token or the gap between events. `error.name` changes with it:

| Timer       | Before                          | After                   |
| ----------- | ------------------------------- | ----------------------- |
| whole call  | `deadline_exceeded.whole_call`  | `timed_out.whole_call`  |
| first token | `deadline_exceeded.first_token` | `timed_out.first_token` |
| idle gap    | `deadline_exceeded.idle_gap`    | `timed_out.idle_gap`    |

**Why.** HTTP Gun 0.6 uses `DeadlineExceeded` for a deadline after which no call through the same client succeeds. After a timer of the call, another call may succeed. One name had two meanings with opposite advice.

**What to do.** Rename it where the compiler stops, and read [the next section](#a-deadline-of-the-http-client-is-http) if you set a deadline on the HTTP client. Search dashboards, alerts and stored records for the old names, which the compiler does not see.

## A deadline of the HTTP client is `Http`

**What changed.** When a deadline that you set with `http_gun.with_deadline` ends a call, `Failure.error` is `error.Http(failure)`, and HTTP Gun's reason in it is `DeadlineExceeded`. `llm_wire.advise` answers `WillNotHelpUnchanged`. The error was `error.DeadlineExceeded(error.WholeCall)`, with the advice `MayHelp`. `error.name` changes from `deadline_exceeded.whole_call` to `http.deadline_exceeded`.

**Why.** Once that deadline has passed, every later call through the same client fails before it is sent. A timeout of LLM Wire is different: the next call has the whole time again.

**What to do.** Code that decides retries with `llm_wire.advise` needs no change, and stops once a call fails with this error. A call that the provider had already answered with an error status keeps `error.Status` when the deadline cuts off the body, so one more attempt can follow; it is refused before it is sent. If your code matches the error to recognise your own deadline, match the new one:

```gleam
// Before
error.DeadlineExceeded(error.WholeCall) -> out_of_time()

// After
error.TimedOut(error.WholeCall) -> the_call_was_too_slow()
error.Http(failure) ->
  case http_gun_error.reason(failure) {
    http_gun_error.DeadlineExceeded -> out_of_time()
    _ -> http_failure(failure)
  }
```

## A usage update is a running total

**What changed.** A read gets the newest `UsageUpdate`, and older ones that nobody had read are dropped. An update can come before text that arrived earlier. Anthropic sends one more, near the start, with the input tokens.

**What to do.** Take the last update; never add them together. The outcome carries the last one.

# Migrating from LLM Wire 0.7 to 0.8

LLM Wire 0.8.0 requires `json_blueprint >= 5.0.0 and < 6.0.0`. No signature of LLM Wire changes.

## A transcription deadline is `DeadlineExceeded`

**What changed.** When the deadline of a transcription passes, `Failure.error` is `error.DeadlineExceeded(error.WholeCall)`. When the call is cancelled, it is `error.Cancelled`. Both were `error.Http(_)`.

**Why.** Generation and classification already report these errors, so code that handled a deadline once missed it for transcription.

**What to do.** The compiler shows none of this. Search the code that handles a transcription failure for `error.Http(_)`. If it finds a timeout there, keep that arm and add the new one:

```gleam
// Before
error.Http(failure) if http_gun_error.kind(failure) == http_gun_error.TimedOut -> ask_again()

// After
error.DeadlineExceeded(_) -> ask_again()
error.Http(failure) if http_gun_error.kind(failure) == http_gun_error.TimedOut -> ask_again()
```

The old arm is still needed: a connect timeout and an idle timeout are still `error.Http(_)`, like every other HTTP failure. Code that looks for a cancellation in `error.Http(_)` matches `error.Cancelled` instead.

Names and kinds change too, in logs, stored records and code that reads them:

|                                   | Before                   | After                          |
| --------------------------------- | ------------------------ | ------------------------------ |
| `error.name` of a passed deadline | `http.deadline_exceeded` | `deadline_exceeded.whole_call` |
| `error.name` of a cancellation    | `http.cancelled`         | `cancelled`                    |
| `error.kind` of a cancellation    | `Transport`              | `Ended`                        |

**What is lost.** When the deadline passes while the response body is being read, the error no longer holds the response's status and headers. `llm_wire.advise` then cannot see a `Retry-After`: after a 429 with `Retry-After: 9` it gave `ProviderDelay` of 9 seconds, and now gives `Backoff`. In every other case the advice is the same. `Failure.sent` does not change.

## Tool arguments are the same JSON value

**What changed.** A tool receives the same JSON value that the model wrote, on every provider. The text of that value is not promised. Gemini's numbers passed through a float before; they are now exact, however long. An argument that Gemini sends as `20.0` can come back as `20` in `ToolCall.arguments_json`, and `-0` as `0`. An integer of more than 50 digits arrived as integer text and now arrives with an exponent, such as `1.2345e69`.

**What to do.** Nothing, if you read arguments with `tool.decode_arguments` or a Blueprint codec. If you compare the text of `arguments_json`, or store a hash of it, compare the value instead. If you parse the text yourself, accept a whole number in both forms:

```gleam
// Before
decode.at(["amount"], decode.float)

// After
decode.at(["amount"], decode.one_of(decode.float, [decode.map(decode.int, int.to_float)]))
```

`decode.int` does not read an integer of more than 50 digits any more, and a float does not hold it exactly. Read such a number with Blueprint's `codec.number()`.

**Going back to 0.7.0.** 0.7.0 refuses to replay a stored Gemini turn when it would write one of its numbers differently. That includes ordinary small numbers: this version writes `0.00001`, and 0.7.0 writes `1.0e-5`. `0.00015`, `1e-7` and `1e60` are refused too.

## Usage in every result

**What changed.** Every result and failure reports the usage of the event that ended the response or, when that event has none, the last `UsageUpdate` before it. `Failure.usage` was `None` when the usage arrived in the event that ended the response, or when the output did not decode after an earlier `UsageUpdate`. It was also `None` when an Anthropic call ended early, such as on a dropped connection or a deadline, when an OpenAI or Gemini event with readable usage was refused for another reason, and when the answers of a classification could be read but did not fit the questions. A successful result had `usage: None` when a custom adapter sent a `UsageUpdate` and then ended the response without usage.

**What to do.** Nothing, unless your code reads `usage: None` as "the call cost nothing" or adds the usage of `UsageUpdate` progress to the usage of the result. The result's usage is the last report, not an addition to it. When an Anthropic stream fails after `message_start`, the output count is what Anthropic had reported by then.

**What can still be lost.** The usage in an Anthropic `message_start` or `message_delta` that is itself refused, and in a TypeSafe reply whose answers cannot be parsed. `usage: None` therefore does not prove that a call was free.

# Migrating from LLM Wire 0.6 to 0.7

LLM Wire 0.7.0 breaks only code that matches `message.Message` without a `_` arm. Change the dependency to `llm_wire >= 0.7.0 and < 0.8.0` in `gleam.toml`, run `gleam deps update llm_wire` and commit `manifest.toml`. The dependency ranges are the same as in 0.6.1.

## A tool result can hold content parts

**What changed.** `message.Message` gains `ToolResultParts(call_id:, parts:)`, the result of a tool call made of text, images and files. `ToolResult` stays, and its requests are unchanged ([ADR 0033](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0033-carry-content-parts-in-a-tool-result.md)).

**What to do.** Add an arm where a `case` over `Message` has no `_` arm. A custom adapter that cannot carry parts refuses them from its encoder:

```gleam
message.ToolResultParts(..) ->
  Error(
    error.InvalidRequest(error.InvalidProviderData(
      "Acme takes text tool results only",
    )),
  )
```

To answer a call with an image, build the result from parts:

```gleam
llm_wire.tool_result_parts(call, [
  message.TextPart("clicked (412, 230)"),
  message.inline_image(mime_type: "image/png", bytes: png),
])
```

Images and files are sent again with every later request of the conversation. Raise `limit.RequestBytes`, 1 MiB by default, with `llm_wire.with_limit` when you send them. Deploy 0.7 everywhere that reads stored messages before anything stores a `ToolResultParts`, because earlier versions cannot decode one.

# Migrating from LLM Wire 0.5 to 0.6

LLM Wire's own API is unchanged. Change the dependency to `llm_wire >= 0.6.0 and < 0.7.0` in `gleam.toml`, run `gleam deps update llm_wire` and commit `manifest.toml`.

**What changed.** 0.6.0 requires `json_blueprint >= 4.0.0 and < 5.0.0`. 0.6.1 also accepts `http_gun` 0.5: its range is `>= 0.4.0 and < 0.6.0`.

**What to do.** An application that uses JSON Blueprint directly moves to 4.0 with this release; read the [JSON Blueprint migration guide](https://github.com/gleam-dream/json_blueprint/blob/main/docs/MIGRATION.md). Moving to HTTP Gun 0.5 is optional. HTTP Gun's migration guide does not cover that step yet; its breaking change, to `testing.Script`, is described in the [HTTP Gun changelog](https://github.com/gleam-dream/http_gun/blob/main/CHANGELOG.md).

# Migrating from LLM Wire 0.4 to 0.5

LLM Wire 0.5.0 is a breaking release. Change the dependency to `llm_wire >= 0.5.0 and < 0.6.0` in `gleam.toml`, run `gleam deps update llm_wire` and commit `manifest.toml`. The ranges of `http_gun`, `sinal` and `json_blueprint` are unchanged.

| Change                                                                                     | Who must act                                                           |
| ------------------------------------------------------------------------------------------ | ---------------------------------------------------------------------- |
| [`provider.Request` carries cache breakpoints](#providerrequest-carries-cache-breakpoints) | Custom adapters that build `provider.Request` or match it positionally |

## `provider.Request` carries cache breakpoints

**What changed.** A request can mark where its stable prefix ends with `llm_wire.with_cache_breakpoints`, and the admitted `provider.Request` a custom adapter encodes has one more field, `cache_breakpoints: List(cache.CacheBreakpoint)`. Anthropic sends each breakpoint as a `cache_control` mark; OpenAI and Google leave them out.

**Why.** Anthropic caches a prefix only up to a marked block, so an agent paid full input price for the same tools, system prompt and history every round ([ADR 0031](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0031-mark-prompt-cache-breakpoints-on-the-request.md)).

**What to do.** A custom adapter that reads `Request` fields by label needs no change. One that matches the record without `..` adds the field or `..`. An adapter whose provider has its own cache marks can send the breakpoints; one without may leave them out, as they never change the answer. Preparation has already refused an invalid list.

```gleam
// 0.4
let provider.Request(model, messages, _, _, _, _, _, _) = request

// 0.5
let provider.Request(model:, messages:, ..) = request
```

To use breakpoints, set them on the request. Each `after` counts messages; `after: 0` ends the prefix after the system prompt and tools:

```gleam
llm_wire.request(model, conversation)
|> llm_wire.with_tools(tools)
|> llm_wire.with_cache_breakpoints([
  cache.CacheBreakpoint(after: 0, ttl: cache.OneHour),
  cache.CacheBreakpoint(after: list.length(conversation), ttl: cache.FiveMinutes),
])
```

Positions must ascend, at most four are accepted, and a `OneHour` breakpoint must come before any `FiveMinutes` one; `prepare` refuses other lists with `error.InvalidCacheBreakpoint` on every provider.

# Migrating from LLM Wire 0.3 to 0.4

LLM Wire 0.4.0 is a breaking release. Change the dependency to `llm_wire >= 0.4.0 and < 0.5.0` in `gleam.toml`, run `gleam deps update llm_wire` and commit `manifest.toml`, then work through the sections below in order. The first ones affect most applications. The ranges of `http_gun`, `sinal` and `json_blueprint` are unchanged.

| Change                                                                                          | Who must act                                                                                   |
| ----------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| [`Usage` counts cached input](#usage-counts-cached-input)                                       | Code that builds `message.Usage` or matches it without `..`, and Anthropic budgets and pricing |
| [An exhausted Google quota will not help](#an-exhausted-google-quota-will-not-help)             | Code that follows `llm_wire.advise` on Gemini, and schedulers that snooze on a provider delay  |
| [A hosted tool makes a failure `MaybeSent`](#a-hosted-tool-makes-a-failure-maybesent)           | Code that reads `Failure.sent` with Anthropic server tools or OpenAI hosted tools              |
| [Classification checks the state on every wire](#classification-checks-the-state-on-every-wire) | Custom classification wires and their stored receipts                                          |
| [Other behaviour changes in 0.4](#other-behaviour-changes-in-04)                                | Applications that rely on the old behaviour                                                    |

## `Usage` counts cached input

**What changed.** `message.Usage` has two more fields, `cache_read_tokens: Option(Int)` and `cache_write_tokens: Option(Int)`: the parts of the input the provider reports as read from or written to its prompt cache, `None` when it reports none. OpenAI and Google report reads only. `input_tokens` now counts every input token, cached ones included, on every built-in provider. OpenAI and Google already did; Anthropic reported only uncached input and now adds its cache reads and writes, with `total_tokens` as input plus output.

**Why.** Each provider's count meant something different, and the cache counts were dropped, so an Anthropic call with prompt caching reported far fewer input tokens than it processed and no caller could see what caching saved ([ADR 0028](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0028-count-cached-tokens-as-input.md)).

**What to do.** Add the new fields wherever you build a usage value, for example in a custom adapter's reducer, in a custom classification wire's `classify.decoded`, or in a test that passes one to `testing.with_usage`. A pattern that lists the fields needs them too, or `..`.

```gleam
// 0.3
let usage = message.Usage(10, 5, 15, None)
let message.Usage(input, output, total, _) = usage
let scripted =
  message.Usage(
    input_tokens: 10,
    output_tokens: 5,
    total_tokens: 15,
    thought_tokens: None,
  )

// 0.4
let usage = message.Usage(10, 5, 15, None, None, None)
let message.Usage(input, output, total, ..) = usage
let scripted =
  message.Usage(
    input_tokens: 10,
    output_tokens: 5,
    total_tokens: 15,
    thought_tokens: None,
    cache_read_tokens: None,
    cache_write_tokens: None,
  )
```

Anthropic input counts grow for calls that use prompt caching. A budget on input tokens now counts cached input. Input no longer tracks cost on Anthropic, where a cache read costs about a tenth of an uncached token; to price a call, read the parts:

```gleam
let uncached =
  usage.input_tokens
  - option.unwrap(usage.cache_read_tokens, 0)
  - option.unwrap(usage.cache_write_tokens, 0)
```

On Anthropic, `testing.events_for` panics on usage whose cache reads and writes exceed its input tokens, because Anthropic's wire carries the uncached part.

## An exhausted Google quota will not help

**What changed.** For a Google error status with `RESOURCE_EXHAUSTED`, `llm_wire.advise` now reads the `QuotaFailure` and `RetryInfo` details of the error body.

- A violation whose `quotaId` names a per-day window (`PerDay`) gives `RetryAdvice(WillNotHelpUnchanged, Backoff)`, even when the response carried `Retry-After`. In 0.3 it was `MayHelp`.
- Any other quota overrun stays `MayHelp`. Without a `Retry-After`, its `RetryInfo` delay becomes `ProviderDelay`, where 0.3 answered `Backoff`.

**Why.** Google answers a passing per-minute rate and a quota that is spent, or zero, with the same 429 and code. A caller following the advice retried a free-tier model with a zero quota until its budget ran out ([ADR 0029](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0029-classify-an-exhausted-google-quota.md)).

**What to do.** A scheduler that maps `ProviderDelay` to a snooze without spending an attempt must cap its snoozes, as Gemini 429s now carry a provider delay and a quota that waiting never clears can name one. A caller that stops on `WillNotHelpUnchanged` needs no change.

```gleam
// 0.3
case llm_wire.advise(failure) {
  llm_wire.RetryAdvice(llm_wire.MayHelp, delay: llm_wire.ProviderDelay(wait)) ->
    snooze(wait)
  llm_wire.RetryAdvice(llm_wire.MayHelp, delay: llm_wire.Backoff) ->
    retry_with_backoff()
  llm_wire.RetryAdvice(_, _) -> give_up(llm_wire.describe_failure(failure))
}

// 0.4
case llm_wire.advise(failure) {
  llm_wire.RetryAdvice(llm_wire.MayHelp, delay: llm_wire.ProviderDelay(wait))
    if snoozes < max_snoozes
  -> snooze(wait)
  llm_wire.RetryAdvice(llm_wire.MayHelp, delay: _) -> retry_with_backoff()
  llm_wire.RetryAdvice(_, _) -> give_up(llm_wire.describe_failure(failure))
}
```

A zero quota whose violations name only per-minute windows is still `MayHelp`, because Google omits a zero quota value from the body; the snooze cap is what stops it. An in-stream `RESOURCE_EXHAUSTED` error has no body and keeps `MayHelp` with `Backoff`.

## A hosted tool makes a failure `MaybeSent`

**What changed.** A failure the provider reports in the stream after one of its own hosted tools started now has `sent: MaybeSent` instead of `Completed`. Hosted tools are Anthropic `server_tool_use` and OpenAI's `web_search_call`, `file_search_call`, `code_interpreter_call`, `image_generation_call` and `mcp_call` items. Gemini recognises none, so a Gemini provider-reported failure stays `Completed`.

**Why.** The provider runs a hosted tool itself, so its effect may already have happened when the response fails. Application function calls do not count: the application runs them, and only after a successful call ([ADR 0030](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0030-report-maybesent-only-after-a-provider-hosted-tool.md)).

**What to do.** Nothing changes at compile time. Treat such a failure as you treat any `MaybeSent` one: the call may have spent tokens, and the hosted tool, such as an MCP call, may have acted. `llm_wire.advise` is unchanged.

```gleam
case failure.sent {
  llm_wire.NotSent -> retry()
  // 0.4: also a provider-reported failure after a hosted tool started.
  llm_wire.MaybeSent -> check_hosted_effects_then_retry()
  llm_wire.Completed -> retry_if_advised()
}
```

## Classification checks the state on every wire

**What changed.** `classify.prepare` and `classify.receipt_codec` check the request state for every wire, not only TypeSafe. The state must be text, an object or an array, without duplicate object keys and nested at most 128 levels; other state fails preparation with `InvalidRequest(InvalidClassificationContent(..))`. A custom wire's encoder receives the state as the shared JSON parser reads it, not the caller's original value. TypeSafe callers see no change.

**What to do.** Send scalar state inside an object or as text. A custom wire's encoder no longer needs its own check for the state's kind.

```gleam
// 0.3: a custom wire received the boolean as given
classify.request(model, value.Bool(flagged), questions)

// 0.4
classify.request(model, value.Object([#("flagged", value.Bool(flagged))]), questions)
```

A stored custom-wire receipt whose state is null, a number or a boolean, holds a duplicate key, or nests deeper than 128 no longer decodes with `classify.receipt_codec`. If you still need such receipts, read them with 0.3 before you upgrade.

## Other behaviour changes in 0.4

- **OpenAI and Anthropic ignore a usage report with a negative count**, input, output, total, thought or cache, as Google already did. The previous report, if any, stands.
- **An Anthropic `message_delta` that restates the input or its cache counts replaces the counts from `message_start`.** A delta with only an output count, and no valid `message_start` report before it, no longer reports an input of 0.
- **An OpenAI response that sends `cached_tokens: 0` has `cache_read_tokens: Some(0)`.** An absent count is `None` on every provider.

# Migrating from LLM Wire 0.2 to 0.3

LLM Wire 0.3.0 is a breaking release. Change the dependency to `llm_wire >= 0.3.0 and < 0.4.0` in `gleam.toml`, then work through the sections below in order. The first ones affect most applications.

| Change                                                                                        | Who must act                                                             |
| --------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------ |
| [New dependency ranges](#new-dependency-ranges)                                               | Every application                                                        |
| [The whole-call timeout is a `Duration`](#the-whole-call-timeout-is-a-duration)               | Code that calls `with_call_timeout` or `classify.with_timeout`           |
| [`error.Status` carries the provider's code](#errorstatus-carries-the-providers-code)         | Code that matches or builds `error.Status`                               |
| [An unknown stop reason is an outcome](#an-unknown-stop-reason-is-an-outcome)                 | Code that matches `llm_wire.Outcome` or `telemetry.Outcome` exhaustively |
| [`ProviderExtension` is `UnrecognizedEvent`](#providerextension-is-unrecognizedevent)         | Code that matches `message.Progress`, and custom adapters                |
| [Thinking continues a tool round](#thinking-continues-a-tool-round)                           | Code that matches `ThinkingInToolRound`, or rebuilds assistant turns     |
| [Behaviour changes without a signature change](#behaviour-changes-without-a-signature-change) | Applications that rely on the old behaviour                              |

New in 0.3.0 and not breaking: `provider.unrecognized_stop` and `testing.unrecognized_stop`.

## New dependency ranges

**What changed.** LLM Wire 0.3.0 requires `http_gun >= 0.4.0 and < 0.5.0`, `sinal >= 0.2.0 and < 0.3.0` and `json_blueprint >= 3.0.0 and < 4.0.0`. Each of these releases is breaking on its own; read its migration guide too: [HTTP Gun](https://github.com/gleam-dream/http_gun/blob/main/docs/MIGRATION.md), [Sinal](https://github.com/gleam-dream/sinal/blob/main/docs/MIGRATION.md) and [JSON Blueprint](https://github.com/gleam-dream/json_blueprint/blob/main/docs/MIGRATION.md).

**What to do.** Update the ranges of the packages your application declares directly, usually `http_gun`, then run `gleam deps update llm_wire http_gun sinal json_blueprint` and commit `manifest.toml`.

**What this means for LLM Wire calls.**

- Every HTTP Gun request now has a finite timeout, 30 seconds unless the client view sets another. A generation call replaces it with its own whole-call budget, so streams still run for the budget (600 seconds by default). Classification also sets its own timeout. Transcription runs under the timeout of the client view you pass: set a longer one with `http_gun.with_timeout` for long audio.
- A Sinal handler is detached when the process that attached it exits. Attach `telemetry` observers from a long-lived process, such as a supervised actor, not from a request handler.
- Tool arguments, replay data and classification responses are parsed with JSON Blueprint's default limits: 1 MiB of text, nested at most 128 levels deep. Stored replay data and transcription responses are limited to 64 levels.

## The whole-call timeout is a `Duration`

**What changed.** `llm_wire.with_call_timeout` and `classify.with_timeout` take a `Duration` instead of a `Bound`. `Infinity` is no longer possible for the whole call. `with_first_token_timeout` and `with_idle_timeout` still take a `Bound` and still accept `Infinity`.

**Why.** HTTP Gun no longer has an unbounded request. An unbounded whole call would have fallen back to the client's 30 second default and cut long streams ([ADR 0025](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0025-keep-the-whole-call-finite.md)).

**What to do.** Drop the `After` wrapper. Replace `Infinity` with the longest time the application accepts for one call. `config` is an `llm_wire.Config` and `classify_config` a `classify.Config`; each setter takes its own configuration.

```gleam
// 0.2
let generation =
  config |> llm_wire.with_call_timeout(llm_wire.After(duration.minutes(5)))
let classification =
  classify_config |> classify.with_timeout(llm_wire.Infinity)

// 0.3
let generation = config |> llm_wire.with_call_timeout(duration.minutes(5))
let classification =
  classify_config |> classify.with_timeout(duration.minutes(30))
```

An absolute deadline set on the HTTP Gun client view remains a ceiling for the call.

## `error.Status` carries the provider's code

**What changed.** `error.Status(code:, body:, retry_after:)` is now `error.Status(status:, code:, message:, body:, retry_after:)`. The HTTP status moved to the field `status`. `code` and `message` are the provider's own error code and message, read from the error body, each `None` when the body does not carry it:

- OpenAI: `error.code`, or `error.type` when the code is null, such as `"insufficient_quota"`.
- Anthropic: `error.type`, such as `"overloaded_error"`.
- Google: `error.status`, such as `"RESOURCE_EXHAUSTED"`.

Classification and transcription keep no error body, so their `Status` has `code: None` and `message: None`.

**Why.** OpenAI answers both an exhausted quota and a rate limit with 429, and only the provider's code tells them apart ([ADR 0023](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0023-carry-the-provider-error-code-on-an-error-status.md)). The field `code` now means the provider's code here, as it does in `error.Provider(code, message)`.

**What to do.**

```gleam
// 0.2
case failure.error {
  error.Status(code: 429, ..) -> rate_limited()
  error.Status(code, body, _) -> other_status(code, body)
  _ -> other()
}

// 0.3
case failure.error {
  error.Status(code: Some("insufficient_quota"), ..) -> out_of_quota()
  error.Status(status: 429, ..) -> rate_limited()
  error.Status(status, _, _, body, _) -> other_status(status, body)
  _ -> other()
}
```

A value you construct, for example in a test, adds `code: None, message: None` or the provider's values.

`llm_wire.advise` now reads the provider's code before the status. A code that the table knows as permanent, such as OpenAI's `insufficient_quota` 429 or Anthropic's `invalid_request_error`, answers `WillNotHelpUnchanged`. `error.describe` adds the code to its line and never the message, because an authentication message can quote part of the key.

## An unknown stop reason is an outcome

**What changed.** `llm_wire.Outcome` has a new variant `UnrecognizedStop(reason:, partial_text:, partial_calls:, usage:)`, and `telemetry.Outcome` has `UnrecognizedStop` (`"unrecognized_stop"`). A stop reason that this version does not know now ends the call with `Ok(UnrecognizedStop(..))` instead of `Error(Failure(Provider(..)))`. This covers an OpenAI `response.incomplete` with a reason other than `max_output_tokens` and `content_filter`, a Gemini `OTHER`, and any unknown Anthropic or Gemini reason.

**Why.** Providers add stop reasons after a release. The text that arrived before an unknown reason is often usable, and only the application can decide whether it is an answer ([ADR 0022](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0022-end-an-unrecognized-stop-reason-with-its-own-outcome.md)).

**What to do.** Add an arm wherever either type is matched without a catch-all. An application that trusts only known reasons treats it as `OutputLimited`:

```gleam
case llm_wire.run(client, prepared) {
  Ok(llm_wire.Answer(output:, ..)) -> Ok(output)
  Ok(llm_wire.NeedsTools(..)) -> run_tools()
  Ok(llm_wire.OutputLimited(..)) -> Error("output limit reached")
  Ok(llm_wire.Refused(reason:, ..)) -> Error(reason)
  Ok(llm_wire.UnrecognizedStop(reason:, ..)) ->
    Error("stopped for an unknown reason: " <> reason)
  Error(failure) -> Error(llm_wire.describe_failure(failure))
}
```

The calls in `partial_calls` are not admitted against the tool catalog; check them before acting on them. A custom adapter ends such a response with `provider.unrecognized_stop`.

## `ProviderExtension` is `UnrecognizedEvent`

**What changed.** `message.ProviderExtension(provider:, event_name:)` is now `message.UnrecognizedEvent(provider:, name:)`. It now also reports a block, delta or item type that LLM Wire does not know inside a known event, named by the event and the type, such as `content_block_start:future_block`. Such a type used to fail the call with a protocol error; now the call goes on.

**What to do.** Rename the constructor and the `event_name` label. A custom adapter that returned `ProviderExtension` returns `UnrecognizedEvent`.

```gleam
// 0.2
message.ProviderExtension(provider:, event_name:) -> log(provider, event_name)

// 0.3
message.UnrecognizedEvent(provider:, name:) -> log(provider, name)
```

An unknown Anthropic content block left open at `message_stop` is now a protocol failure, like any other open block.

## Thinking continues a tool round

**What changed.** `error.ThinkingInToolRound` is removed from `error.ThinkingProblem`: preparation no longer refuses a thinking level while an Anthropic tool round continues. An Anthropic `NeedsTools` turn now keeps its thinking blocks, redacted thinking blocks and content blocks of an unknown type in `provider_data`, and the next request sends them back unchanged and in their original order ([ADR 0024](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0024-replay-anthropic-thinking-blocks-in-tool-rounds.md)).

**What to do.**

- Delete the `ThinkingInToolRound` arm.
- Append the returned `AssistantTurn` itself with `message.Assistant(turn)`, and store it with `message.turn_to_json` and `message.turn_decoder`. A turn rebuilt from its text and calls loses the thinking, and Anthropic then rejects or degrades the tool round.
- Replay data counts against `limit.ProviderMetadataBytes` (1 MiB by default). A turn with very long thinking can fail with `LimitExceeded(ProviderMetadataBytes)`; raise the limit with `llm_wire.with_limit` if that happens.

## Behaviour changes without a signature change

- **An owner failure no longer ends the process that created the stream.** Each call's owner process is monitored by its creator instead of linked to it. A custom reducer that raises, a crashed transport worker, or a `close` that kills an unresponsive owner now reaches the caller as a typed read error (`OwnerGone`, `StreamEnded`, or `Stopped` from `run` and `collect`), not as an exit signal. Code that trapped exits to survive this no longer needs to.
- **A reader that exits clears only its own read.** When a process other than the stream's creator exits while it waits in `next`, the call goes on and another holder of the handle can keep reading. Only the creator's exit ends the call.
- **From 0.3.1, an Anthropic 409 `conflict_error` is advised as `WillNotHelpUnchanged`.** `llm_wire.advise` answered `Unknown` for it in 0.3.0. A scripted Anthropic 409 from `testing.http_status` carries `conflict_error` instead of `api_error`.
- **Gemini tool arguments with large arrays or objects are read in time proportional to their size.** A single large argument event no longer holds the call's owner process, and with it the call's timers and `close`, for tens of seconds.
