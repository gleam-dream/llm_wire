import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/pair
import gleam/result
import gleam/string
import json/blueprint/value
import llm_wire/cache
import llm_wire/error
import llm_wire/internal/adapter
import llm_wire/internal/anthropic
import llm_wire/internal/api
import llm_wire/internal/google
import llm_wire/internal/limits
import llm_wire/internal/openai
import llm_wire/internal/schema
import llm_wire/internal/sse
import llm_wire/internal/stream_types
import llm_wire/message
import llm_wire/thinking

fn encode_openai_request(
  request: adapter.Request,
  tools: List(json.Json),
  structured_format: Option(adapter.OutputFormat),
  store: Option(Bool),
) -> Result(json.Json, error.PrepareError) {
  let empty: Result(List(json.Json), error.PrepareError) = Ok([])
  use input_items <- result.try(
    list.fold(request.messages, empty, fn(acc, msg) {
      use prior <- result.try(acc)
      Ok(list.append(prior, openai_message_items(msg)))
    }),
  )
  let base = [
    #("model", json.string(request.model)),
    #("input", json.array(input_items, fn(value) { value })),
    #("stream", json.bool(True)),
  ]
  let store_fields = case store {
    Some(value) -> [#("store", json.bool(value))]
    None -> []
  }
  let options =
    list.append(store_fields, request_option_fields(request, message.OpenAI))
  let tool_fields = case tools {
    [] -> []
    _ -> [#("tools", json.array(tools, fn(value) { value }))]
  }
  let format_fields = openai_output_format(structured_format)
  Ok(
    json.object(list.append(
      base,
      list.append(options, list.append(tool_fields, format_fields)),
    )),
  )
}

/// The encoded body and the digest of its system prompt and messages, which
/// the turn answering it records as its prefix.
fn encode_anthropic_request(
  request: adapter.Request,
  tools: List(adapter.ProjectedTool),
  structured_format: Option(adapter.OutputFormat),
) -> Result(#(String, String), error.PrepareError) {
  let system =
    list.filter_map(request.messages, fn(msg) {
      case msg {
        message.System(content) -> Ok(content)
        _ -> Error(Nil)
      }
    })
    |> string.join("\n")
  use marks <- result.try(anthropic_cache_marks(
    request.messages,
    request.cache_breakpoints,
    // System text, as the shared checks count it.
    list.any(request.messages, fn(msg) {
      msg != message.System("") && is_system(msg)
    }),
    tools != [],
  ))
  let tools = anthropic_tools_json(tools, marks.tool)
  let start: Result(#(List(String), Prefix), error.PrepareError) =
    Ok(#([], prefix_start(system)))
  use #(messages, prefix) <- result.try(
    list.index_fold(request.messages, start, fn(acc, msg, index) {
      use #(encoded, prefix) <- result.try(acc)
      case msg {
        message.System(_) -> Ok(#(encoded, prefix))
        _ -> {
          let mark = list.key_find(marks.messages, index) |> option.from_result
          use message_json <- result.try(anthropic_message_json(
            msg,
            mark,
            prefix,
          ))
          // The prefix is the content as sent, without cache marks, which
          // move from one request to the next.
          use unmarked <- result.try(case mark {
            None -> Ok(message_json)
            Some(_) -> anthropic_message_json(msg, None, prefix)
          })
          Ok(#(
            list.append(encoded, [message_json]),
            prefix_add(prefix, unmarked),
          ))
        }
      }
    }),
  )
  let max_tokens = case request.max_tokens {
    Some(value) -> value
    None -> 1024
  }
  let base = [
    #("model", json.to_string(json.string(request.model))),
    #("max_tokens", json.to_string(json.int(max_tokens))),
    #("messages", "[" <> string.join(messages, ",") <> "]"),
    #("stream", "true"),
  ]
  let system_field = case system, marks.system {
    "", _ -> []
    value, None -> [#("system", json.to_string(json.string(value)))]
    value, Some(mark) -> [
      #(
        "system",
        json.to_string(
          json.preprocessed_array([
            json.object(
              list.append(text_block_fields(value), [cache_control_field(mark)]),
            ),
          ]),
        ),
      ),
    ]
  }
  let tool_fields = case tools {
    [] -> []
    _ -> [#("tools", json.to_string(json.array(tools, fn(value) { value })))]
  }
  let options =
    list.map(request_option_fields(request, message.Anthropic), fn(field) {
      #(field.0, json.to_string(field.1))
    })
  let format_fields =
    list.map(anthropic_output_config(structured_format, request), fn(field) {
      #(field.0, json.to_string(field.1))
    })
  Ok(#(
    encode_object_text(list.append(
      base,
      list.append(
        system_field,
        list.append(options, list.append(tool_fields, format_fields)),
      ),
    )),
    prefix_digest(prefix),
  ))
}

/// The running SHA-256 of a request's prefix: the system text, then each
/// message as sent without cache marks, each after a newline. A message's
/// JSON holds no raw newline, so the parts cannot run together.
type Prefix

type HashAlgorithm {
  Sha256
}

@external(erlang, "crypto", "hash_init")
fn hash_init(algorithm: HashAlgorithm) -> Prefix

@external(erlang, "crypto", "hash_update")
fn hash_update(prefix: Prefix, data: String) -> Prefix

@external(erlang, "crypto", "hash_final")
fn hash_final(prefix: Prefix) -> BitArray

fn prefix_start(system: String) -> Prefix {
  hash_update(hash_init(Sha256), json.to_string(json.string(system)))
}

fn prefix_add(prefix: Prefix, message_json: String) -> Prefix {
  hash_update(prefix, "\n" <> message_json)
}

fn prefix_digest(prefix: Prefix) -> String {
  "sha256:" <> string.lowercase(bit_array.base16_encode(hash_final(prefix)))
}

fn encode_object_text(fields: List(#(String, String))) -> String {
  "{"
  <> string.join(
    list.map(fields, fn(field) {
      json.to_string(json.string(field.0)) <> ":" <> field.1
    }),
    ",",
  )
  <> "}"
}

fn encode_google_request(
  request: adapter.Request,
  tools: List(json.Json),
  structured_format: Option(adapter.OutputFormat),
) -> Result(String, error.PrepareError) {
  let system_parts =
    list.filter_map(request.messages, fn(msg) {
      case msg {
        message.System(content) ->
          Ok("{\"text\":" <> json.to_string(json.string(content)) <> "}")
        _ -> Error(Nil)
      }
    })
  let system_field = case system_parts {
    [] -> []
    parts -> [
      #("systemInstruction", "{\"parts\":[" <> string.join(parts, ",") <> "]}"),
    ]
  }

  use contents <- result.try(build_google_contents(request.messages))

  let base = [#("contents", "[" <> string.join(contents, ",") <> "]")]
  let cache_fields = case request.prompt_cache {
    Some(adapter.GoogleCachedContent(name)) -> [
      #("cachedContent", json.to_string(json.string(name))),
    ]
    _ -> []
  }

  let tool_fields = case tools {
    [] -> []
    _ -> [
      #(
        "tools",
        json.to_string(
          json.array(
            [
              json.object([
                #("functionDeclarations", json.array(tools, fn(t) { t })),
              ]),
            ],
            fn(v) { v },
          ),
        ),
      ),
    ]
  }

  let gen_config_field = case
    google_generation_config(request, structured_format)
  {
    Some(cfg) -> [#("generationConfig", json.to_string(cfg))]
    None -> []
  }

  Ok(
    encode_object_text(list.append(
      base,
      list.append(
        cache_fields,
        list.append(system_field, list.append(tool_fields, gen_config_field)),
      ),
    )),
  )
}

fn google_generation_config(
  request: adapter.Request,
  structured_format: Option(adapter.OutputFormat),
) -> Option(json.Json) {
  let option_fields = request_option_fields(request, message.Google)
  let format_fields = case structured_format {
    Some(adapter.OutputFormat(_, schema_json)) -> [
      #("responseMimeType", json.string("application/json")),
      #("responseJsonSchema", schema_json),
    ]
    None -> []
  }
  let all_fields = list.append(option_fields, format_fields)
  case all_fields {
    [] -> None
    _ -> Some(json.object(all_fields))
  }
}

fn build_google_contents(
  messages: List(message.Message),
) -> Result(List(String), error.PrepareError) {
  let non_system =
    list.filter(messages, fn(m) {
      case m {
        message.System(_) -> False
        _ -> True
      }
    })
  build_google_contents_loop(non_system, [], [])
}

fn build_google_contents_loop(
  remaining: List(message.Message),
  preceding_turn: List(message.Message),
  acc: List(String),
) -> Result(List(String), error.PrepareError) {
  case remaining {
    [] -> Ok(acc)
    [message.ToolResult(..), ..] | [message.ToolResultParts(..), ..] -> {
      let #(tool_results, rest) =
        collect_consecutive_tool_results(remaining, [])
      use response_parts <- result.try(
        list.fold(tool_results, Ok([]), fn(p_acc, tr) {
          use parts_so_far <- result.try(p_acc)
          case tr {
            message.ToolResult(call_id, content) ->
              Ok(
                list.append(parts_so_far, [
                  google_function_response(preceding_turn, call_id, content, []),
                ]),
              )
            message.ToolResultParts(call_id, parts) -> {
              use #(text, media) <- result.try(google_result_parts(parts))
              Ok(
                list.append(parts_so_far, [
                  google_function_response(preceding_turn, call_id, text, media),
                ]),
              )
            }
            _ -> Ok(parts_so_far)
          }
        }),
      )
      let turn =
        "{\"role\":\"user\",\"parts\":["
        <> string.join(response_parts, ",")
        <> "]}"
      build_google_contents_loop(rest, [], list.append(acc, [turn]))
    }
    [msg, ..rest] -> {
      use turn <- result.try(single_google_turn(msg))
      build_google_contents_loop(rest, [msg], list.append(acc, [turn]))
    }
  }
}

/// One `functionResponse` part. `response` is built from `content`: a JSON
/// object verbatim, any other text as `{"output": content}`. `media` holds
/// encoded `inlineData` parts, sent as the response's `parts` (ADR 0033).
fn google_function_response(
  preceding_turn: List(message.Message),
  call_id: String,
  content: String,
  media: List(String),
) -> String {
  let tool_name = find_tool_call_name(preceding_turn, call_id)
  let response_json = case
    json.parse(content, decode.dict(decode.string, decode.dynamic))
  {
    Ok(_) -> content
    Error(_) -> "{\"output\":" <> json.to_string(json.string(content)) <> "}"
  }
  let id_part = case find_tool_call_provider_id(preceding_turn, call_id) {
    None -> ""
    Some(provider_id) -> ",\"id\":" <> json.to_string(json.string(provider_id))
  }
  let parts_part = case media {
    [] -> ""
    _ -> ",\"parts\":[" <> string.join(media, ",") <> "]"
  }
  "{\"functionResponse\":{\"name\":"
  <> json.to_string(json.string(tool_name))
  <> ",\"response\":"
  <> response_json
  <> id_part
  <> parts_part
  <> "}}"
}

/// A tool result's text parts, joined in order, and its encoded media parts.
fn google_result_parts(
  parts: List(message.Content),
) -> Result(#(String, List(String)), error.PrepareError) {
  let texts =
    list.filter_map(parts, fn(part) {
      case part {
        message.TextPart(text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
  let media =
    list.filter(parts, fn(part) {
      case part {
        message.TextPart(_) -> False
        _ -> True
      }
    })
  use encoded <- result.try(google_content_parts(media))
  Ok(#(string.join(texts, "\n"), encoded))
}

fn collect_consecutive_tool_results(
  messages: List(message.Message),
  acc: List(message.Message),
) -> #(List(message.Message), List(message.Message)) {
  case messages {
    [message.ToolResult(..) as tr, ..rest]
    | [message.ToolResultParts(..) as tr, ..rest] ->
      collect_consecutive_tool_results(rest, list.append(acc, [tr]))
    _ -> #(acc, messages)
  }
}

fn single_google_turn(
  msg: message.Message,
) -> Result(String, error.PrepareError) {
  case msg {
    message.System(_) -> Ok("{}")
    message.User(content) ->
      Ok(
        "{\"role\":\"user\",\"parts\":[{\"text\":"
        <> json.to_string(json.string(content))
        <> "}]}",
      )
    message.UserParts(parts) -> {
      use encoded <- result.try(google_content_parts(parts))
      Ok("{\"role\":\"user\",\"parts\":[" <> string.join(encoded, ",") <> "]}")
    }
    message.Assistant(turn) -> google_assistant_turn(turn)
    message.AssistantParts(parts) -> {
      use encoded <- result.try(google_content_parts(parts))
      Ok("{\"role\":\"model\",\"parts\":[" <> string.join(encoded, ",") <> "]}")
    }
    message.ToolResult(..) | message.ToolResultParts(..) -> Ok("{}")
  }
}

fn google_tool_turn(text: String, calls: List(message.ToolCall)) -> String {
  let parts =
    list.map(calls, fn(call) {
      let id_part = case call.provider_id {
        None -> ""
        Some(provider_id) ->
          ",\"id\":" <> json.to_string(json.string(provider_id))
      }
      let thought_signature_part = case call.provider_state {
        None -> ""
        Some(signature) ->
          ",\"thoughtSignature\":" <> json.to_string(json.string(signature))
      }
      let fc =
        "{\"name\":"
        <> json.to_string(json.string(call.name))
        <> ",\"args\":"
        <> replayable_arguments_object(call.arguments_json)
        <> id_part
        <> "}"
      "{\"functionCall\":" <> fc <> thought_signature_part <> "}"
    })
  let text_parts = case text {
    "" -> []
    _ -> ["{\"text\":" <> json.to_string(json.string(text)) <> "}"]
  }
  "{\"role\":\"model\",\"parts\":["
  <> string.join(list.append(text_parts, parts), ",")
  <> "]}"
}

fn google_content_parts(
  parts: List(message.Content),
) -> Result(List(String), error.PrepareError) {
  list.fold(parts, Ok([]), fn(acc, part) {
    use prior <- result.try(acc)
    case part {
      message.TextPart(text) ->
        Ok(
          list.append(prior, [
            "{\"text\":" <> json.to_string(json.string(text)) <> "}",
          ]),
        )
      message.InlineImagePart(mime_type, base64_data) ->
        Ok(
          list.append(prior, [
            "{\"inlineData\":{\"mimeType\":"
            <> json.to_string(json.string(mime_type))
            <> ",\"data\":"
            <> json.to_string(json.string(base64_data))
            <> "}}",
          ]),
        )
      message.InlineFilePart(mime_type, _, base64_data) ->
        Ok(
          list.append(prior, [
            "{\"inlineData\":{\"mimeType\":"
            <> json.to_string(json.string(mime_type))
            <> ",\"data\":"
            <> json.to_string(json.string(base64_data))
            <> "}}",
          ]),
        )
      message.ImageUrlPart(_) ->
        Error(error.InvalidRequest(error.ImageUrlUnsupported))
    }
  })
}

fn find_tool_call_name(
  messages: List(message.Message),
  call_id: String,
) -> String {
  let found =
    list.find_map(messages, fn(msg) {
      case msg {
        message.Assistant(message.AssistantTurn(calls:, ..)) ->
          case list.find(calls, fn(c) { c.id == call_id }) {
            Ok(c) -> Ok(c.name)
            Error(Nil) -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    })
  case found {
    Ok(name) -> name
    Error(Nil) -> call_id
  }
}

fn find_tool_call_provider_id(
  messages: List(message.Message),
  call_id: String,
) -> Option(String) {
  let found =
    list.find_map(messages, fn(msg) {
      case msg {
        message.Assistant(message.AssistantTurn(calls:, ..)) ->
          case list.find(calls, fn(c) { c.id == call_id }) {
            Ok(c) -> Ok(c.provider_id)
            Error(Nil) -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    })
  case found {
    Ok(provider_id) -> provider_id
    Error(Nil) -> None
  }
}

/// Where the Anthropic encoder puts each breakpoint's `cache_control` mark
/// (ADR 0031). `messages` maps a message's index in the request to the
/// mark on its last block.
type CacheMarks {
  CacheMarks(
    system: Option(CacheMark),
    tool: Option(CacheMark),
    messages: List(#(Int, CacheMark)),
  )
}

type CacheMark {
  CacheMark(after: Int, ttl: cache.CacheTtl)
}

/// A breakpoint that covers a non-system message marks the last such
/// message it covers. One that covers none marks the system prompt, or the
/// last tool when there is no system text. Preparation has already refused
/// a list the shared checks reject, so no two marks share a place.
fn anthropic_cache_marks(
  messages: List(message.Message),
  breakpoints: List(cache.CacheBreakpoint),
  has_system: Bool,
  has_tools: Bool,
) -> Result(CacheMarks, error.PrepareError) {
  // The request index of each non-system message, in order.
  let conversation =
    list.index_map(messages, fn(msg, index) { #(msg, index) })
    |> list.filter_map(fn(entry) {
      case entry.0 {
        message.System(_) -> Error(Nil)
        _ -> Ok(entry.1)
      }
    })
  list.try_fold(breakpoints, CacheMarks(None, None, []), fn(marks, breakpoint) {
    let mark = CacheMark(breakpoint.after, breakpoint.ttl)
    let covered = api.covered_messages(messages, breakpoint.after)
    case covered, has_system, has_tools {
      0, True, _ -> Ok(CacheMarks(..marks, system: Some(mark)))
      0, False, True -> Ok(CacheMarks(..marks, tool: Some(mark)))
      0, False, False -> Error(unmarkable(mark))
      _, _, _ ->
        case list.drop(conversation, covered - 1) {
          [index, ..] ->
            Ok(
              CacheMarks(..marks, messages: [#(index, mark), ..marks.messages]),
            )
          [] -> Error(unmarkable(mark))
        }
    }
  })
}

fn is_system(msg: message.Message) -> Bool {
  case msg {
    message.System(_) -> True
    _ -> False
  }
}

fn unmarkable(mark: CacheMark) -> error.PrepareError {
  error.InvalidRequest(
    error.InvalidCacheBreakpoint(error.UnmarkableBlock(mark.after)),
  )
}

/// Anthropic's documented forms: `{"type": "ephemeral"}` for five minutes
/// and `{"type": "ephemeral", "ttl": "1h"}` for an hour.
fn cache_control_field(mark: CacheMark) -> #(String, json.Json) {
  let ttl = case mark.ttl {
    cache.FiveMinutes -> []
    cache.OneHour -> [#("ttl", json.string("1h"))]
  }
  #("cache_control", json.object([#("type", json.string("ephemeral")), ..ttl]))
}

/// Appends the mark to an encoded JSON object's members.
fn mark_object_text(object: String, mark: CacheMark) -> String {
  let #(name, value) = cache_control_field(mark)
  let object = string.trim(object)
  string.drop_end(object, 1)
  <> ","
  <> json.to_string(json.string(name))
  <> ":"
  <> json.to_string(value)
  <> "}"
}

fn text_block_fields(text: String) -> List(#(String, json.Json)) {
  [#("type", json.string("text")), #("text", json.string(text))]
}

/// A message's string content, sent as one marked text block when marked.
/// Anthropic takes no mark on an empty text block.
fn anthropic_text_content(
  text: String,
  mark: Option(CacheMark),
) -> Result(json.Json, error.PrepareError) {
  case mark, text {
    None, _ -> Ok(json.string(text))
    Some(mark), "" -> Error(unmarkable(mark))
    Some(mark), _ ->
      Ok(
        json.preprocessed_array([
          json.object(
            list.append(text_block_fields(text), [cache_control_field(mark)]),
          ),
        ]),
      )
  }
}

fn anthropic_tools_json(
  tools: List(adapter.ProjectedTool),
  mark: Option(CacheMark),
) -> List(json.Json) {
  let last = list.length(tools) - 1
  list.index_map(tools, fn(tool, index) {
    let fields = [
      #("name", json.string(tool.name)),
      #("description", json.string(tool.description)),
      #("input_schema", tool.schema),
    ]
    case mark, index == last {
      Some(mark), True ->
        json.object(list.append(fields, [cache_control_field(mark)]))
      _, _ -> json.object(fields)
    }
  })
}

/// `prefix` is the content before `msg`, which a replayed turn's thinking
/// must have been answered after.
fn anthropic_message_json(
  msg: message.Message,
  mark: Option(CacheMark),
  prefix: Prefix,
) -> Result(String, error.PrepareError) {
  case msg {
    // System messages are lifted into the top-level system field by the
    // request encoder, but keeping this function total avoids a partial wire
    // conversion if the fold changes later.
    message.System(_) -> Ok("{}")
    message.User(content) -> {
      use content <- result.try(anthropic_text_content(content, mark))
      Ok(
        json.to_string(
          json.object([
            #("role", json.string("user")),
            #("content", content),
          ]),
        ),
      )
    }
    message.UserParts(parts) -> {
      use content <- result.try(anthropic_content_json(parts, mark))
      Ok(
        json.to_string(
          json.object([
            #("role", json.string("user")),
            #("content", content),
          ]),
        ),
      )
    }
    message.Assistant(
      message.AssistantTurn(provider_data: Some(data), ..) as turn,
    ) -> anthropic_replayed_turn(turn, data, mark, prefix_digest(prefix))
    message.Assistant(turn) -> {
      case turn.calls {
        [] -> {
          use content <- result.try(anthropic_text_content(turn.text, mark))
          Ok(
            json.to_string(
              json.object([
                #("role", json.string("assistant")),
                #("content", content),
              ]),
            ),
          )
        }
        calls -> Ok(anthropic_tool_message(turn.text, calls, mark))
      }
    }
    message.AssistantParts(parts) -> {
      use content <- result.try(anthropic_content_json(parts, mark))
      Ok(
        json.to_string(
          json.object([
            #("role", json.string("assistant")),
            #("content", content),
          ]),
        ),
      )
    }
    message.ToolResult(call_id, content) ->
      Ok(anthropic_tool_result(call_id, json.string(content), mark))
    message.ToolResultParts(call_id, parts) -> {
      // The cache mark goes on the tool_result block, as for a text result.
      use content <- result.try(anthropic_content_json(parts, None))
      Ok(anthropic_tool_result(call_id, content, mark))
    }
  }
}

fn anthropic_tool_result(
  call_id: String,
  content: json.Json,
  mark: Option(CacheMark),
) -> String {
  let block = [
    #("type", json.string("tool_result")),
    #("tool_use_id", json.string(call_id)),
    #("content", content),
  ]
  let block = case mark {
    Some(mark) -> list.append(block, [cache_control_field(mark)])
    None -> block
  }
  json.to_string(
    json.object([
      #("role", json.string("user")),
      #("content", json.array([json.object(block)], fn(value) { value })),
    ]),
  )
}

fn anthropic_tool_message(
  text: String,
  calls: List(message.ToolCall),
  mark: Option(CacheMark),
) -> String {
  let last = list.length(calls) - 1
  let blocks =
    list.index_map(calls, fn(call, index) {
      case mark, index == last {
        Some(mark), True ->
          mark_object_text(anthropic_tool_use_block(call), mark)
        _, _ -> anthropic_tool_use_block(call)
      }
    })
  let text_blocks = case text {
    "" -> []
    _ -> [
      "{\"type\":\"text\",\"text\":" <> json.to_string(json.string(text)) <> "}",
    ]
  }
  "{\"role\":\"assistant\",\"content\":["
  <> string.join(list.append(text_blocks, blocks), ",")
  <> "]}"
}

fn anthropic_tool_use_block(call: message.ToolCall) -> String {
  "{\"type\":\"tool_use\",\"id\":"
  <> json.to_string(json.string(call.id))
  <> ",\"name\":"
  <> json.to_string(json.string(call.name))
  <> ",\"input\":"
  <> replayable_arguments_object(call.arguments_json)
  <> "}"
}

/// One block of an Anthropic turn's replay data.
type ReplayBlock {
  /// A thinking or redacted thinking block, sent back exactly as received
  /// while the content before its turn is unchanged.
  ReplayThinking(raw: String)
  /// A block of a type this version does not know, sent back exactly as
  /// received and never interpreted.
  Verbatim(raw: String)
  ReplayText(raw: String, text: String)
  /// A tool call, by id and name; its input is the turn's call arguments.
  ReplayToolUse(id: String, name: String)
}

/// An Anthropic turn with replay data sends back its content blocks in the
/// order the provider sent them, thinking blocks unchanged, after checking
/// that the data's text and tool calls are exactly the turn's. Anthropic
/// binds a thinking block's signature to the content before it, so when the
/// data records a prefix other than `prefix`, the digest of the content
/// before the turn in this request, the thinking and redacted thinking
/// blocks are left out. Data stored without a prefix sends them as before.
fn anthropic_replayed_turn(
  turn: message.AssistantTurn,
  data: String,
  mark: Option(CacheMark),
  prefix: String,
) -> Result(String, error.PrepareError) {
  use #(recorded, raw_blocks) <- result.try(
    anthropic_replay_data(data)
    |> result.replace_error(invalid_data(
      "Anthropic data is not a list of content blocks, alone or with its prefix, nested at most 64 deep",
    )),
  )
  use blocks <- result.try(list.try_map(raw_blocks, anthropic_replay_block))
  let blocks = case recorded {
    Some(recorded) if recorded != prefix ->
      list.filter(blocks, fn(block) {
        case block {
          ReplayThinking(_) -> False
          _ -> True
        }
      })
    _ -> blocks
  }
  let text =
    list.filter_map(blocks, fn(block) {
      case block {
        ReplayText(_, text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
    |> string.join("")
  let uses =
    list.filter_map(blocks, fn(block) {
      case block {
        ReplayToolUse(id, name) -> Ok(#(id, name))
        _ -> Error(Nil)
      }
    })
  let calls = list.map(turn.calls, fn(call) { #(call.id, call.name) })
  use Nil <- result.try(case text == turn.text && uses == calls {
    True -> Ok(Nil)
    False ->
      Error(invalid_data(
        "Anthropic replay blocks disagree with the turn's text or calls",
      ))
  })
  let #(_, content) =
    list.map_fold(blocks, turn.calls, fn(remaining, block) {
      case block, remaining {
        ReplayToolUse(..), [call, ..rest] -> #(
          rest,
          anthropic_tool_use_block(call),
        )
        ReplayThinking(raw), _ | Verbatim(raw), _ | ReplayText(raw, _), _ -> #(
          remaining,
          raw,
        )
        // The check above matched every tool block to a call.
        ReplayToolUse(..), [] -> #(remaining, "")
      }
    })
  // Only a text or tool block may carry the mark, appended as one member
  // with every kept member unchanged (ADR 0031, amending ADR 0024).
  // Anthropic refuses it on a thinking block, and an unknown block goes back
  // unchanged.
  use content <- result.try(case mark, list.last(blocks) {
    None, _ -> Ok(content)
    Some(mark), Ok(ReplayToolUse(..)) -> Ok(mark_last(content, mark))
    Some(mark), Ok(ReplayText(_, text)) if text != "" ->
      Ok(mark_last(content, mark))
    Some(mark), _ -> Error(unmarkable(mark))
  })
  Ok(
    "{\"role\":\"assistant\",\"content\":[" <> string.join(content, ",") <> "]}",
  )
}

fn mark_last(objects: List(String), mark: CacheMark) -> List(String) {
  case list.reverse(objects) {
    [last, ..rest] -> list.reverse([mark_object_text(last, mark), ..rest])
    [] -> []
  }
}

fn anthropic_replay_block(
  raw: String,
) -> Result(ReplayBlock, error.PrepareError) {
  let block = {
    use members <- result.try(replay_object(raw))
    let member = string_member(members, _)
    use kind <- result.try(member("type"))
    case kind {
      "text" -> {
        use text <- result.try(member("text"))
        Ok(ReplayText(raw, text))
      }
      "tool_use" -> {
        use id <- result.try(member("id"))
        use name <- result.try(member("name"))
        Ok(ReplayToolUse(id, name))
      }
      // Thinking, redacted thinking and any type this version does not know
      // go back unchanged; only text and calls are checked against the turn.
      "thinking" | "redacted_thinking" -> Ok(ReplayThinking(raw))
      _ -> Ok(Verbatim(raw))
    }
  }
  block
  |> result.replace_error(invalid_data(
    "an Anthropic replay block is not a typed content block nested at most 64 deep",
  ))
}

fn anthropic_content_json(
  parts: List(message.Content),
  mark: Option(CacheMark),
) -> Result(json.Json, error.PrepareError) {
  // The mark goes on the last part; Anthropic refuses it on an empty text.
  use Nil <- result.try(case mark, list.last(parts) {
    None, _ -> Ok(Nil)
    Some(mark), Ok(message.TextPart("")) | Some(mark), Error(Nil) ->
      Error(unmarkable(mark))
    Some(_), Ok(_) -> Ok(Nil)
  })
  use encoded <- result.try(list.try_map(parts, anthropic_part_fields))
  let last = list.length(encoded) - 1
  Ok(
    json.preprocessed_array(
      list.index_map(encoded, fn(fields, index) {
        case mark, index == last {
          Some(mark), True ->
            json.object(list.append(fields, [cache_control_field(mark)]))
          _, _ -> json.object(fields)
        }
      }),
    ),
  )
}

fn anthropic_part_fields(
  part: message.Content,
) -> Result(List(#(String, json.Json)), error.PrepareError) {
  case part {
    message.TextPart(text) -> Ok(text_block_fields(text))
    message.InlineImagePart(mime_type, base64_data) ->
      Ok([
        #("type", json.string("image")),
        #(
          "source",
          json.object([
            #("type", json.string("base64")),
            // Anthropic takes only literal media types such as
            // `image/jpeg`, so case and parameters are dropped.
            #("media_type", json.string(media_essence(mime_type))),
            #("data", json.string(base64_data)),
          ]),
        ),
      ])
    message.InlineFilePart(mime_type, file_name, base64_data) ->
      Ok([
        #("type", json.string("document")),
        #(
          "source",
          json.object([
            #("type", json.string("base64")),
            // Anthropic takes only literal media types such as
            // `image/jpeg`, so case and parameters are dropped.
            #("media_type", json.string(media_essence(mime_type))),
            #("data", json.string(base64_data)),
          ]),
        ),
        #("title", json.string(file_name)),
      ])
    message.ImageUrlPart(_) ->
      Error(error.InvalidRequest(error.ImageUrlUnsupported))
  }
}

/// Anthropic `input` and Google `args` must be JSON objects, while a call's
/// arguments are the text the model produced. Object text replays verbatim.
/// Any other text, such as truncated JSON the runtime reported as
/// `InvalidArguments`, replays as `{"unparsed_arguments": text}`, so the
/// provider accepts the turn and the model still sees what it sent. OpenAI
/// carries arguments as a string and needs no such encoding.
fn replayable_arguments_object(raw: String) -> String {
  case json.parse(raw, decode.dict(decode.string, decode.dynamic)) {
    Ok(_) -> raw
    Error(_) ->
      json.to_string(json.object([#("unparsed_arguments", json.string(raw))]))
  }
}

fn openai_output_format(
  structured_format: Option(adapter.OutputFormat),
) -> List(#(String, json.Json)) {
  case structured_format {
    None -> []
    Some(adapter.OutputFormat(name, schema_json)) -> [
      #(
        "text",
        json.object([
          #(
            "format",
            json.object([
              #("type", json.string("json_schema")),
              #("name", json.string(name)),
              #("schema", schema_json),
              #("strict", json.bool(True)),
            ]),
          ),
        ]),
      ),
    ]
  }
}

/// Anthropic's one `output_config` object: the structured-output format and
/// the thinking effort share it.
fn anthropic_output_config(
  structured_format: Option(adapter.OutputFormat),
  request: adapter.Request,
) -> List(#(String, json.Json)) {
  let format = case structured_format {
    None -> []
    Some(adapter.OutputFormat(_, schema_json)) -> [
      #(
        "format",
        json.object([
          #("type", json.string("json_schema")),
          #("schema", schema_json),
        ]),
      ),
    ]
  }
  let effort = case request.thinking_level {
    Some(level) -> [#("effort", json.string(thinking.name(level)))]
    None -> []
  }
  case list.append(format, effort) {
    [] -> []
    fields -> [#("output_config", json.object(fields))]
  }
}

fn request_option_fields(
  request: adapter.Request,
  provider: message.Provider,
) -> List(#(String, json.Json)) {
  let max_tokens = case request.max_tokens {
    Some(value) ->
      case provider {
        message.OpenAI -> [#("max_output_tokens", json.int(value))]
        message.Anthropic -> []
        message.Google -> [#("maxOutputTokens", json.int(value))]
        message.Custom(_) -> []
      }
    None -> []
  }
  let temperature = case request.temperature {
    Some(value) -> [#("temperature", json.float(value))]
    None -> []
  }
  let top_p = case request.top_p {
    Some(value) ->
      case provider {
        message.Google -> [#("topP", json.float(value))]
        _ -> [#("top_p", json.float(value))]
      }
    None -> []
  }
  let stop = case request.stop_sequences, provider {
    [], _ -> []
    values, message.Anthropic -> [
      #("stop_sequences", json.array(values, json.string)),
    ]
    values, message.Google -> [
      #("stopSequences", json.array(values, json.string)),
    ]
    _, _ -> []
  }
  let cache = case request.prompt_cache, provider {
    Some(adapter.OpenAiPromptCacheKey(key)), message.OpenAI -> [
      #("prompt_cache_key", json.string(key)),
    ]
    _, _ -> []
  }
  // ADR 0020 tables each level's value; preparation has refused the levels
  // a provider has no value for. Anthropic's effort joins `output_config`.
  let thinking_fields = case request.thinking_level, provider {
    Some(level), message.OpenAI -> [
      #(
        "reasoning",
        json.object([#("effort", json.string(thinking.name(level)))]),
      ),
    ]
    Some(level), message.Google -> [
      #(
        "thinkingConfig",
        json.object([
          #(
            "thinkingLevel",
            json.string(string.uppercase(thinking.name(level))),
          ),
        ]),
      ),
    ]
    Some(_), message.Anthropic -> [
      #("thinking", json.object([#("type", json.string("adaptive"))])),
    ]
    _, _ -> []
  }
  list.append(
    max_tokens,
    list.append(
      temperature,
      list.append(top_p, list.append(stop, list.append(cache, thinking_fields))),
    ),
  )
}

fn openai_message_items(msg: message.Message) -> List(json.Json) {
  case msg {
    message.System(content) -> [
      json.object([
        #("role", json.string("system")),
        #("content", json.string(content)),
      ]),
    ]
    message.User(content) -> [
      json.object([
        #("role", json.string("user")),
        #("content", json.string(content)),
      ]),
    ]
    message.UserParts(parts) -> [
      json.object([
        #("role", json.string("user")),
        #(
          "content",
          json.array(openai_content_parts(parts, "input_text"), fn(value) {
            value
          }),
        ),
      ]),
    ]
    message.AssistantParts(parts) -> [
      json.object([
        #("role", json.string("assistant")),
        #(
          "content",
          json.array(openai_content_parts(parts, "output_text"), fn(value) {
            value
          }),
        ),
      ]),
    ]
    message.Assistant(turn) -> {
      let text_items = case turn.text, turn.calls {
        "", [_, ..] -> []
        text, _ -> [
          json.object([
            #("role", json.string("assistant")),
            #("content", json.string(text)),
          ]),
        ]
      }
      list.append(
        text_items,
        list.map(turn.calls, fn(call) {
          json.object([
            #("type", json.string("function_call")),
            #("call_id", json.string(call.id)),
            #("name", json.string(call.name)),
            #("arguments", json.string(call.arguments_json)),
          ])
        }),
      )
    }
    message.ToolResult(call_id, content) -> [
      json.object([
        #("type", json.string("function_call_output")),
        #("call_id", json.string(call_id)),
        #("output", json.string(content)),
      ]),
    ]
    message.ToolResultParts(call_id, parts) -> [
      json.object([
        #("type", json.string("function_call_output")),
        #("call_id", json.string(call_id)),
        #(
          "output",
          json.array(openai_content_parts(parts, "input_text"), fn(value) {
            value
          }),
        ),
      ]),
    ]
  }
}

fn openai_content_parts(
  parts: List(message.Content),
  text_type: String,
) -> List(json.Json) {
  list.map(parts, fn(part) {
    case part {
      message.TextPart(text) ->
        json.object([
          #("type", json.string(text_type)),
          #("text", json.string(text)),
        ])
      message.ImageUrlPart(url) ->
        json.object([
          #("type", json.string("input_image")),
          #("image_url", json.string(url)),
        ])
      message.InlineImagePart(mime_type, base64_data) ->
        json.object([
          #("type", json.string("input_image")),
          #(
            "image_url",
            json.string("data:" <> mime_type <> ";base64," <> base64_data),
          ),
        ])
      message.InlineFilePart(mime_type, file_name, base64_data) ->
        json.object([
          #("type", json.string("input_file")),
          #("filename", json.string(file_name)),
          #(
            "file_data",
            json.string("data:" <> mime_type <> ";base64," <> base64_data),
          ),
        ])
    }
  })
}

/// A file part whose media type is an image is sent as an inline image
/// part with the same media type and data, on every built-in provider; no
/// provider has a field for an image's name. Media types are compared
/// without case and parameters (ADR 0021).
fn images_as_images(messages: List(message.Message)) -> List(message.Message) {
  let convert = fn(parts) {
    list.map(parts, fn(part) {
      case part {
        message.InlineFilePart(mime_type:, base64_data:, ..) ->
          case is_image(mime_type) {
            True -> message.InlineImagePart(mime_type:, base64_data:)
            False -> part
          }
        _ -> part
      }
    })
  }
  list.map(messages, fn(msg) {
    case msg {
      message.UserParts(parts) -> message.UserParts(convert(parts))
      message.AssistantParts(parts) -> message.AssistantParts(convert(parts))
      message.ToolResultParts(call_id, parts) ->
        message.ToolResultParts(call_id, convert(parts))
      _ -> msg
    }
  })
}

/// Refuses a file part whose media type `accepts` does not take, after
/// `images_as_images`.
fn admit_files(
  messages: List(message.Message),
  accepts: fn(String) -> Bool,
) -> Result(Nil, error.PrepareError) {
  list.try_each(messages, fn(msg) {
    case msg {
      message.UserParts(parts)
      | message.AssistantParts(parts)
      | message.ToolResultParts(_, parts) ->
        list.try_each(parts, fn(part) {
          case part {
            message.InlineFilePart(mime_type:, ..) ->
              case accepts(media_essence(mime_type)) {
                True -> Ok(Nil)
                False ->
                  Error(
                    error.InvalidRequest(error.FileTypeUnsupported(mime_type)),
                  )
              }
            _ -> Ok(Nil)
          }
        })
      _ -> Ok(Nil)
    }
  })
}

fn is_image(mime_type: String) -> Bool {
  string.starts_with(media_essence(mime_type), "image/")
}

/// The media type without parameters, trimmed and lowercased.
fn media_essence(mime_type: String) -> String {
  let base = case string.split_once(mime_type, ";") {
    Ok(#(base, _)) -> base
    Error(Nil) -> mime_type
  }
  string.lowercase(string.trim(base))
}

fn pdf_only(essence: String) -> Bool {
  essence == "application/pdf"
}

/// Built-in profiles enter exactly the same request/reducer boundary as an
/// application adapter. Provider-specific wire rules stay in these closures.
/// The key is read only inside the headers closure, so it never prints.
pub fn openai_adapter(
  key: fn() -> String,
  organization: Option(String),
  project: Option(String),
  store: Option(Bool),
) -> adapter.Adapter {
  let optional_headers =
    list.append(
      case organization {
        Some(value) -> [#("OpenAI-Organization", value)]
        None -> []
      },
      case project {
        Some(value) -> [#("OpenAI-Project", value)]
        None -> []
      },
    )
  adapter.new(
    provider: message.OpenAI,
    endpoint: "https://api.openai.com/v1",
    headers: fn() {
      [#("Authorization", "Bearer " <> key()), ..optional_headers]
    },
    validate: fn() { require_key(key) },
    encode: fn(request, tools, format) {
      let request =
        adapter.Request(..request, messages: images_as_images(request.messages))
      use _ <- result.try(
        list.try_map(request.messages, fn(msg) {
          case msg {
            message.Assistant(turn) -> require_canonical_data(turn)
            _ -> Ok(Nil)
          }
        }),
      )
      use body <- result.try(encode_openai_request(
        request,
        projected_tool_json(message.OpenAI, tools),
        format,
        store,
      ))
      Ok(adapter.Encoded("/responses", json.to_string(body), None))
    },
    project_tool_schema: schema.provider_schema,
    project_output_schema: schema.strict_output_schema,
    new_reducer: openai_reducer,
  )
}

pub fn anthropic_adapter(
  key: fn() -> String,
  version: Option(String),
) -> adapter.Adapter {
  let version_header = case version {
    Some(value) -> #("anthropic-version", value)
    None -> #("anthropic-version", "2023-06-01")
  }
  adapter.new(
    provider: message.Anthropic,
    endpoint: "https://api.anthropic.com/v1",
    headers: fn() { [#("x-api-key", key()), version_header] },
    validate: fn() { require_key(key) },
    encode: fn(request, tools, format) {
      let request =
        adapter.Request(..request, messages: images_as_images(request.messages))
      use Nil <- result.try(admit_files(request.messages, pdf_only))
      use #(body, prefix) <- result.try(encode_anthropic_request(
        request,
        tools,
        format,
      ))
      Ok(adapter.Encoded("/messages", body, Some(prefix)))
    },
    project_tool_schema: schema.provider_schema,
    project_output_schema: schema.strict_output_schema,
    new_reducer: anthropic_reducer,
  )
}

pub fn google_adapter(
  key: fn() -> String,
  api_version: Option(String),
) -> adapter.Adapter {
  let optional_headers = case api_version {
    Some(value) -> [#("x-goog-api-version", value)]
    None -> []
  }
  adapter.new(
    provider: message.Google,
    endpoint: "https://generativelanguage.googleapis.com/v1beta",
    headers: fn() { [#("x-goog-api-key", key()), ..optional_headers] },
    validate: fn() { require_key(key) },
    encode: fn(request, tools, format) {
      use Nil <- result.try(admit_google_model(request.model))
      let request =
        adapter.Request(..request, messages: images_as_images(request.messages))
      use body <- result.try(encode_google_request(
        request,
        projected_tool_json(message.Google, tools),
        format,
      ))
      Ok(adapter.Encoded(google_path(request), body, None))
    },
    project_tool_schema: schema.google_function_parameters_schema,
    project_output_schema: schema.google_strict_output_schema,
    new_reducer: google_reducer,
  )
}

fn require_key(key: fn() -> String) -> Result(Nil, error.PrepareError) {
  case string.trim(key()) {
    "" -> Error(error.InvalidSetting(error.ApiKey, "the API key is empty"))
    _ -> Ok(Nil)
  }
}

/// The Google model is one segment of the request path, so it is admitted
/// only as a model id: ASCII letters, digits, `.`, `-`, `_` and `:`, and
/// never `.` or `..`. Anything else could add segments, a query or a
/// fragment and send the API key to another resource on the same origin.
fn admit_google_model(model: String) -> Result(Nil, error.PrepareError) {
  case
    model != ""
    && model != "."
    && model != ".."
    && model_id_bytes(bit_array.from_string(model))
  {
    True -> Ok(Nil)
    False ->
      Error(error.InvalidSetting(
        error.Model,
        "the model name may contain only ASCII letters, digits, '.', '-', '_' and ':'; omit the 'models/' prefix",
      ))
  }
}

fn model_id_bytes(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<byte, rest:bytes>> ->
      {
        { byte >= 0x41 && byte <= 0x5a }
        || { byte >= 0x61 && byte <= 0x7a }
        || { byte >= 0x30 && byte <= 0x39 }
        || byte == 0x2e
        || byte == 0x2d
        || byte == 0x5f
        || byte == 0x3a
      }
      && model_id_bytes(rest)
    _ -> False
  }
}

fn google_path(request: adapter.Request) -> String {
  "/models/" <> request.model <> ":streamGenerateContent?alt=sse"
}

fn projected_tool_json(
  identity: message.Provider,
  tools: List(adapter.ProjectedTool),
) -> List(json.Json) {
  list.map(tools, fn(tool) {
    let common = [
      #("name", json.string(tool.name)),
      #("description", json.string(tool.description)),
    ]
    case identity {
      message.OpenAI ->
        // Without `strict`, OpenAI normalizes a schema into strict mode
        // when it can, which would make optional arguments required. The
        // caller's schema is sent as given and the arguments are checked
        // against it locally (ADR 0021).
        json.object([
          #("type", json.string("function")),
          ..list.append(common, [
            #("parameters", tool.schema),
            #("strict", json.bool(False)),
          ])
        ])
      message.Anthropic ->
        json.object(list.append(common, [#("input_schema", tool.schema)]))
      message.Google ->
        json.object(
          list.append(common, [#("parametersJsonSchema", tool.schema)]),
        )
      message.Custom(_) -> json.object(common)
    }
  })
}

fn openai_reducer(limits: limits.Limits, _: Option(String)) -> adapter.Reducer {
  adapter.reducer(openai.new(limits), openai.step, fn(current) {
    map_builtin_terminal(openai.terminal(current))
  })
}

/// The replay data of a turn records `prefix`, the digest of the content
/// before it, beside its blocks: `{"prefix": digest, "blocks": [...]}`.
fn anthropic_reducer(
  limits: limits.Limits,
  prefix: Option(String),
) -> adapter.Reducer {
  adapter.reducer(anthropic.new(limits), anthropic.step, fn(current) {
    case map_builtin_terminal(anthropic.terminal(current)), prefix {
      Some(adapter.ToolCalls(text, calls, response_id, Some(blocks), usage)),
        Some(prefix)
      ->
        Some(adapter.ToolCalls(
          text,
          calls,
          response_id,
          Some(
            "{\"prefix\":"
            <> json.to_string(json.string(prefix))
            <> ",\"blocks\":"
            <> blocks
            <> "}",
          ),
          usage,
        ))
      terminal, _ -> terminal
    }
  })
}

fn google_reducer(limits: limits.Limits, _: Option(String)) -> adapter.Reducer {
  adapter.reducer(google.new(limits), google.step, fn(current) {
    map_builtin_terminal(google.terminal(current))
  })
}

fn map_builtin_terminal(
  terminal: Option(stream_types.TerminalOutcome),
) -> Option(adapter.Terminal) {
  case terminal {
    None -> None
    Some(stream_types.StreamFinished(outcome, usage)) ->
      Some(case outcome {
        stream_types.CompletedText(text) -> adapter.Text(text, usage)
        // A reducer reports no issues; the runtime admits the calls.
        stream_types.CompletedToolCalls(text, calls, response_id, _) ->
          adapter.ToolCalls(text, calls, response_id, None, usage)
        stream_types.CompletedToolCallsWithData(
          text,
          calls,
          response_id,
          data,
          _,
        ) -> adapter.ToolCalls(text, calls, response_id, Some(data), usage)
        stream_types.OutputLimited(text, calls) ->
          adapter.OutputLimited(text, calls, usage)
        stream_types.Refused(reason) -> adapter.Refusal(reason, usage)
        stream_types.UnrecognizedStop(reason, text, calls) ->
          adapter.UnrecognizedStop(reason, text, calls, usage)
      })
    // The reducer's EffectUnknown survives: a hosted effect may have
    // happened before the provider reported the failure.
    Some(stream_types.StreamFailed(failure, evidence)) ->
      Some(adapter.Failed(
        failure,
        None,
        evidence.classification == stream_types.EffectUnknown,
      ))
    Some(stream_types.StreamCancelledLocally(_)) ->
      Some(adapter.Failed(error.Cancelled, None, False))
  }
}

fn require_canonical_data(
  turn: message.AssistantTurn,
) -> Result(Nil, error.PrepareError) {
  case turn.provider_data {
    None -> Ok(Nil)
    Some(_) ->
      Error(invalid_data("this provider accepts no opaque assistant data"))
  }
}

/// Replay data comes back from the caller's stored history. Blueprint's
/// parser bounds its nesting, as it bounds every JSON text the library
/// parses; its size is already bounded by the provider metadata limit.
fn replay_limits() -> value.Limits {
  value.unlimited() |> value.with_max_depth(64)
}

/// Anthropic replay data: the list of block strings, or an object with the
/// recorded `prefix` digest and that list as `blocks`.
fn anthropic_replay_data(
  text: String,
) -> Result(#(Option(String), List(String)), Nil) {
  case value.parse(text, replay_limits()) {
    Ok(value.Array(_)) -> replay_strings(text) |> result.map(pair.new(None, _))
    Ok(value.Object(members)) ->
      case list.key_find(members, "prefix"), list.key_find(members, "blocks") {
        Ok(value.String(prefix)), Ok(value.Array(items)) ->
          list.try_map(items, fn(item) {
            case item {
              value.String(text) -> Ok(text)
              _ -> Error(Nil)
            }
          })
          |> result.map(pair.new(Some(prefix), _))
        _, _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// A JSON array of strings.
fn replay_strings(text: String) -> Result(List(String), Nil) {
  case value.parse(text, replay_limits()) {
    Ok(value.Array(items)) ->
      list.try_map(items, fn(item) {
        case item {
          value.String(text) -> Ok(text)
          _ -> Error(Nil)
        }
      })
    _ -> Error(Nil)
  }
}

/// The members of a JSON object.
fn replay_object(text: String) -> Result(List(#(String, value.Value)), Nil) {
  case value.parse(text, replay_limits()) {
    Ok(value.Object(members)) -> Ok(members)
    _ -> Error(Nil)
  }
}

fn string_member(
  members: List(#(String, value.Value)),
  name: String,
) -> Result(String, Nil) {
  case list.key_find(members, name) {
    Ok(value.String(text)) -> Ok(text)
    _ -> Error(Nil)
  }
}

fn invalid_data(reason: String) -> error.PrepareError {
  error.InvalidRequest(error.InvalidProviderData(reason))
}

/// A Google turn with signed provider data replays its raw parts after the
/// reducer confirms they carry exactly the turn's text and calls. A turn
/// without data, such as one the application wrote, is encoded from its
/// text and calls.
fn google_assistant_turn(
  turn: message.AssistantTurn,
) -> Result(String, error.PrepareError) {
  case turn.provider_data, turn.provider, turn.calls {
    None, Some(message.Google), [_, ..] ->
      Error(invalid_data("a Google turn with calls needs its provider data"))
    None, _, [] ->
      Ok(
        "{\"role\":\"model\",\"parts\":[{\"text\":"
        <> json.to_string(json.string(turn.text))
        <> "}]}",
      )
    None, _, calls -> Ok(google_tool_turn(turn.text, calls))
    Some(data), _, _ -> google_signed_turn(turn, data)
  }
}

fn google_signed_turn(
  turn: message.AssistantTurn,
  data: String,
) -> Result(String, error.PrepareError) {
  use parts <- result.try(
    replay_strings(data)
    |> result.replace_error(invalid_data(
      "Google data is not a list of parts nested at most 64 deep",
    )),
  )
  use _ <- result.try(
    list.try_map(parts, fn(part) {
      replay_object(part)
      |> result.replace_error(invalid_data(
        "a Google part is not an object nested at most 64 deep",
      ))
    }),
  )
  let payload =
    "{\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":["
    <> string.join(parts, ",")
    <> "]}}]}"
  // Request admission already checked caller limits. This pass verifies wire
  // meaning using the same reducer, with bounds derived from the bounded data.
  let bytes = bit_array.byte_size(bit_array.from_string(payload)) + 1
  let bounds =
    limits.Limits(
      ..limits.default(),
      active_blocks_limit: bytes,
      text_bytes_per_block_limit: bytes,
      total_text_bytes_limit: bytes,
      argument_bytes_per_call_limit: bytes,
      total_argument_bytes_limit: bytes,
      provider_metadata_bytes_limit: bytes,
    )
  let verified = case
    google.step(
      google.new(bounds),
      sse.ServerSentEvent(None, payload, None, None),
    )
  {
    Ok(#(reducer, _)) ->
      case google.terminal(reducer) {
        Some(stream_types.StreamFinished(
          stream_types.CompletedToolCallsWithData(text, calls, _, _, _),
          _,
        )) -> text == turn.text && calls == turn.calls
        _ -> False
      }
    Error(_) -> False
  }
  use Nil <- result.try(case verified {
    True -> Ok(Nil)
    False ->
      Error(invalid_data(
        "Google raw parts disagree with the turn's text or calls",
      ))
  })
  let signed =
    list.any(parts, fn(part) {
      case
        json.parse(
          part,
          decode.field("thoughtSignature", decode.string, decode.success),
        )
      {
        Ok(_) -> True
        Error(_) -> False
      }
    })
  case signed {
    True ->
      Ok("{\"role\":\"model\",\"parts\":[" <> string.join(parts, ",") <> "]}")
    False -> Ok(google_tool_turn(turn.text, turn.calls))
  }
}
