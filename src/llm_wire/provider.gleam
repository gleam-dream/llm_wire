//// Adds a provider that the built-in OpenAI, Anthropic and Google adapters
//// do not cover.
////
//// An adapter supplies only what differs between providers: how a request
//// is encoded and how the event stream is reduced. The runtime keeps the
//// rest for every adapter: transport through the caller's HTTP Gun client,
//// the three timers, byte limits, tool-call admission, telemetry and
//// cleanup.
////
//// ```gleam
//// import llm_wire
//// import llm_wire/provider
////
//// let config =
////   provider.new(message.Custom("acme"), "https://llm.acme.test/v1", encode, fn() {
////     provider.reducer(initial_state, step, starts_hosted_tool: fn(_) { False })
////   })
////   |> provider.with_headers(fn() { [#("authorization", "Bearer " <> key())] })
////   |> provider.config
//// ```
////
//// `encode` receives the admitted `Request` (read its fields by label:
//// `model`, `messages`, `max_tokens`, `temperature`, `top_p`,
//// `stop_sequences`, `prompt_cache`, `thinking_level`,
//// `cache_breakpoints`), the tools after schema projection
//// (`name`, `description`, `schema`) and the structured-output format
//// (`name`, `schema`), and returns `encoded(path, body)`, where `path` is
//// appended to the endpoint. A reducer turns each server-sent `Event`
//// (`event`, `data`) into `message.Progress` values, and
//// ends with a `Terminal` built by `text`, `tool_calls`, `output_limited`,
//// `refused`, `unrecognized_stop`, `failed` or `filtered`.
////
//// An adapter reports only what the provider sent. `failed`, `filtered` and
//// `reject` each make one kind of `error.Error`. The rest, such as a
//// deadline, a cancellation or a limit, is what the runtime observes, so an
//// adapter cannot report it.
////
//// An adapter refuses from `encode` a control it cannot carry, such as a
//// `thinking_level`, rather than dropping it:
//// `Error(error.InvalidRequest(error.ThinkingUnsupported(..)))`. Cache
//// breakpoints are the exception: they change only what a provider may
//// cache, so an adapter without cache marks may leave them out, as the
//// built-in OpenAI and Google adapters do. Preparation has already checked
//// them (see `llm_wire/cache`).
////
//// Credentials belong in the `with_headers` closure, so they never print
//// with the adapter or a configuration.

import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import json/blueprint/codec
import llm_wire
import llm_wire/error.{type FilterStage, type PrepareError}
import llm_wire/internal/adapter
import llm_wire/internal/config
import llm_wire/internal/schema
import llm_wire/message.{type Progress, type Provider, type ToolCall, type Usage}

/// An HTTP/SSE provider adapter.
pub type Adapter =
  adapter.Adapter

/// A reducer over the provider's event stream; its state stays inside it.
pub type Reducer =
  adapter.Reducer

/// The admitted request an adapter encodes.
pub type Request =
  adapter.Request

/// A provider prompt cache reference, read from `Request.prompt_cache`.
pub type PromptCache =
  adapter.PromptCache

/// A tool after this adapter's schema projection.
pub type ProjectedTool =
  adapter.ProjectedTool

/// The structured-output format after projection.
pub type OutputFormat =
  adapter.OutputFormat

/// An encoded request: a path below the endpoint and a JSON body.
pub type Encoded =
  adapter.Encoded

/// One server-sent event.
pub type Event =
  adapter.Event

/// What a reducer makes of one event: `continue`, `end` or `reject`.
pub type Step(state) =
  adapter.Step(state)

/// How a reducer's response ended.
pub type Terminal =
  adapter.Terminal

/// An adapter for `provider` at `endpoint`. Tool and output schemas are
/// projected with `blueprint_schema` until `with_tool_schema` or
/// `with_output_schema` replace it; no headers are sent until
/// `with_headers`.
pub fn new(
  provider: Provider,
  endpoint: String,
  encode: fn(Request, List(ProjectedTool), Option(OutputFormat)) ->
    Result(Encoded, PrepareError),
  reducer: fn() -> Reducer,
) -> Adapter {
  adapter.new(
    provider:,
    endpoint:,
    headers: fn() { [] },
    validate: fn() { Ok(Nil) },
    encode:,
    project_tool_schema: blueprint_schema,
    project_output_schema: blueprint_schema,
    new_reducer: fn(_, _) { reducer() },
  )
}

