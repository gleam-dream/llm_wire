//// The facade's opaque values. They live here so `llm_wire/testing` can
//// read a prepared call's admitted HTTP request.

import gleam/option.{type Option}
import json/blueprint/codec
import json/blueprint/contract
import llm_wire/cache
import llm_wire/error.{type ValueFailure}
import llm_wire/internal/adapter
import llm_wire/internal/api
import llm_wire/internal/config.{type Config}
import llm_wire/internal/generation
import llm_wire/internal/owner
import llm_wire/internal/tool_def.{type Tool}
import llm_wire/message

/// Decodes the final text into the output and the text the outcome
/// reports, which structured output may have cleaned (ADR 0021). A failure
/// carries the reported text too.
pub type Decode(o) =
  fn(Option(contract.Contract), String, Int) ->
    Result(#(o, String), #(ValueFailure, String))

/// How a request's final text becomes its output.
pub type Output(o) {
  Output(
    /// The output name and its schema, or why the codec has none usable.
    format: Option(
      #(String, Result(#(codec.Schema, contract.Contract), String)),
    ),
    decode: Decode(o),
  )
}

pub opaque type Request(o) {
  Request(
    model: String,
    messages: List(message.Message),
    settings: generation.Settings,
    tools: List(Tool),
    output: Output(o),
    /// Positions count `messages`, so they live beside them rather than in
    /// the reusable settings (ADR 0031).
    cache_breakpoints: List(cache.CacheBreakpoint),
  )
}

pub fn request(
  model: String,
  messages: List(message.Message),
  settings: generation.Settings,
  tools: List(Tool),
  output: Output(o),
  cache_breakpoints: List(cache.CacheBreakpoint),
) -> Request(o) {
  Request(model:, messages:, settings:, tools:, output:, cache_breakpoints:)
}

pub fn view(request: Request(o)) -> adapter.Request {
  generation.request_view(
    request.settings,
    request.model,
    request.messages,
    request.cache_breakpoints,
  )
}

pub fn cache_breakpoints(request: Request(o)) -> List(cache.CacheBreakpoint) {
  request.cache_breakpoints
}

pub fn with_cache_breakpoints(
  request: Request(o),
  cache_breakpoints: List(cache.CacheBreakpoint),
) -> Request(o) {
  Request(..request, cache_breakpoints:)
}

pub fn tools(request: Request(o)) -> List(Tool) {
  request.tools
}

pub fn output(request: Request(o)) -> Output(o) {
  request.output
}

pub fn settings(request: Request(o)) -> generation.Settings {
  request.settings
}

pub fn model(request: Request(o)) -> String {
  request.model
}

pub fn messages(request: Request(o)) -> List(message.Message) {
  request.messages
}

pub fn with_settings(
  request: Request(o),
  settings: generation.Settings,
) -> Request(o) {
  Request(..request, settings:)
}

pub fn with_messages(
  request: Request(o),
  messages: List(message.Message),
) -> Request(o) {
  Request(..request, messages:)
}

pub fn with_tools(request: Request(o), tools: List(Tool)) -> Request(o) {
  Request(..request, tools:)
}

pub opaque type Prepared(o) {
  Prepared(
    call: api.PreparedCall,
    config: Config,
    contract: Option(contract.Contract),
    decode: Decode(o),
  )
}

pub fn prepared(
  call: api.PreparedCall,
  config: Config,
  contract: Option(contract.Contract),
  decode: Decode(o),
) -> Prepared(o) {
  Prepared(call:, config:, contract:, decode:)
}

pub fn prepared_call(prepared: Prepared(o)) -> api.PreparedCall {
  prepared.call
}

pub fn prepared_config(prepared: Prepared(o)) -> Config {
  prepared.config
}

pub fn prepared_contract(prepared: Prepared(o)) -> Option(contract.Contract) {
  prepared.contract
}

pub fn prepared_decode(prepared: Prepared(o)) -> Decode(o) {
  prepared.decode
}

pub opaque type Stream(o) {
  Stream(
    source: owner.Stream,
    provider: message.Provider,
    decode: fn(String) -> Result(#(o, String), #(ValueFailure, String)),
  )
}

pub fn stream(
  source: owner.Stream,
  provider: message.Provider,
  decode: fn(String) -> Result(#(o, String), #(ValueFailure, String)),
) -> Stream(o) {
  Stream(source:, provider:, decode:)
}

pub fn source(stream: Stream(o)) -> owner.Stream {
  stream.source
}

pub fn provider(stream: Stream(o)) -> message.Provider {
  stream.provider
}

pub fn decode(
  stream: Stream(o),
  text: String,
) -> Result(#(o, String), #(ValueFailure, String)) {
  stream.decode(text)
}
