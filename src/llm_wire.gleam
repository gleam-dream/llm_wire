//// Prepares, runs and streams LLM calls through an application-owned
//// `http_gun.Client`.
////
//// ```gleam
//// import gleam/io
//// import http_gun
//// import http_gun/config as http_config
//// import llm_wire
//// import llm_wire/openai
////
//// pub fn main() -> Nil {
////   let assert Ok(client) = http_gun.start(http_config.default())
////   let config = openai.new("sk-...") |> openai.config
////   let request = llm_wire.request("gpt-5", [llm_wire.user("Hello")])
////   let assert Ok(prepared) = llm_wire.prepare(config, request)
////   case llm_wire.run(client, prepared) {
////     Ok(llm_wire.Answer(text:, ..)) -> io.println(text)
////     Ok(_) -> io.println("no final answer")
////     Error(failure) -> io.println(llm_wire.describe_failure(failure))
////   }
////   http_gun.stop(client)
//// }
//// ```
////
//// `prepare` is pure: it checks the configuration, messages, tools and
//// schemas and encodes the request once, before any I/O. `run` executes it
//// to an `Outcome`; `stream` returns a `Stream` read with `next` until
//// `Done`. A prepared call can run again, for a retry. Structured output is
//// one more request step, `with_output(name, codec)`: the `Answer` then
//// holds the decoded value, and invalid output fails with
//// `error.InvalidOutput`, keeping the answer text.
////
//// The caller owns the conversation and the tool loop: on `NeedsTools`,
//// append the turn and one `tool_result` per call, and prepare the next
//// request. LLM Wire never retries; `advise(failure)` says whether another
//// attempt may help and how long to wait.
////
//// | Default | Value | Setter |
//// | --- | --- | --- |
//// | whole call, start to final event | 600 s | `with_call_timeout` |
//// | first token, start to first progress | 180 s | `with_first_token_timeout` |
//// | idle gap between provider events | 60 s, reset by every event | `with_idle_timeout` |
//// | byte and count bounds | see `llm_wire/limit` | `with_limit` |
//// | invalid tool calls | fail the response | `with_tool_call_checks` |
//// | plaintext `http://` | loopback addresses only | none: HTTP Gun's destination policy |
////
//// Each call's whole-call budget replaces the HTTP Gun client's request
//// timeout, 30 s unless the view sets another, and lifts its idle timeout.
//// The whole call is always finite, as every HTTP Gun request is; a long
//// generation chooses a long budget. An explicit absolute deadline on the
//// supplied client remains a ceiling: when it ends a call, the error is
//// `error.Http` with HTTP Gun's `DeadlineExceeded`, and `advise` answers
//// `WillNotHelpUnchanged`. The client's connect and pool timeouts,
//// destination policy and trust still apply.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/duration.{type Duration}
import http_gun
import http_gun/error as http_error
import json/blueprint/codec
import json/blueprint/contract
import llm_wire/cache.{type CacheBreakpoint}
import llm_wire/error.{type Error, type PrepareError}
import llm_wire/generation
import llm_wire/internal/adapter
import llm_wire/internal/api
import llm_wire/internal/call
import llm_wire/internal/config
import llm_wire/internal/google
import llm_wire/internal/http_client
import llm_wire/internal/limits
import llm_wire/internal/observe
import llm_wire/internal/one_line
import llm_wire/internal/owner
import llm_wire/internal/stream_types
import llm_wire/internal/tool_def
import llm_wire/limit.{type Limit}
import llm_wire/message.{
  type AssistantTurn, type Content, type Message, type Progress, type Provider,
  type ToolCall, type Usage,
}
import llm_wire/telemetry
import llm_wire/thinking
import llm_wire/tool.{type Tool, type ToolCallChecks, type ToolCallIssue}

/// A provider and its execution settings, built by `llm_wire/openai`,
/// `llm_wire/anthropic`, `llm_wire/google` or `llm_wire/provider`. It is
/// pure data, opens nothing, and never prints its API key.
pub type Config =
  config.Config

/// A request whose answer decodes to `o`: `String` for plain text, or the
/// type of the codec given to `with_output`.
pub type Request(o) =
  call.Request(o)

/// A request admitted and encoded for one configuration. Run it any number
/// of times.
pub type Prepared(o) =
  call.Prepared(o)

/// An executing call. Read it with `next` until `Done`; `close` ends it
/// early. Any process holding the stream may read it, one read at a time: a
/// read made while another waits returns `ConcurrentRead`. The call ends when
/// the process that started it exits.
pub type Stream(o) =
  call.Stream(o)

/// A first-token or idle-gap bound that may be lifted. `Infinity` must be
/// chosen explicitly. The whole call is always a finite `Duration`.
pub type Bound {
  After(Duration)
  Infinity
}

