//// The values a conversation is made of: messages, assistant turns, tool
//// calls, streamed progress and token usage, with JSON codecs for storing
//// them.
////
//// The caller owns the conversation. Build the next request from the
//// messages you keep, appending each assistant turn and its tool results:
////
//// ```gleam
//// import llm_wire
//// import llm_wire/message
////
//// case llm_wire.run(client, prepared) {
////   Ok(llm_wire.NeedsTools(turn:, ..)) -> {
////     let results =
////       list.map(turn.calls, fn(call) { llm_wire.tool_result(call, "42") })
////     [message.Assistant(turn), ..results]
////   }
////   _ -> []
//// }
//// ```
////
//// `to_json` and `decoder` store a message; `turn_to_json` and
//// `turn_decoder` store an assistant turn with its provider data, which a
//// later request must replay unchanged. A store that keeps a turn's text and
//// calls apart from the rest uses `turn_replay_to_json` and
//// `turn_replay_decoder` for the provider-owned part; it is the format
//// Fabric stores as `llm_wire.turn.v1`.
////
//// Records here are returned by the library; read their fields by label.
//// `Message`, `Content` and `Progress` may gain variants in a minor release,
//// so match them with a `_` arm.

import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option, None, Some}

/// The provider a turn came from, or a custom adapter's name.
pub type Provider {
  OpenAI
  Anthropic
  Google
  Custom(name: String)
}

/// One part of a multimodal message.
pub type Content {
  TextPart(text: String)
  /// A remote image. OpenAI admits it; Anthropic and Google refuse it during
  /// preparation.
  ImageUrlPart(url: String)
  InlineImagePart(mime_type: String, base64_data: String)
  /// A document the provider reads as a file, such as a PDF. OpenAI sends it
  /// as `input_file` with `file_name`; Google as inline data; Anthropic as a
  /// `document`, which takes only `application/pdf`. A file with an image
  /// media type is sent as the provider's image, as `InlineImagePart` is;
  /// no provider has a field for an image's name.
  InlineFilePart(mime_type: String, file_name: String, base64_data: String)
}

/// An inline image from its bytes, such as a PNG a tool produced:
/// `InlineImagePart` with the bytes base64-encoded.
pub fn inline_image(
  mime_type mime_type: String,
  bytes bytes: BitArray,
) -> Content {
  InlineImagePart(mime_type:, base64_data: bit_array.base64_encode(bytes, True))
}

/// An inline file from its bytes, such as a PDF a tool rendered:
/// `InlineFilePart` with the bytes base64-encoded.
pub fn inline_file(
  mime_type mime_type: String,
  file_name file_name: String,
  bytes bytes: BitArray,
) -> Content {
  InlineFilePart(
    mime_type:,
    file_name:,
    base64_data: bit_array.base64_encode(bytes, True),
  )
}

/// A tool call the model made. `arguments_json` holds the values the model
/// wrote, every number exact. OpenAI and Anthropic send it as text, which is
/// kept. Gemini sends it as JSON inside its reply, which is written again: the
/// same number can look different, `1.0` as `1`. `provider_id` and
/// `provider_state` carry provider replay data, such as Gemini's call id and
/// thought signature.
pub type ToolCall {
  ToolCall(
    id: String,
    name: String,
    arguments_json: String,
    provider_id: Option(String),
    provider_state: Option(String),
  )
}

/// One assistant response. `provider` is `None` for a turn the application
/// wrote itself. `provider_data` is opaque replay data that a later request
/// to the same provider must carry unchanged, such as Gemini's signed parts
/// or Anthropic's thinking blocks.
pub type AssistantTurn {
  AssistantTurn(
    provider: Option(Provider),
    text: String,
    calls: List(ToolCall),
    response_id: Option(String),
    provider_data: Option(String),
  )
}

