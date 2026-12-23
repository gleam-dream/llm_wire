//// The provider adapter seam. `llm_wire/provider` builds these values;
//// built-in adapters build them directly.

import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import json/blueprint/codec
import llm_wire/cache
import llm_wire/error.{type Error, type PrepareError}
import llm_wire/internal/limits.{type Limits}
import llm_wire/internal/sse
import llm_wire/message.{type Message, type Progress, type ToolCall, type Usage}
import llm_wire/thinking

/// The admitted request an adapter encodes. Tools and output format are
/// passed separately, already projected. `cache_breakpoints` has passed the
/// shared checks of ADR 0031; an adapter without cache marks leaves it out.
pub type Request {
  Request(
    model: String,
    messages: List(Message),
    max_tokens: Option(Int),
    temperature: Option(Float),
    top_p: Option(Float),
    stop_sequences: List(String),
    prompt_cache: Option(PromptCache),
    thinking_level: Option(thinking.Level),
    cache_breakpoints: List(cache.CacheBreakpoint),
  )
}

/// A provider prompt cache reference.
pub type PromptCache {
  OpenAiPromptCacheKey(key: String)
  GoogleCachedContent(name: String)
}

pub type ProjectedTool {
  ProjectedTool(name: String, description: String, schema: json.Json)
}

pub type OutputFormat {
  OutputFormat(name: String, schema: json.Json)
}

/// An encoded request. `binding` is what the adapter's reducer records in
/// the replay data of the turn that answers this request: on Anthropic, the
/// digest of the content a thinking block's signature is bound to.
pub type Encoded {
  Encoded(path: String, body: String, binding: Option(String))
}

pub type Event =
  sse.ServerSentEvent

/// How a reducer's response ended.
pub type Terminal {
  Text(text: String, usage: Option(Usage))
  ToolCalls(
    text: String,
    calls: List(ToolCall),
    response_id: Option(String),
    provider_data: Option(String),
    usage: Option(Usage),
  )
  OutputLimited(
    partial_text: String,
    partial_calls: List(ToolCall),
    usage: Option(Usage),
  )
  Refusal(reason: String, usage: Option(Usage))
  /// The provider ended with a stop reason the adapter does not know.
  UnrecognizedStop(
    reason: String,
    partial_text: String,
    partial_calls: List(ToolCall),
    usage: Option(Usage),
  )
  /// The provider reported a failure as the end of its response.
  /// `effect_unknown` is the reducer's report that a provider-hosted effect
  /// had started, so the failure leaves its outcome unknown.
  Failed(error: Error, usage: Option(Usage), effect_unknown: Bool)
}