/// How a call ended without failing. Read fields by label.
///
/// Every ending has `usage`, so `outcome.usage` reads it without a `case`.
/// `usage` is the last usage the provider reported for the call: the one in
/// the event that ended the response or, when that event had none, the last
/// `UsageUpdate` before it. It is `None` when the provider reported none.
pub type Outcome(o) {
  /// The final answer. `output` is the text for a plain request, or the
  /// decoded value for a request built with `with_output`.
  Answer(usage: Option(Usage), output: o, text: String)
  /// The model asks for tool results. Append `message.Assistant(turn)` and
  /// one `tool_result` per call to the conversation. `issues` lists calls
  /// that failed admission under `tool.ReportInvalidToolCalls`.
  NeedsTools(
    usage: Option(Usage),
    turn: AssistantTurn,
    issues: List(ToolCallIssue),
  )
  /// The output token limit cut the answer.
  OutputLimited(
    usage: Option(Usage),
    partial_text: String,
    partial_calls: List(ToolCall),
  )
  /// The model declined in its own words: OpenAI's refusal content, or a
  /// custom provider's `provider.refused`. A provider's safety filter is not
  /// an outcome: the call fails with `error.ContentFiltered`.
  Refused(usage: Option(Usage), reason: String)
  /// The provider ended the response with a stop reason this version of LLM
  /// Wire does not know, such as one a provider added after this release.
  /// `reason` is the provider's own value, unchanged. `partial_text` and
  /// `partial_calls` are what arrived before it; the calls are not admitted
  /// against the tool catalog. Whether the text is a complete answer depends
  /// on what the reason means, which only the application can decide.
  UnrecognizedStop(
    usage: Option(Usage),
    reason: String,
    partial_text: String,
    partial_calls: List(ToolCall),
  )
}

/// One item of a stream.
pub type Event(o) {
  Progress(Progress)
  /// The call ended; the stream is finished.
  Done(Result(Outcome(o), Failure))
}

/// Whether the request reached the provider.
pub type Sent {
  /// Nothing reached the network; another attempt cannot repeat any work.
  NotSent
  /// The provider may have received the request and spent tokens on it.
  /// Every failure after one of the provider's own hosted tools started
  /// (Anthropic `server_tool_use`, or an OpenAI hosted tool item such as
  /// `web_search_call`) is also MaybeSent: that tool may already have had
  /// its effect.
  MaybeSent
  /// The provider answered, and LLM Wire saw no provider-hosted tool start.
  /// The answer was an error status, or a finished response with a reported
  /// error or with content that failed admission. Application tool calls in
  /// the failed response do not change this: the application runs them, and
  /// only after a successful call.
  ///
  /// An error status refuses the call, so it is `Completed` also when its body
  /// broke off (`error.CutBody`). It does not prove that no work was done: a
  /// gateway can answer 504 for a request that the provider still processes.
  ///
  /// LLM Wire has no option that turns a hosted tool on, and it does not see
  /// every one: not Anthropic's MCP connector (`mcp_tool_use`), Gemini's code
  /// execution and grounding, or a kind of tool it does not know. If your
  /// gateway or a custom adapter turns such a tool on, `Completed` does not
  /// say that none ran. A successful outcome never says that one ran, so
  /// asking again, for example after `OutputLimited`, can run it a second
  /// time.
  Completed
}

/// A failed call. Read fields by label; it may gain fields.
pub type Failure {
  Failure(
    error: Error,
    sent: Sent,
    /// Whether progress, such as text, had streamed before the failure.
    partial_output: Bool,
    provider: Provider,
    /// The last usage the provider reported, for token accounting. A failure
    /// can end the response before the final count, so read it as what was
    /// reported by then, not as the total: Anthropic's first report, for one,
    /// counts the whole input and almost none of the output.
    usage: Option(Usage),
  )
}

/// Why a read returned no event.
pub type ReadError {
  /// The stream already delivered `Done` or was closed.
  StreamEnded
  /// Another read of this stream is waiting.
  ConcurrentRead
  /// The call's owner process is gone.
  OwnerGone
  /// `next_within` waited its whole duration; the stream stays readable.
  TimedOut
}

pub type CloseOutcome {
  /// The call was running and is now cancelled.
  Closed
  /// The call had already ended.
  AlreadyEnded
}

/// Whether another attempt of the same prepared call may succeed.
pub type RetryProspect {
  /// The failure may be transient. Another attempt is not guaranteed to
  /// succeed, and `failure.sent` says whether the first one cost tokens.
  MayHelp
  /// The request, configuration, limits, account or cancellation must
  /// change first.
  WillNotHelpUnchanged
  /// The failure does not establish a prospect.
  Unknown
}

/// The retry decision for a failure and when to act on it. Read the fields
/// by label; it may gain fields.
pub type RetryAdvice {
  RetryAdvice(prospect: RetryProspect, delay: RetryDelay)
}