/// One message of a conversation.
pub type Message {
  System(text: String)
  User(text: String)
  /// A user message made of several parts, such as text and an image.
  UserParts(parts: List(Content))
  /// An assistant turn: a provider response, or text and calls the
  /// application wrote.
  Assistant(turn: AssistantTurn)
  /// An application-written assistant message made of several parts.
  AssistantParts(parts: List(Content))
  /// The result of the call with `call_id`. Results follow the assistant
  /// turn that made the calls, one per call.
  ToolResult(call_id: String, content: String)
  /// The result of the call with `call_id` made of content parts, such as
  /// text and a screenshot. Each provider reads the parts inside the call's
  /// result: OpenAI as `function_call_output` items, Anthropic as
  /// `tool_result` blocks, Google as `functionResponse` parts beside a
  /// response built from the text parts. It pairs with its call exactly as
  /// `ToolResult` does.
  ToolResultParts(call_id: String, parts: List(Content))
}

/// Token counts a provider reported. `output_tokens` counts every generated
/// token, thoughts included, on every built-in provider: it is the quantity
/// the output limit bounds. `thought_tokens` is the part the provider
/// reports as the model's thinking, or `None` when it reports none.
/// `input_tokens` counts every input token the provider processed, cached
/// ones included, on every built-in provider. `total_tokens` is the
/// provider's own total on OpenAI and Google, where Google's also counts
/// tool-use prompt tokens and so can exceed input plus output; on Anthropic
/// it is input plus output. `cache_read_tokens` and `cache_write_tokens` are
/// the parts of the input the provider reports as read from or written to
/// its prompt cache, or `None` when it reports none; OpenAI and Google
/// report reads only. A usage report with any negative count is ignored.
pub type Usage {
  Usage(
    input_tokens: Int,
    output_tokens: Int,
    total_tokens: Int,
    thought_tokens: Option(Int),
    cache_read_tokens: Option(Int),
    cache_write_tokens: Option(Int),
  )
}

/// One piece of a streamed response.
pub type Progress {
  TextDelta(block_id: String, text: String)
  RefusalDelta(block_id: String, text: String)
  ReasoningDelta(block_id: String, text: String)
  /// Argument text of a tool call still being generated.
  ToolArgumentsDelta(call_id: String, text: String)
  /// The counts so far: a running total. Each update replaces the last, so
  /// never add them together. The next read gets the newest one, which can
  /// come before text that arrived earlier, and a slow reader sees fewer of
  /// them. The outcome carries the last.
  UsageUpdate(usage: Usage)
  /// Something the provider streamed that this version of LLM Wire does not
  /// interpret, by the provider's own name, with its content left out: an
  /// event, such as OpenAI's `response.in_progress`, or a block, delta or
  /// item type inside a known event, named by the event and the type, such
  /// as `content_block_start:future_block`. The call goes on, and its
  /// outcome is decided by what LLM Wire does interpret.
  UnrecognizedEvent(provider: String, name: String)
}

/// A tool call without provider replay data, for application-written turns.
pub fn tool_call(id: String, name: String, arguments_json: String) -> ToolCall {
  ToolCall(id:, name:, arguments_json:, provider_id: None, provider_state: None)
}

/// A provider's stable name: `"openai"`, `"anthropic"`, `"google"`, or the
/// custom adapter's name.
pub fn provider_name(provider: Provider) -> String {
  case provider {
    OpenAI -> "openai"
    Anthropic -> "anthropic"
    Google -> "google"
    Custom(name) -> name
  }
}

// --- codecs ------------------------------------------------------------------

const message_format = "llm_wire.message.v1"

const turn_format = "llm_wire.turn.v1"

