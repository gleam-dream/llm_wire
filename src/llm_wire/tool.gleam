//// Declares the tools a model may call and checks the calls it makes.
////
//// Declare a tool from a Blueprint codec written in your code, or from a
//// JSON Schema received at runtime, such as an MCP `inputSchema`:
////
//// ```gleam
//// import llm_wire
//// import llm_wire/tool
////
//// let weather = tool.new("get_weather", "Current weather", weather_codec)
//// let request =
////   llm_wire.request("gpt-5", [llm_wire.user("Weather in Paris?")])
////   |> llm_wire.with_tools([weather])
//// ```
////
//// `new` is for definitions in source code and panics, naming the tool, on
//// a definition bug such as an invalid name or a codec without a schema.
//// `from_contract` and `from_json_schema` take runtime data and return a
//// typed `ToolError` instead.
////
//// Cost of a codec. A call copies its tool list about five times (three
//// into its owner process, two into its HTTP worker), and a tool from `new`
//// carries a decode function that holds its input codec, so every copy
//// includes that codec; `from_contract` and `from_json_schema` tools carry
//// only schema data. Measured, ten tools of 783 words cost about 39,900
//// words per call, 5.1 times the list. Keep `new` codecs small: a generated
//// codec for a fixed shape, with child codecs built inside their fields
//// rather than `let`-bound and captured. Check a tool with
//// `erts_debug:flat_size` of the `Tool` times five, as a starting bound at
//// most 1,000 words (8 KB) per tool. See the [codec practice guide](https://github.com/gleam-dream/json_blueprint/blob/main/docs/CODEC-PRACTICE.md)
//// for the codec side and the README section "Codecs and process copies"
//// for LLM Wire's part.
////
//// A returned call is admitted against its declaration before the caller
//// sees it. By default an unknown tool or invalid arguments fail the
//// response; with `llm_wire.with_tool_call_checks(config,
//// ReportInvalidToolCalls)` every call is returned and each failing one is
//// listed as a `ToolCallIssue` in `llm_wire.NeedsTools`. Answer such a call
//// with `describe_issue(issue)` as its result. `decode_arguments` turns a
//// call's arguments into your value.

import gleam/bit_array
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import json/blueprint/codec
import json/blueprint/contract
import json/blueprint/value
import llm_wire/error.{type ValueFailure}
import llm_wire/internal/tool_def
import llm_wire/message.{type ToolCall}

/// A tool declaration: a name, a description and an input schema.
pub type Tool =
  tool_def.Tool

/// Why a tool name falls outside `^[a-zA-Z0-9_-]{1,64}$`, the rule every
/// built-in provider accepts.
pub type NameProblem {
  EmptyName
  /// The first character outside ASCII letters, digits, `_` and `-`.
  InvalidCharacter(character: String)
  /// The name has more than 64 characters.
  NameTooLong(length: Int)
}

/// Why a runtime tool declaration was refused.
pub type ToolError {
  InvalidName(name: String, problem: NameProblem)
  /// The JSON Schema document is not valid JSON or uses keywords outside
  /// Blueprint's profile.
  InvalidSchema(contract.LoadError)
}

/// Why one returned call cannot be dispatched as declared.
pub type ToolCallIssue {
  /// The call names a tool the request did not declare.
  UnknownTool(call_id: String)
  /// The arguments are not JSON, fail the schema, or fail native decoding.
  InvalidArguments(call_id: String, failure: ValueFailure)
}

/// How a response treats a call to an unknown tool or with invalid
/// arguments.
pub type ToolCallChecks {
  /// Fail the response with `error.Protocol`. The default.
  RejectInvalidToolCalls
  /// Return every call and list each failing one as a `ToolCallIssue`.
  ReportInvalidToolCalls
}

/// Declare a tool whose input is `input`. Panics, naming the tool, when the
/// name is outside the tool-name rule or the codec has no usable schema;
/// both are bugs in source code.
pub fn new(name: String, description: String, input: codec.Codec(a)) -> Tool {
  case check_name(name) {
    Error(problem) ->
      panic as {
        "llm_wire/tool.new: invalid tool name \""
        <> name
        <> "\": "
        <> describe_name_problem(problem)
      }
    Ok(Nil) -> Nil
  }
  let schema = case codec.schema(input) {
    Ok(schema) -> schema
    Error(_) ->
      panic as {
        "llm_wire/tool.new: the input codec of tool \""
        <> name
        <> "\" has no schema"
      }
  }
  let input_contract = contract.from_schema(schema)
  tool_def.new(name, description, schema, input_contract, fn(validated) {
    codec.decode(input, contract.value(validated)) |> result.replace(Nil)
  })
}