/// How long to wait before another attempt, and who chose the time. A
/// scheduler that distinguishes the two can snooze for a provider's delay
/// without counting an attempt, up to a cap of its own, and back off
/// otherwise.
pub type RetryDelay {
  /// The provider's own `Retry-After`, sent with an error status, or
  /// for a Google quota overrun the `RetryInfo` delay in its error body. A
  /// scheduler may map it to a snooze: the provider chose the time, so no
  /// attempt is spent. (Not a scheduler's "retry after": that spends one.) LLM
  /// Wire does not cap it: bound it before sleeping or scheduling, and cap
  /// the number of snoozes, since a provider can name a delay for a quota
  /// that waiting never clears. A date in the past is a zero delay.
  ProviderDelay(Duration)
  /// The provider named no delay: choose a backoff. Also the delay of every
  /// failure other than an error status, such as a timeout.
  Backoff
}

// --- configuration -----------------------------------------------------------

/// Send to another base URL, such as a compatible server or a proxy. The
/// endpoint is checked by `prepare`.
pub fn with_endpoint(config: Config, endpoint: String) -> Config {
  config.with_adapter(
    config,
    adapter.with_endpoint(config.adapter(config), endpoint),
  )
}

/// Set one byte or count bound; see `llm_wire/limit` for every bound and
/// its default.
pub fn with_limit(config: Config, which: Limit, value: Int) -> Config {
  config.with_limits(config, limits.set(config.limits(config), which, value))
}

/// Bound the whole call, from the start of execution to the final event.
/// Default `duration.seconds(600)`. The bound is always finite: it becomes
/// the HTTP request's own timeout, replacing the client's, so a stream or a
/// long generation is never cut by the client's shorter default.
pub fn with_call_timeout(config: Config, bound: Duration) -> Config {
  let timeouts = config.timeouts(config)
  config.with_timeouts(
    config,
    config.Timeouts(..timeouts, whole_call: whole_ms(bound)),
  )
}

/// The bound of the whole call that `config` holds. Read it to give one call
/// less time without giving it more: set the smaller of this and your own.
pub fn call_timeout(config: Config) -> Duration {
  duration.milliseconds(config.timeouts(config).whole_call)
}

/// Bound the wait from the start of execution to the first progress event,
/// covering admission, the response head and hidden reasoning. Default
/// `After(duration.seconds(180))`.
pub fn with_first_token_timeout(config: Config, bound: Bound) -> Config {
  let timeouts = config.timeouts(config)
  config.with_timeouts(
    config,
    config.Timeouts(..timeouts, first_token: to_ms(bound)),
  )
}

/// Bound the gap between provider events after the first progress event.
/// Every event resets it, tool-argument deltas and pings included. Default
/// `After(duration.seconds(60))`.
pub fn with_idle_timeout(config: Config, bound: Bound) -> Config {
  let timeouts = config.timeouts(config)
  config.with_timeouts(
    config,
    config.Timeouts(..timeouts, idle_gap: to_ms(bound)),
  )
}

/// Choose whether a call to an unknown tool or with invalid arguments fails
/// the response (the default) or is reported in `NeedsTools.issues`.
pub fn with_tool_call_checks(config: Config, checks: ToolCallChecks) -> Config {
  config.with_checks(config, checks)
}

fn to_ms(bound: Bound) -> Option(Int) {
  case bound {
    Infinity -> None
    After(span) -> Some(whole_ms(span))
  }
}

/// Whole milliseconds, rounding a remainder away from zero, so a positive
/// duration stays positive.
fn whole_ms(span: Duration) -> Int {
  let #(seconds, nanoseconds) = duration.to_seconds_and_nanoseconds(span)
  seconds * 1000 + { nanoseconds + 999_999 } / 1_000_000
}

// --- requests ----------------------------------------------------------------