/// Encode a message as JSON tagged `"format": "llm_wire.message.v1"`.
pub fn to_json(message: Message) -> json.Json {
  let fields = case message {
    System(text) -> [
      #("role", json.string("system")),
      #("text", json.string(text)),
    ]
    User(text) -> [#("role", json.string("user")), #("text", json.string(text))]
    UserParts(parts) -> [
      #("role", json.string("user")),
      #("parts", json.array(parts, content_to_json)),
    ]
    Assistant(turn) -> [
      #("role", json.string("assistant")),
      #("turn", turn_to_json(turn)),
    ]
    AssistantParts(parts) -> [
      #("role", json.string("assistant")),
      #("parts", json.array(parts, content_to_json)),
    ]
    ToolResult(call_id, content) -> [
      #("role", json.string("tool")),
      #("call_id", json.string(call_id)),
      #("content", json.string(content)),
    ]
    ToolResultParts(call_id, parts) -> [
      #("role", json.string("tool")),
      #("call_id", json.string(call_id)),
      #("parts", json.array(parts, content_to_json)),
    ]
  }
  json.object([#("format", json.string(message_format)), ..fields])
}

/// Decode a message written by `to_json`. A value with a different
/// `format` tag fails; a value without one is read as version 1.
pub fn decoder() -> decode.Decoder(Message) {
  use Nil <- decode.then(format_decoder(message_format))
  use role <- decode.field("role", decode.string)
  case role {
    "system" ->
      decode.field("text", decode.string, fn(t) { decode.success(System(t)) })
    "tool" -> {
      use call_id <- decode.field("call_id", decode.string)
      use content <- decode.optional_field(
        "content",
        None,
        decode.optional(decode.string),
      )
      case content {
        Some(content) -> decode.success(ToolResult(call_id, content))
        None ->
          decode.field("parts", decode.list(content_decoder()), fn(parts) {
            decode.success(ToolResultParts(call_id, parts))
          })
      }
    }
    "user" -> {
      use text <- decode.optional_field(
        "text",
        None,
        decode.optional(decode.string),
      )
      case text {
        Some(text) -> decode.success(User(text))
        None ->
          decode.field("parts", decode.list(content_decoder()), fn(parts) {
            decode.success(UserParts(parts))
          })
      }
    }
    "assistant" -> {
      use turn <- decode.optional_field(
        "turn",
        None,
        decode.optional(turn_decoder()),
      )
      case turn {
        Some(turn) -> decode.success(Assistant(turn))
        None ->
          decode.field("parts", decode.list(content_decoder()), fn(parts) {
            decode.success(AssistantParts(parts))
          })
      }
    }
    _ -> decode.failure(System(""), "a message role")
  }
}

/// Encode an assistant turn, provider data included, tagged
/// `"format": "llm_wire.turn.v1"`. Its fields are those of
/// `turn_replay_to_json` plus `text` and `calls`.
pub fn turn_to_json(turn: AssistantTurn) -> json.Json {
  json.object([
    #("format", json.string(turn_format)),
    #("provider", json.nullable(turn.provider, provider_to_json)),
    #("text", json.string(turn.text)),
    #("calls", json.array(turn.calls, call_to_json)),
    #("response_id", json.nullable(turn.response_id, json.string)),
    #("provider_data", json.nullable(turn.provider_data, json.string)),
  ])
}

/// Decode a turn written by `turn_to_json`.
pub fn turn_decoder() -> decode.Decoder(AssistantTurn) {
  use Nil <- decode.then(format_decoder(turn_format))
  use text <- decode.field("text", decode.string)
  use calls <- decode.field("calls", decode.list(call_decoder()))
  replay_fields(text, calls)
}

/// Encode only the provider-owned part of a turn: `provider`,
/// `response_id` and `provider_data`. The caller stores the turn's text and
/// calls itself. This is exactly the data Fabric stores under the
/// `llm_wire.turn.v1` tag, without its former `issues` list.
pub fn turn_replay_to_json(turn: AssistantTurn) -> json.Json {
  json.object([
    #("provider", json.nullable(turn.provider, provider_to_json)),
    #("response_id", json.nullable(turn.response_id, json.string)),
    #("provider_data", json.nullable(turn.provider_data, json.string)),
  ])
}

/// Decode the data `turn_replay_to_json` wrote and complete the turn with
/// the text and calls the caller stored. It also reads Fabric's earlier
/// `llm_wire.turn.v1` data, whose `issues` list it ignores.
pub fn turn_replay_decoder(
  text: String,
  calls: List(ToolCall),
) -> decode.Decoder(AssistantTurn) {
  replay_fields(text, calls)
}

fn replay_fields(
  text: String,
  calls: List(ToolCall),
) -> decode.Decoder(AssistantTurn) {
  use provider <- decode.optional_field(
    "provider",
    None,
    decode.optional(provider_decoder()),
  )
  use response_id <- decode.optional_field(
    "response_id",
    None,
    decode.optional(decode.string),
  )
  use provider_data <- decode.optional_field(
    "provider_data",
    None,
    decode.optional(decode.string),
  )
  decode.success(AssistantTurn(
    provider:,
    text:,
    calls:,
    response_id:,
    provider_data:,
  ))
}

fn format_decoder(expected: String) -> decode.Decoder(Nil) {
  use format <- decode.optional_field("format", expected, decode.string)
  case format == expected {
    True -> decode.success(Nil)
    False -> decode.failure(Nil, expected)
  }
}

fn provider_to_json(provider: Provider) -> json.Json {
  let #(kind, name) = case provider {
    OpenAI -> #("openai", None)
    Anthropic -> #("anthropic", None)
    Google -> #("google", None)
    Custom(name) -> #("custom", Some(name))
  }
  json.object([
    #("kind", json.string(kind)),
    #("name", json.nullable(name, json.string)),
  ])
}

fn provider_decoder() -> decode.Decoder(Provider) {
  use kind <- decode.field("kind", decode.string)
  case kind {
    "openai" -> decode.success(OpenAI)
    "anthropic" -> decode.success(Anthropic)
    "google" -> decode.success(Google)
    "custom" ->
      decode.field("name", decode.string, fn(name) {
        decode.success(Custom(name))
      })
    _ -> decode.failure(OpenAI, "a known provider kind")
  }
}

fn call_to_json(call: ToolCall) -> json.Json {
  json.object([
    #("id", json.string(call.id)),
    #("name", json.string(call.name)),
    #("arguments", json.string(call.arguments_json)),
    #("provider_id", json.nullable(call.provider_id, json.string)),
    #("provider_state", json.nullable(call.provider_state, json.string)),
  ])
}

fn call_decoder() -> decode.Decoder(ToolCall) {
  use id <- decode.field("id", decode.string)
  use name <- decode.field("name", decode.string)
  use arguments_json <- decode.field("arguments", decode.string)
  use provider_id <- decode.optional_field(
    "provider_id",
    None,
    decode.optional(decode.string),
  )
  use provider_state <- decode.optional_field(
    "provider_state",
    None,
    decode.optional(decode.string),
  )
  decode.success(ToolCall(
    id:,
    name:,
    arguments_json:,
    provider_id:,
    provider_state:,
  ))
}

fn content_to_json(part: Content) -> json.Json {
  case part {
    TextPart(text) ->
      json.object([#("type", json.string("text")), #("text", json.string(text))])
    ImageUrlPart(url) ->
      json.object([
        #("type", json.string("image_url")),
        #("url", json.string(url)),
      ])
    InlineImagePart(mime_type, data) ->
      json.object([
        #("type", json.string("inline_image")),
        #("mime_type", json.string(mime_type)),
        #("data", json.string(data)),
      ])
    InlineFilePart(mime_type, file_name, data) ->
      json.object([
        #("type", json.string("inline_file")),
        #("mime_type", json.string(mime_type)),
        #("file_name", json.string(file_name)),
        #("data", json.string(data)),
      ])
  }
}

fn content_decoder() -> decode.Decoder(Content) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "text" ->
      decode.field("text", decode.string, fn(t) { decode.success(TextPart(t)) })
    "image_url" ->
      decode.field("url", decode.string, fn(u) {
        decode.success(ImageUrlPart(u))
      })
    "inline_image" -> {
      use mime_type <- decode.field("mime_type", decode.string)
      use data <- decode.field("data", decode.string)
      decode.success(InlineImagePart(mime_type, data))
    }
    "inline_file" -> {
      use mime_type <- decode.field("mime_type", decode.string)
      use file_name <- decode.field("file_name", decode.string)
      use data <- decode.field("data", decode.string)
      decode.success(InlineFilePart(mime_type, file_name, data))
    }
    _ -> decode.failure(TextPart(""), "a content part type")
  }
}
