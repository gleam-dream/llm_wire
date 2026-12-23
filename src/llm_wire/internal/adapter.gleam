//// The provider adapter seam. `llm_wire/provider` builds these values;
//// built-in adapters build them directly.

import gleam/json
import gleam/option.{type Option}
import json/blueprint/codec
import llm_wire/cache
import llm_wire/error.{type Error, type PrepareError}
import llm_wire/internal/limits.{type Limits}
import llm_wire/internal/sse
import llm_wire/message.{type Message, type Progress, type ToolCall}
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

/// How the provider ended its response.
pub type Terminal {
  Text(text: String)
  ToolCalls(
    text: String,
    calls: List(ToolCall),
    response_id: Option(String),
    provider_data: Option(String),
  )
  OutputLimited(partial_text: String, partial_calls: List(ToolCall))
  Refusal(reason: String)
  /// The provider ended with a stop reason the adapter does not know.
  UnrecognizedStop(
    reason: String,
    partial_text: String,
    partial_calls: List(ToolCall),
  )
  /// The provider reported a failure as the end of its response.
  Failed(error: Error)
}

/// What one event showed. The facts stand beside what happens next, so they
/// count even when the event is refused.
pub type Step(state) {
  Step(
    /// Usage included: a `UsageUpdate` is the counts so far.
    progress: List(Progress),
    /// Whether the event started a tool that the provider runs itself.
    hosted_tool: Bool,
    next: Next(state),
  )
}

pub type Next(state) {
  Continue(state)
  /// The provider finished. No state is left, so nothing can follow.
  Ended(Terminal)
  /// The event is not acceptable, and the provider had not finished.
  Rejected(Error)
}

pub type Reducer {
  Reducer(step: fn(Event) -> Step(Reducer))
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

pub fn reducer(state: state, step: fn(state, Event) -> Step(state)) -> Reducer {
  Reducer(step: fn(event) {
    let Step(progress:, hosted_tool:, next:) = step(state, event)
    Step(progress:, hosted_tool:, next: case next {
      Continue(state) -> Continue(reducer(state, step))
      Ended(terminal) -> Ended(terminal)
      Rejected(problem) -> Rejected(problem)
    })
  })
}

pub fn continue(state: state, progress: List(Progress)) -> Step(state) {
  Step(progress:, hosted_tool: False, next: Continue(state))
}

pub fn end(terminal: Terminal, progress: List(Progress)) -> Step(state) {
  Step(progress:, hosted_tool: False, next: Ended(terminal))
}

pub fn reject(problem: Error, progress: List(Progress)) -> Step(state) {
  Step(progress:, hosted_tool: False, next: Rejected(problem))
}

pub fn hosted_tool_started(step: Step(state)) -> Step(state) {
  Step(..step, hosted_tool: True)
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