/// A plain request: its `Answer.output` is the final text.
pub fn request(model: String, messages: List(Message)) -> Request(String) {
  call.request(
    model,
    messages,
    generation.default(),
    [],
    call.Output(format: None, decode: fn(text, _) { Ok(#(text, text)) }),
    [],
  )
}

/// Ask for structured output matching `codec`'s schema, named `name`. The
/// answer is validated and decoded; invalid output fails the call with
/// `error.InvalidOutput`. The codec must be a record at the root. OpenAI and
/// Anthropic take a strict schema: an optional field is sent as required and
/// nullable, and no pair, number range or `codec.value()` is admitted;
/// Gemini takes all of these. `prepare` refuses what the provider cannot
/// take with `error.UnsupportedSchema`.
///
/// For every provider, a `null` the model writes for an optional field
/// whose own codec is not `nullable` is removed before decoding, so it
/// decodes as absent. `Answer.text`, and `InvalidOutput.raw_output` when the
/// text is JSON, is then that cleaned JSON, which the same codec decodes
/// again; otherwise it is the model's text unchanged.
///
/// The call the owner and HTTP worker receive holds only the codec's
/// schema, so the codec is not copied to them. The codec itself stays in the
/// returned `Request`, in the `Prepared` that `prepare` builds from it and in
/// the `Stream`, whose decode functions hold it; the answer is decoded in the
/// process that reads it. Sending a `Request`, a `Prepared` or a `Stream` to
/// another process copies the codec, so build and prepare it where it is
/// used. Tool codecs differ: see `llm_wire/tool`.
pub fn with_output(
  request: Request(a),
  name: String,
  output: codec.Codec(o),
) -> Request(o) {
  let schema = codec.schema(output)
  let admitted =
    result.map(schema, fn(schema) { #(schema, contract.from_schema(schema)) })
  call.request(
    call.model(request),
    call.messages(request),
    call.settings(request),
    call.tools(request),
    call.Output(
      format: Some(#(
        name,
        result.replace_error(schema, "the output codec has no schema"),
      )),
      decode: fn(text, max_bytes) {
        case admitted {
          Ok(#(schema, output_contract)) ->
            tool_def.decode_output(
              output_contract,
              schema,
              output,
              text,
              max_bytes,
            )
          // `prepare` refuses a request whose codec has no usable schema.
          Error(_) ->
            codec.decode_json(output, text)
            |> result.map(fn(decoded) { #(decoded, text) })
            |> result.map_error(fn(e) { #(error.DecodeRejected(e), text) })
        }
      },
    ),
    call.cache_breakpoints(request),
  )
}

pub fn with_tools(request: Request(o), tools: List(Tool)) -> Request(o) {
  call.with_tools(request, tools)
}

/// Replace all generation controls while preserving model, messages, tools
/// and output. Later scalar setters override only their named control.
/// Applying generation.default clears explicit controls. Validation happens
/// in prepare, where the provider is known.
pub fn with_generation(
  request: Request(o),
  settings: generation.Settings,
) -> Request(o) {
  call.with_settings(request, settings)
}

/// Set the maximum output-token count; preparation requires a positive value.
pub fn with_max_tokens(request: Request(o), max: Int) -> Request(o) {
  with_generation(
    request,
    generation.with_max_tokens(call.settings(request), max),
  )
}

/// Set sampling temperature; preparation accepts values from zero to two.
pub fn with_temperature(request: Request(o), temperature: Float) -> Request(o) {
  with_generation(
    request,
    generation.with_temperature(call.settings(request), temperature),
  )
}

/// Set nucleus sampling probability; preparation accepts zero through one.
pub fn with_top_p(request: Request(o), top_p: Float) -> Request(o) {
  with_generation(request, generation.with_top_p(call.settings(request), top_p))
}

/// Set stop sequences; provider-specific admission remains in preparation.
pub fn with_stop_sequences(
  request: Request(o),
  sequences: List(String),
) -> Request(o) {
  with_generation(
    request,
    generation.with_stop_sequences(call.settings(request), sequences),
  )
}

/// Set how much the model may think; see `generation.with_thinking_level`.
pub fn with_thinking_level(
  request: Request(o),
  level: thinking.Level,
) -> Request(o) {
  with_generation(
    request,
    generation.with_thinking_level(call.settings(request), level),
  )
}

/// Set OpenAI's `prompt_cache_key`. Other built-in providers refuse it in
/// `llm_wire.prepare`.
pub fn with_openai_prompt_cache_key(
  request: Request(o),
  key: String,
) -> Request(o) {
  with_generation(
    request,
    generation.with_openai_prompt_cache_key(call.settings(request), key),
  )
}

/// Set Google's `cachedContent` reference. Other built-in providers refuse it
/// in `llm_wire.prepare`.
pub fn with_google_cached_content(
  request: Request(o),
  name: String,
) -> Request(o) {
  with_generation(
    request,
    generation.with_google_cached_content(call.settings(request), name),
  )
}

/// Mark where the stable prefix of the request ends, replacing any earlier
/// breakpoints; see `llm_wire/cache`. Anthropic caches each prefix it is
/// told to; OpenAI and Google leave breakpoints out. `prepare` checks the
/// list on every provider.
pub fn with_cache_breakpoints(
  request: Request(o),
  breakpoints: List(CacheBreakpoint),
) -> Request(o) {
  call.with_cache_breakpoints(request, breakpoints)
}

/// The request's cache breakpoints, in the order given.
pub fn cache_breakpoints(request: Request(o)) -> List(CacheBreakpoint) {
  call.cache_breakpoints(request)
}

/// The request's conversation.
pub fn messages(request: Request(o)) -> List(Message) {
  call.messages(request)
}

/// Append messages to the request's conversation.
pub fn append(request: Request(o), messages: List(Message)) -> Request(o) {
  call.with_messages(request, list.append(call.messages(request), messages))
}

pub fn model(request: Request(o)) -> String {
  call.model(request)
}

pub fn tools(request: Request(o)) -> List(Tool) {
  call.tools(request)
}

// --- messages ----------------------------------------------------------------

pub fn system(text: String) -> Message {
  message.System(text)
}

pub fn user(text: String) -> Message {
  message.User(text)
}

/// An assistant message the application wrote, without provider data.
pub fn assistant(text: String) -> Message {
  message.Assistant(message.AssistantTurn(
    provider: None,
    text:,
    calls: [],
    response_id: None,
    provider_data: None,
  ))
}

/// The result of `call`, for the request after a `NeedsTools` outcome.
pub fn tool_result(call: ToolCall, content: String) -> Message {
  message.ToolResult(call.id, content)
}

/// The result of `call` made of content parts, such as a screenshot tool's
/// text and the image the model should see:
///
/// ```gleam
/// llm_wire.tool_result_parts(call, [
///   message.TextPart("clicked (412, 230)"),
///   message.inline_image(mime_type: "image/png", bytes: png),
/// ])
/// ```
///
/// The parts are sent inside the call's result, never as a separate
/// message. OpenAI and Anthropic keep their order; Google keeps the order
/// of the text and the order of the media, but sends the two apart. A
/// result admits the parts the provider admits in a
/// user message and refuses the same ones during preparation:
///
/// - OpenAI sends text as `input_text`, images as `input_image` (inline or
///   by URL) and files as `input_file`.
/// - Anthropic sends `text`, `image` and `document` blocks; a document is
///   `application/pdf` only, and an image URL is refused. The results of
///   Anthropic's computer-use and browser-use toolsets take only text and
///   images; the provider refuses a document there.
/// - Google joins the text parts with line breaks into the function
///   response (a JSON object stays an object, other text is wrapped as
///   `{"output": text}`, empty when there is no text) and sends images and
///   files as its inline data parts, which Gemini 3 and later read; an image
///   URL is refused, and the provider refuses a media type it does not take.
///
/// The parts are built in `llm_wire/message`: `TextPart`, and
/// `message.inline_image` and `message.inline_file` from bytes. A result of
/// text alone is `tool_result`; the same text as one `TextPart` here is a
/// different message, sent as an array where OpenAI takes a string. A
/// result with no parts is sent as `tool_result(call, "")`.
pub fn tool_result_parts(call: ToolCall, parts: List(Content)) -> Message {
  message.ToolResultParts(call.id, parts)
}

// --- execution ---------------------------------------------------------------

/// Admit and encode `request` for `config`, without I/O.
pub fn prepare(
  config: Config,
  request: Request(o),
) -> Result(Prepared(o), PrepareError) {
  case config.validate_timeouts(config.timeouts(config)) {
    Error(problem) -> Error(problem)
    Ok(Nil) -> {
      let output = case call.output(request).format {
        None -> Ok(None)
        Some(#(name, Ok(schema))) -> Ok(Some(#(name, schema)))
        Some(#(_, Error(reason))) ->
          Error(error.UnsupportedSchema(error.Output, reason))
      }
      case output {
        Error(problem) -> Error(problem)
        Ok(output) ->
          case
            api.prepare(
              config.adapter(config),
              call.view(request),
              call.tools(request),
              output,
              config.limits(config),
            )
          {
            Error(problem) -> Error(problem)
            Ok(prepared) ->
              Ok(call.prepared(prepared, config, call.output(request).decode))
          }
      }
    }
  }
}

/// The JSON body `prepared` sends, for logs and tests. It never contains
/// headers or credentials.
pub fn request_json(prepared: Prepared(o)) -> String {
  api.request_json(call.prepared_call(prepared))
}

/// Execute the call and wait for its outcome.
pub fn run(
  client: http_gun.Client,
  prepared: Prepared(o),
) -> Result(Outcome(o), Failure) {
  case stream(client, prepared) {
    Ok(started) -> collect(started)
    Error(failure) -> Error(failure)
  }
}

/// Start the call. The calling process owns the stream: if it exits, the
/// call is cancelled and its HTTP stream released.
pub fn stream(
  client: http_gun.Client,
  prepared: Prepared(o),
) -> Result(Stream(o), Failure) {
  let admitted = call.prepared_call(prepared)
  let provider = api.provider(admitted)
  let context =
    observe.Context(
      call: observe.new_call_id(),
      correlation: http_gun.correlation(client),
      provider: message.provider_name(provider),
    )
  observe.emit(context, telemetry.Started, telemetry.Accepted)
  let config = call.prepared_config(prepared)
  let setup =
    owner.Setup(
      context:,
      reducer: adapter.new_reducer(
        api.adapter(admitted),
        config.limits(config),
        api.binding(admitted),
      ),
      limits: config.limits(config),
      timeouts: config.timeouts(config),
      tools: api.tools(admitted),
      checks: config.checks(config),
    )
  let max_bytes =
    int.min(
      config.limits(config).text_bytes_per_block_limit,
      config.limits(config).total_text_bytes_limit,
    )
  let decode = call.prepared_decode(prepared)
  case http_client.open(client, admitted, setup) {
    Ok(source) ->
      Ok(call.stream(source, provider, fn(text) { decode(text, max_bytes) }))
    Error(Nil) -> Error(Failure(error.Stopped, NotSent, False, provider, None))
  }
}

/// Wait for the stream's next event. The call's timers bound the wait.
pub fn next(stream: Stream(o)) -> Result(Event(o), ReadError) {
  read(stream, None)
}

/// Wait at most `wait` for the next event. `TimedOut` leaves the stream
/// readable.
pub fn next_within(
  stream: Stream(o),
  wait: Duration,
) -> Result(Event(o), ReadError) {
  let ms = case to_ms(After(wait)) {
    Some(ms) if ms > 0 -> ms
    _ -> 0
  }
  read(stream, Some(ms))
}

fn read(stream: Stream(o), wait: Option(Int)) -> Result(Event(o), ReadError) {
  case owner.next(call.source(stream), wait) {
    Ok(stream_types.NextProgress(progress)) -> Ok(Progress(progress))
    Ok(stream_types.StreamTerminal(terminal, observed)) ->
      Ok(Done(outcome(stream, terminal, observed)))
    Error(stream_types.StreamClosed) -> Error(StreamEnded)
    Error(stream_types.ConcurrentReadConflict) -> Error(ConcurrentRead)
    Error(stream_types.OwnerUnavailable) -> Error(OwnerGone)
    Error(stream_types.ReadTimeout) -> Error(TimedOut)
  }
}

fn outcome(
  stream: Stream(o),
  terminal: stream_types.TerminalOutcome,
  observed: stream_types.Observed,
) -> Result(Outcome(o), Failure) {
  let provider = call.provider(stream)
  let turn = fn(text, calls, response_id, provider_data) {
    message.AssistantTurn(
      provider: Some(provider),
      text:,
      calls:,
      response_id:,
      provider_data:,
    )
  }
  case terminal {
    stream_types.StreamFinished(stream_types.CompletedText(text)) ->
      case call.decode(stream, text) {
        Ok(#(output, text)) -> Ok(Answer(usage: observed.usage, output:, text:))
        Error(#(problem, text)) ->
          Error(failure(
            error.InvalidOutput(text, problem),
            stream_types.ResponseCompleted,
            observed,
            provider,
          ))
      }
    stream_types.StreamFinished(stream_types.CompletedToolCalls(
      text,
      calls,
      response_id,
      provider_data,
      issues,
    )) ->
      Ok(NeedsTools(
        observed.usage,
        turn(text, calls, response_id, provider_data),
        issues,
      ))
    stream_types.StreamFinished(stream_types.OutputLimited(text, calls)) ->
      Ok(OutputLimited(observed.usage, text, calls))
    stream_types.StreamFinished(stream_types.Refused(reason)) ->
      Ok(Refused(observed.usage, reason))
    stream_types.StreamFinished(stream_types.UnrecognizedStop(
      reason,
      text,
      calls,
    )) -> Ok(UnrecognizedStop(observed.usage, reason, text, calls))
    stream_types.StreamFailed(problem, delivery) ->
      Error(failure(problem, delivery, observed, provider))
    stream_types.StreamCancelledLocally ->
      Error(failure(
        error.Cancelled,
        stream_types.MayHaveReachedProvider,
        observed,
        provider,
      ))
  }
}

/// The failure of a call, from what was observed during it. A tool that the
/// provider ran leaves its effect unknown, however far the reply got.
@internal
pub fn failure(
  problem: error.Error,
  delivery: stream_types.Delivery,
  observed: stream_types.Observed,
  provider: message.Provider,
) -> Failure {
  Failure(
    error: problem,
    sent: case observed.hosted_tool, delivery {
      False, stream_types.NoRequestSent -> NotSent
      False, stream_types.ResponseCompleted -> Completed
      False, stream_types.MayHaveReachedProvider | True, _ -> MaybeSent
    },
    partial_output: observed.output_started,
    provider:,
    usage: observed.usage,
  )
}

/// Read the stream to its outcome, discarding progress.
pub fn collect(stream: Stream(o)) -> Result(Outcome(o), Failure) {
  // When the owner is gone, what it had observed is too: output may have
  // started, and only the counts read here are known.
  collect_from(
    stream,
    stream_types.Observed(..stream_types.nothing_observed, output_started: True),
  )
}

fn collect_from(
  stream: Stream(o),
  observed: stream_types.Observed,
) -> Result(Outcome(o), Failure) {
  case next(stream) {
    Ok(Progress(progress)) ->
      collect_from(stream, stream_types.with_counts(observed, [progress]))
    Ok(Done(result)) -> result
    Error(_) ->
      Error(failure(
        error.Stopped,
        stream_types.MayHaveReachedProvider,
        observed,
        call.provider(stream),
      ))
  }
}

/// End the call early. Safe to call more than once.
///
/// It does not say what the call cost. The last `message.UsageUpdate` you read
/// is the newest count you get; counts that arrived after it are lost, and the
/// provider may charge for more. That one of the provider's own tools started,
/// or the status of an error reply, is lost too.
pub fn close(stream: Stream(o)) -> CloseOutcome {
  case owner.close(call.source(stream)) {
    stream_types.ConsumerClosed -> Closed
    stream_types.AlreadyTerminal -> AlreadyEnded
  }
}

// --- failures ----------------------------------------------------------------

/// A one-line description of a failure for logs.
pub fn describe_failure(failure: Failure) -> String {
  error.describe(failure.error)
  <> " ("
  <> one_line.from(message.provider_name(failure.provider))
  <> ", "
  <> case failure.sent {
    NotSent -> "not sent"
    MaybeSent -> "maybe sent"
    Completed -> "completed"
  }
  <> ")"
}

/// Decide whether another attempt may help, from the failure alone.
///
/// HTTP Gun failures are classified by their `Kind`: unavailable, network
/// and timeout failures may help; refused destinations, invalid requests
/// and limits will not, nor will a provider's content filter
/// (`error.ContentFiltered`): the prompt must change. HTTP statuses 408,
/// 429, 500, 502, 503 and 504 (and Anthropic's 529) may help. Provider error
/// codes are matched exactly per provider, in a stream error and in an error
/// status's `code`, where a known code decides before the status: OpenAI's
/// `insufficient_quota` 429 will not help. A 429 whose body was cut
/// (`error.CutBody`) and that shows no known code is `Unknown`: it may be a
/// passing limit or a used-up quota. A Google `RESOURCE_EXHAUSTED` status whose `QuotaFailure`
/// details name a per-day quota will not help unchanged, with `Backoff`;
/// other quota overruns may help. Prose is never parsed. The `delay` is
/// `ProviderDelay` when the provider sent a readable `Retry-After` (delay
/// seconds or an HTTP date), or, for a Google quota overrun that may help,
/// a `RetryInfo` delay, and `Backoff` otherwise. An exhausted Google quota
/// is always `Backoff`, even with a `Retry-After`: waiting does not clear
/// it. In transcription Google names it `quota_exceeded`. LLM Wire never
/// retries by itself.
///
/// The advice does not look at `failure.sent`. A `MaybeSent` call may have
/// spent tokens, and one of the provider's own tools may have had its effect,
/// so another attempt can do both again. Decide that first:
///
/// ```gleam
/// case failure.sent, llm_wire.advise(failure) {
///   MaybeSent, _ if !may_repeat -> give_up(llm_wire.describe_failure(failure))
///   _, RetryAdvice(MayHelp, delay: ProviderDelay(wait)) if snoozes < max_snoozes ->
///     snooze(wait)
///   _, RetryAdvice(MayHelp, delay: _) -> retry_with_backoff()
///   _, RetryAdvice(_, _) -> give_up(llm_wire.describe_failure(failure))
/// }
/// ```
pub fn advise(failure: Failure) -> RetryAdvice {
  case failure.error {
    error.Http(http_failure) ->
      // Whether another attempt can succeed. Whether it may repeat an effect
      // is the caller's question, answered from `sent`.
      RetryAdvice(
        case http_error.is_retryable(http_failure, idempotent: True) {
          True -> MayHelp
          False -> WillNotHelpUnchanged
        },
        Backoff,
      )
    // The provider's code is more specific than the status: OpenAI answers
    // an exhausted quota and a rate limit both with 429.
    // Google answers every quota overrun with RESOURCE_EXHAUSTED; its
    // structured details tell a per-day quota from a passing rate, and its
    // RetryInfo delay stands in for Retry-After (ADR 0029). An exhausted
    // quota is not worth waiting for, so its delay is not passed on.
    error.Status(_, Some("RESOURCE_EXHAUSTED"), _, error.WholeBody(body), after)
      | error.Status(
        _,
        Some("RESOURCE_EXHAUSTED"),
        _,
        error.CutBody(body),
        after,
      )
      if failure.provider == message.Google
    -> {
      let details = google.quota_details(body)
      case details.exhausted {
        True -> RetryAdvice(WillNotHelpUnchanged, Backoff)
        False ->
          RetryAdvice(MayHelp, delay(option.or(after, details.retry_delay)))
      }
    }
    // The Interactions API, which transcription calls, has a code for it.
    error.Status(_, Some("quota_exceeded"), ..)
      if failure.provider == message.Google
    -> RetryAdvice(WillNotHelpUnchanged, Backoff)
    error.Status(status, code, _, body, after) ->
      RetryAdvice(
        case option.map(code, assess_code(failure.provider, _)) {
          Some(MayHelp) -> MayHelp
          Some(WillNotHelpUnchanged) -> WillNotHelpUnchanged
          // No code, or one that says nothing: only the status is left.
          Some(Unknown) | None ->
            case status, failure.provider {
              // A code of a custom provider is never judged.
              429, message.OpenAI
              | 429, message.Anthropic
              | 429, message.Google
              ->
                case body {
                  error.CutBody(_) -> Unknown
                  error.WholeBody(_) -> MayHelp
                }
              _, _ -> assess_status(failure.provider, status)
            }
        },
        delay(after),
      )
    error.Provider(Some(code), _) ->
      RetryAdvice(assess_code(failure.provider, code), Backoff)
    error.Provider(None, _) -> RetryAdvice(Unknown, Backoff)
    error.TimedOut(_) -> RetryAdvice(MayHelp, Backoff)
    error.LimitExceeded(..) | error.Cancelled | error.ContentFiltered(..) ->
      RetryAdvice(WillNotHelpUnchanged, Backoff)
    error.Protocol(_) | error.InvalidOutput(..) | error.Stopped ->
      RetryAdvice(Unknown, Backoff)
  }
}

fn delay(after: Option(Duration)) -> RetryDelay {
  case after {
    Some(wait) -> ProviderDelay(wait)
    None -> Backoff
  }
}

fn assess_status(provider: Provider, status: Int) -> RetryProspect {
  case status {
    408 | 429 | 500 | 502 | 503 | 504 -> MayHelp
    400 | 401 | 403 | 404 | 405 | 406 | 410 | 413 | 415 | 422 | 501 | 505 ->
      WillNotHelpUnchanged
    529 ->
      case provider {
        message.Anthropic -> MayHelp
        _ -> Unknown
      }
    _ -> Unknown
  }
}

fn assess_code(provider: Provider, code: String) -> RetryProspect {
  case provider {
    message.OpenAI -> assess_openai_code(code)
    message.Anthropic -> assess_anthropic_code(code)
    message.Google -> assess_google_code(code)
    message.Custom(_) -> Unknown
  }
}

// Verified against the provider's error guide and response-error schema:
// https://developers.openai.com/api/docs/guides/error-codes
// https://github.com/openai/openai-python/blob/main/src/openai/types/responses/response_error.py
fn assess_openai_code(code: String) -> RetryProspect {
  case code {
    "server_error"
    | "rate_limit_exceeded"
    | "slow_down"
    | "server_is_overloaded" -> MayHelp
    "invalid_prompt"
    | "insufficient_quota"
    | "credit_balance_exhausted"
    | "organization_spend_limit_exceeded"
    | "project_spend_limit_exceeded"
    | "organization_usage_limit_exceeded" -> WillNotHelpUnchanged
    _ -> Unknown
  }
}

// https://platform.claude.com/docs/en/api/errors
fn assess_anthropic_code(code: String) -> RetryProspect {
  case code {
    "rate_limit_error" | "api_error" | "timeout_error" | "overloaded_error" ->
      MayHelp
    "invalid_request_error"
    | "authentication_error"
    | "billing_error"
    | "permission_error"
    | "not_found_error"
    | "conflict_error"
    | "request_too_large" -> WillNotHelpUnchanged
    _ -> Unknown
  }
}

// Generation gets the upper-case strings that GenerateContent sends in
// `error.status`:
// https://docs.cloud.google.com/vertex-ai/generative-ai/docs/model-reference/api-errors
// Transcription gets the lower-case values that the Interactions API sends in
// `error.code`: https://aistudio.google.com/docs/api-errors
fn assess_google_code(code: String) -> RetryProspect {
  case code {
    "RESOURCE_EXHAUSTED"
    | "INTERNAL"
    | "UNAVAILABLE"
    | "DEADLINE_EXCEEDED"
    | "rate_limit_exceeded"
    | "too_many_requests"
    | "api_error"
    | "service_unavailable"
    | "deadline_exceeded" -> MayHelp
    "INVALID_ARGUMENT"
    | "FAILED_PRECONDITION"
    | "UNAUTHENTICATED"
    | "PERMISSION_DENIED"
    | "NOT_FOUND"
    | "invalid_request"
    | "failed_precondition"
    | "out_of_range"
    | "parameter_unknown"
    | "authentication"
    | "payment_required"
    | "permission_denied"
    | "not_found"
    | "model_not_found"
    | "unimplemented" -> WillNotHelpUnchanged
    _ -> Unknown
  }
}