/// Send these headers with every request. The closure runs when a request
/// is prepared, so a credential read inside it never prints.
pub fn with_headers(
  provider_adapter: Adapter,
  headers: fn() -> List(#(String, String)),
) -> Adapter {
  adapter.with_headers(provider_adapter, headers)
}

/// Project tool input schemas with `project`; an `Error` reason makes
/// `prepare` fail with `error.UnsupportedSchema`.
pub fn with_tool_schema(
  provider_adapter: Adapter,
  project: fn(codec.Schema) -> Result(json.Json, String),
) -> Adapter {
  adapter.with_tool_schema(provider_adapter, project)
}

/// Project structured-output schemas with `project`.
pub fn with_output_schema(
  provider_adapter: Adapter,
  project: fn(codec.Schema) -> Result(json.Json, String),
) -> Adapter {
  adapter.with_output_schema(provider_adapter, project)
}

/// The configuration of a call through this adapter, with the default
/// limits, timeouts and tool-call checks.
pub fn config(provider_adapter: Adapter) -> llm_wire.Config {
  config.new(provider_adapter)
}

/// Blueprint's canonical JSON Schema for `schema`. Adapters may apply
/// stricter provider rules after it.
pub fn blueprint_schema(schema: codec.Schema) -> Result(json.Json, String) {
  schema.codec_schema_to_json(schema)
}

/// A reducer from an initial state and a function that reads one event.
///
/// `starts_hosted_tool` says whether an event shows that the provider started
/// a tool of its own, such as a web search. LLM Wire asks it about every event,
/// also one that `step` rejects, and every failure after such an event is
/// `MaybeSent`. For a provider that runs no tools, pass `fn(_) { False }`.
pub fn reducer(
  state: state,
  step: fn(state, Event) -> Step(state),
  starts_hosted_tool starts_hosted_tool: fn(Event) -> Bool,
) -> Reducer {
  use state, event <- adapter.reducer(state)
  adapter.Step(..step(state, event), hosted_tool: starts_hosted_tool(event))
}

/// The event was read and the reply goes on.
pub fn continue(state: state, progress: List(Progress)) -> Step(state) {
  adapter.continue(state, progress)
}

/// The provider finished its reply. An error it reports as the end is
/// `end(failed(code, message), usage, progress)`, and the call's `sent` is
/// `Completed`, unless a hosted tool started or `progress` exceeds a limit.
///
/// `usage` is the final count. Pass `None` when the provider sent none with
/// its ending: the call then reports the last `message.UsageUpdate` before it,
/// or no usage when there was none. A report with a negative count is ignored.
pub fn end(
  terminal: Terminal,
  usage: Option(Usage),
  progress: List(Progress),
) -> Step(state) {
  adapter.end(terminal, case usage {
    Some(usage) -> list.append(progress, [message.UsageUpdate(usage)])
    None -> progress
  })
}

/// The event breaks the provider's protocol, so the call fails with
/// `error.Protocol(detail)` before the provider finished: `sent` is
/// `MaybeSent`. `progress` is what the event still showed, such as its counts.
/// An error that the provider reports is `end(failed(..), ..)` instead.
pub fn reject(detail: String, progress: List(Progress)) -> Step(state) {
  adapter.reject(error.Protocol(detail), progress)
}

pub fn encoded(path: String, body: String) -> Encoded {
  adapter.Encoded(path:, body:, binding: None)
}

/// A final text answer.
pub fn text(text: String) -> Terminal {
  adapter.Text(text)
}

/// Tool calls awaiting results. `provider_data` is opaque replay data the
/// adapter's `encode` receives back in the assistant turn.
pub fn tool_calls(
  text: String,
  calls: List(ToolCall),
  response_id: Option(String),
  provider_data: Option(String),
) -> Terminal {
  adapter.ToolCalls(text, calls, response_id, provider_data)
}

/// Output cut off by the provider's token limit.
pub fn output_limited(
  partial_text: String,
  partial_calls: List(ToolCall),
) -> Terminal {
  adapter.OutputLimited(partial_text, partial_calls)
}

pub fn refused(reason: String) -> Terminal {
  adapter.Refusal(reason)
}

/// The provider ended its response with a stop reason the adapter does not
/// know. `reason` is the provider's own value, unchanged; `partial_text` and
/// `partial_calls` are what arrived before it. The call answers
/// `llm_wire.UnrecognizedStop`, and the application decides what the reason
/// means.
pub fn unrecognized_stop(
  reason reason: String,
  partial_text partial_text: String,
  partial_calls partial_calls: List(ToolCall),
) -> Terminal {
  adapter.UnrecognizedStop(reason, partial_text, partial_calls)
}

/// The provider ended its response with an error. The call fails with
/// `error.Provider(code, message)`. `code` is the provider's own, unchanged,
/// or `None` when it sent none.
pub fn failed(code: Option(String), message: String) -> Terminal {
  adapter.Failed(error.Provider(code, message))
}

/// The provider's safety system blocked the prompt or stopped the output. The
/// call fails with `error.ContentFiltered(stage, reason)`, where `reason` is
/// the provider's own value. A model that declines in its own words is
/// `refused`.
pub fn filtered(stage: FilterStage, reason: String) -> Terminal {
  adapter.Failed(error.ContentFiltered(stage, reason))
}