/// What one event did. `usage` stands beside the result, not inside it: the
/// tokens are spent even when the event is refused, so a step that fails
/// still says what usage it saw.
pub type Step(state) {
  Step(usage: Option(Usage), next: Result(#(state, List(Progress)), Error))
}

pub type Reducer {
  Reducer(step: fn(Event) -> Step(Reducer), terminal: fn() -> Option(Terminal))
}

pub opaque type Adapter {
  Adapter(
    provider: message.Provider,
    endpoint: String,
    headers: fn() -> List(#(String, String)),
    validate: fn() -> Result(Nil, PrepareError),
    encode: fn(Request, List(ProjectedTool), Option(OutputFormat)) ->
      Result(Encoded, PrepareError),
    project_tool_schema: fn(codec.Schema) -> Result(json.Json, String),
    project_output_schema: fn(codec.Schema) -> Result(json.Json, String),
    new_reducer: fn(Limits, Option(String)) -> Reducer,
  )
}

/// A reducer whose step reports the usage it saw.
pub fn reducer(
  state: state,
  step: fn(state, Event) -> Step(state),
  terminal: fn(state) -> Option(Terminal),
) -> Reducer {
  Reducer(
    step: fn(event) {
      let Step(usage:, next:) = step(state, event)
      Step(usage:, next: {
        use #(next_state, progress) <- result.map(next)
        #(reducer(next_state, step, terminal), progress)
      })
    },
    terminal: fn() { terminal(state) },
  )
}

/// A custom adapter's step. It reports usage in its terminal or as a
/// `UsageUpdate`; the terminal's count is the later one.
pub fn custom_step(
  next: Result(#(state, List(Progress)), Error),
  terminal: fn(state) -> Option(Terminal),
) -> Step(state) {
  let usage = case next {
    Error(_) -> None
    Ok(#(state, progress)) ->
      option.then(terminal(state), terminal_usage)
      |> option.or(
        list.fold(progress, None, fn(last, item) {
          case item {
            message.UsageUpdate(usage) -> Some(usage)
            _ -> last
          }
        }),
      )
  }
  Step(usage:, next:)
}

fn terminal_usage(terminal: Terminal) -> Option(Usage) {
  case terminal {
    Text(usage:, ..)
    | ToolCalls(usage:, ..)
    | OutputLimited(usage:, ..)
    | Refusal(usage:, ..)
    | UnrecognizedStop(usage:, ..)
    | Failed(usage:, ..) -> usage
  }
}

pub fn new(
  provider provider: message.Provider,
  endpoint endpoint: String,
  headers headers: fn() -> List(#(String, String)),
  validate validate: fn() -> Result(Nil, PrepareError),
  encode encode: fn(Request, List(ProjectedTool), Option(OutputFormat)) ->
    Result(Encoded, PrepareError),
  project_tool_schema project_tool_schema: fn(codec.Schema) ->
    Result(json.Json, String),
  project_output_schema project_output_schema: fn(codec.Schema) ->
    Result(json.Json, String),
  new_reducer new_reducer: fn(Limits, Option(String)) -> Reducer,
) -> Adapter {
  Adapter(
    provider:,
    endpoint:,
    headers:,
    validate:,
    encode:,
    project_tool_schema:,
    project_output_schema:,
    new_reducer:,
  )
}

pub fn provider(adapter: Adapter) -> message.Provider {
  adapter.provider
}

pub fn endpoint(adapter: Adapter) -> String {
  adapter.endpoint
}

pub fn headers(adapter: Adapter) -> List(#(String, String)) {
  adapter.headers()
}

pub fn validate(adapter: Adapter) -> Result(Nil, PrepareError) {
  adapter.validate()
}

pub fn encode(
  adapter: Adapter,
  request: Request,
  tools: List(ProjectedTool),
  format: Option(OutputFormat),
) -> Result(Encoded, PrepareError) {
  adapter.encode(request, tools, format)
}

pub fn project_tool_schema(
  adapter: Adapter,
  schema: codec.Schema,
) -> Result(json.Json, String) {
  adapter.project_tool_schema(schema)
}

pub fn project_output_schema(
  adapter: Adapter,
  schema: codec.Schema,
) -> Result(json.Json, String) {
  adapter.project_output_schema(schema)
}

/// A reducer for one response. `binding` is the `Encoded.binding` of the
/// request it answers.
pub fn new_reducer(
  adapter: Adapter,
  limits: Limits,
  binding: Option(String),
) -> Reducer {
  adapter.new_reducer(limits, binding)
}

pub fn with_endpoint(adapter: Adapter, endpoint: String) -> Adapter {
  Adapter(..adapter, endpoint:)
}

pub fn with_headers(
  adapter: Adapter,
  headers: fn() -> List(#(String, String)),
) -> Adapter {
  Adapter(..adapter, headers:)
}

pub fn with_tool_schema(
  adapter: Adapter,
  project: fn(codec.Schema) -> Result(json.Json, String),
) -> Adapter {
  Adapter(..adapter, project_tool_schema: project)
}

pub fn with_output_schema(
  adapter: Adapter,
  project: fn(codec.Schema) -> Result(json.Json, String),
) -> Adapter {
  Adapter(..adapter, project_output_schema: project)
}