/// Declare a schema-only tool from a contract built at runtime.
pub fn from_contract(
  name: String,
  description: String,
  input: contract.Contract,
) -> Result(Tool, ToolError) {
  use Nil <- result.try(
    check_name(name) |> result.map_error(InvalidName(name, _)),
  )
  Ok(
    tool_def.new(name, description, contract.schema(input), input, fn(_) {
      Ok(Nil)
    }),
  )
}

/// Declare a schema-only tool from a JSON Schema document, such as an MCP
/// tool's `inputSchema`. A document without `$schema` is read as Draft
/// 2020-12.
pub fn from_json_schema(
  name: String,
  description: String,
  schema: json.Json,
) -> Result(Tool, ToolError) {
  use Nil <- result.try(
    check_name(name) |> result.map_error(InvalidName(name, _)),
  )
  let text = json.to_string(schema)
  use document <- result.try(
    value.parse(text, value.default_limits())
    |> result.map_error(fn(problem) {
      InvalidSchema(contract.InvalidJson(problem))
    }),
  )
  let document = case document {
    value.Object(members) ->
      case list.key_find(members, "$schema") {
        Ok(_) -> document
        Error(Nil) ->
          value.Object([
            #(
              "$schema",
              value.String("https://json-schema.org/draft/2020-12/schema"),
            ),
            ..members
          ])
      }
    other -> other
  }
  use input <- result.try(
    contract.load(document)
    |> result.map_error(fn(problem) {
      InvalidSchema(contract.InvalidDocument(problem))
    }),
  )
  from_contract(name, description, input)
}

pub fn name(tool: Tool) -> String {
  tool_def.name(tool)
}

pub fn description(tool: Tool) -> String {
  tool_def.description(tool)
}

/// The tool's input schema, as providers receive it before projection.
pub fn schema(tool: Tool) -> codec.Schema {
  tool_def.schema(tool)
}

/// Decode a call's arguments with `input`, validating them against the
/// codec's schema. Parsing uses Blueprint's default limits: 1 MiB of text
/// nested at most 128 levels deep. No value-count policy is imposed.
pub fn decode_arguments(
  call: ToolCall,
  input: codec.Codec(a),
) -> Result(a, ValueFailure) {
  let bounds = value.default_limits()
  use parsed <- result.try(
    value.parse(call.arguments_json, bounds)
    |> result.map_error(error.InvalidJson),
  )
  case codec.schema(input) |> result.map(contract.from_schema) {
    Ok(input_contract) ->
      case contract.validate(input_contract, parsed) {
        Error(problem) -> Error(error.SchemaRejected(problem))
        Ok(validated) ->
          codec.decode(input, contract.value(validated))
          |> result.map_error(error.DecodeRejected)
      }
    // A codec without a schema decodes directly.
    _ -> codec.decode(input, parsed) |> result.map_error(error.DecodeRejected)
  }
}

/// Check a name against the tool-name rule every built-in provider
/// accepts.
pub fn check_name(name: String) -> Result(Nil, NameProblem) {
  let length = bit_array.byte_size(bit_array.from_string(name))
  case list.find(string.to_graphemes(name), fn(c) { !is_name_char(c) }) {
    _ if name == "" -> Error(EmptyName)
    Ok(character) -> Error(InvalidCharacter(character))
    Error(Nil) if length > 64 -> Error(NameTooLong(length))
    Error(Nil) -> Ok(Nil)
  }
}

fn is_name_char(grapheme: String) -> Bool {
  case <<grapheme:utf8>> {
    <<c>> ->
      { c >= 0x61 && c <= 0x7A }
      || { c >= 0x41 && c <= 0x5A }
      || { c >= 0x30 && c <= 0x39 }
      || c == 0x5F
      || c == 0x2D
    _ -> False
  }
}

/// Text for the tool result that answers a failing call, for the model to
/// read.
pub fn describe_issue(issue: ToolCallIssue) -> String {
  case issue {
    UnknownTool(_) -> "Unknown tool"
    InvalidArguments(_, failure) ->
      "Invalid arguments: " <> error.describe_value_failure(failure)
  }
}

pub fn describe_error(error: ToolError) -> String {
  case error {
    InvalidName(name, problem) ->
      "Invalid tool name \"" <> name <> "\": " <> describe_name_problem(problem)
    InvalidSchema(problem) ->
      "Invalid tool schema: " <> contract.describe_load_error(problem)
  }
}

fn describe_name_problem(problem: NameProblem) -> String {
  case problem {
    EmptyName -> "the name is empty"
    InvalidCharacter(character) ->
      "\"" <> character <> "\" is not a letter, digit, _ or -"
    NameTooLong(_) -> "the name is longer than 64 characters"
  }
}
