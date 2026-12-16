import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import llm_wire/error
import llm_wire/internal/ids
import llm_wire/internal/limits
import llm_wire/internal/sse
import llm_wire/internal/stream_types
import llm_wire/limit
import llm_wire/message

pub opaque type Reducer {
  Reducer(
    limits: limits.Limits,
    /// Uncached input only, as Anthropic reports it; cache reads and writes
    /// are added when usage is reported (ADR 0028).
    input_tokens: Int,
    cache_read_tokens: Option(Int),
    cache_write_tokens: Option(Int),
    output_tokens: Int,
    has_usage: Bool,
    thought_tokens: Option(Int),
    stop_reason: Option(String),
    response_id: Option(String),
    blocks: Dict(Int, BlockState),
    block_order: List(Int),
    active_blocks_count: Int,
    total_text_bytes: Int,
    total_argument_bytes: Int,
    response_bytes_observed: Bool,
    semantic_progress_observed: Bool,
    server_tool_observed: Bool,
    terminal_outcome: Option(stream_types.TerminalOutcome),
    seen_call_ids: List(String),
  )
}

type BlockState {
  TextBlock(text: String, is_closed: Bool)
  ToolUseBlock(
    call_id: String,
    name: String,
    arguments: String,
    is_closed: Bool,
  )
  ServerToolBlock(is_closed: Bool)
  /// A block of a type this reducer does not know. Anthropic adds block
  /// types over time, so its start, deltas and stop are accepted. It is not
  /// interpreted: `raw` is its `content_block` exactly as its start event
  /// sent it, which replay sends back unchanged and in place; its deltas
  /// are skipped. It still follows the block rules: one start per index, no
  /// delta after its stop, closed before the message ends.
  UnknownBlock(raw: String, is_closed: Bool)
  /// A thinking block: its text is reasoning progress, never answer text.
  /// Its text and signature are kept, because a tool round must send the
  /// block back unchanged (ADR 0024).
  ThinkingBlock(
    thinking: String,
    signature: String,
    bytes: Int,
    is_closed: Bool,
  )
  /// A redacted thinking block. Its encrypted data arrives whole in its
  /// start and is kept for the same reason.
  RedactedThinkingBlock(data: String, is_closed: Bool)
}

pub fn new(limits: limits.Limits) -> Reducer {
  Reducer(
    limits: limits,
    input_tokens: 0,
    cache_read_tokens: None,
    cache_write_tokens: None,
    output_tokens: 0,
    has_usage: False,
    thought_tokens: None,
    stop_reason: None,
    response_id: None,
    blocks: dict.new(),
    block_order: [],
    active_blocks_count: 0,
    total_text_bytes: 0,
    total_argument_bytes: 0,
    response_bytes_observed: False,
    semantic_progress_observed: False,
    server_tool_observed: False,
    terminal_outcome: None,
    seen_call_ids: [],
  )
}

pub fn server_tool_observed(reducer: Reducer) -> Bool {
  reducer.server_tool_observed
}

pub fn semantic_progress_observed(reducer: Reducer) -> Bool {
  reducer.semantic_progress_observed
}

pub fn retry_evidence(
  reducer: Reducer,
  fallback_classification: stream_types.RetryClassification,
) -> stream_types.RetryEvidence {
  let classification = case reducer.server_tool_observed {
    True -> stream_types.EffectUnknown
    False -> fallback_classification
  }
  stream_types.RetryEvidence(
    classification: classification,
    response_bytes_observed: reducer.response_bytes_observed,
    semantic_progress_observed: reducer.semantic_progress_observed,
  )
}

pub fn terminal(reducer: Reducer) -> Option(stream_types.TerminalOutcome) {
  reducer.terminal_outcome
}

pub fn step(
  reducer: Reducer,
  event: sse.ServerSentEvent,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  case reducer.terminal_outcome {
    Some(_) -> Error(error.Protocol("Event received after stream terminal"))
    None -> {
      let with_bytes = Reducer(..reducer, response_bytes_observed: True)
      case event.event {
        Some("message_start") -> handle_message_start(with_bytes, event.data)

        Some("content_block_start") ->
          handle_content_block_start(with_bytes, event.data)

        Some("content_block_delta") ->
          handle_content_block_delta(with_bytes, event.data)

        Some("content_block_stop") ->
          handle_content_block_stop(with_bytes, event.data)

        Some("message_delta") -> handle_message_delta(with_bytes, event.data)

        Some("message_stop") -> handle_message_stop(with_bytes, event.data)

        Some("ping") -> Ok(#(with_bytes, []))

        Some("error") -> handle_error_event(with_bytes, event.data)

        Some(other_event) -> {
          let event_bytes =
            bit_array.byte_size(bit_array.from_string(other_event))
          case event_bytes > with_bytes.limits.extension_bytes_limit {
            True ->
              Error(error.LimitExceeded(
                limit.ExtensionBytes,
                with_bytes.limits.extension_bytes_limit,
                event_bytes,
              ))
            False ->
              Ok(
                #(with_bytes, [
                  message.UnrecognizedEvent(
                    provider: "anthropic",
                    name: other_event,
                  ),
                ]),
              )
          }
        }

        None -> Ok(#(with_bytes, []))
      }
    }
  }
}

type MessageStartPayload {
  MessageStartPayload(
    id: Option(String),
    input_tokens: Int,
    cache: CacheTokens,
    output_tokens: Int,
  )
}

/// The cache parts of an Anthropic usage object: `Some` when the field is
/// present, zero included.
type CacheTokens {
  CacheTokens(read: Option(Int), write: Option(Int))
}

/// A reported token count is never negative; a usage report with one is
/// ignored whole, as on every built-in provider (ADR 0028). `counts` are the
/// report's other counts, absent ones as zero.
fn counts_are_valid(cache: CacheTokens, counts: List(Int)) -> Bool {
  list.all(
    [option.unwrap(cache.read, 0), option.unwrap(cache.write, 0), ..counts],
    fn(count) { count >= 0 },
  )
}

fn decode_cache_tokens() -> decode.Decoder(CacheTokens) {
  use read <- decode.optional_field(
    "cache_read_input_tokens",
    None,
    decode.optional(decode.int),
  )
  use write <- decode.optional_field(
    "cache_creation_input_tokens",
    None,
    decode.optional(decode.int),
  )
  decode.success(CacheTokens(read, write))
}

/// The usage to report: input counts every input token, cache reads and
/// writes included, and the total is input plus output (ADR 0028).
fn usage_of(
  reducer: Reducer,
  output_tokens: Int,
  thought_tokens: Option(Int),
) -> message.Usage {
  let input =
    reducer.input_tokens
    + option.unwrap(reducer.cache_read_tokens, 0)
    + option.unwrap(reducer.cache_write_tokens, 0)
  message.Usage(
    input_tokens: input,
    output_tokens: output_tokens,
    total_tokens: input + output_tokens,
    thought_tokens: thought_tokens,
    cache_read_tokens: reducer.cache_read_tokens,
    cache_write_tokens: reducer.cache_write_tokens,
  )
}

fn decode_message_start() -> decode.Decoder(MessageStartPayload) {
  use id <- decode.optional_field(
    "message",
    None,
    decode.optional_field("id", None, decode.optional(decode.string), fn(value) {
      decode.success(value)
    }),
  )
  use in_tok <- decode.subfield(
    ["message", "usage", "input_tokens"],
    decode.int,
  )
  use cache <- decode.optional_field(
    "message",
    CacheTokens(None, None),
    decode.optional_field(
      "usage",
      CacheTokens(None, None),
      decode_cache_tokens(),
      decode.success,
    ),
  )
  use out_tok <- decode.optional_field(
    "message",
    0,
    decode.optional_field(
      "usage",
      0,
      decode.optional_field("output_tokens", 0, decode.int, fn(o) {
        decode.success(o)
      }),
      fn(u) { decode.success(u) },
    ),
  )
  decode.success(MessageStartPayload(id, in_tok, cache, out_tok))
}

fn handle_message_start(
  reducer: Reducer,
  data: String,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  case json.parse(data, decode_message_start()) {
    Error(_) -> Error(error.Protocol("Malformed message_start payload"))
    // A usage report with a negative cache count is ignored (ADR 0028).
    Ok(payload) ->
      case
        counts_are_valid(payload.cache, [
          payload.input_tokens,
          payload.output_tokens,
        ])
      {
        True ->
          Ok(
            #(
              Reducer(
                ..reducer,
                input_tokens: payload.input_tokens,
                cache_read_tokens: payload.cache.read,
                cache_write_tokens: payload.cache.write,
                output_tokens: payload.output_tokens,
                has_usage: True,
                response_id: payload.id,
              ),
              [],
            ),
          )
        False -> Ok(#(Reducer(..reducer, response_id: payload.id), []))
      }
  }
}

type ContentBlockStartPayload {
  ContentBlockStartPayload(
    index: Int,
    block_type: String,
    id: Option(String),
    name: Option(String),
    signature: Option(String),
    data: Option(String),
  )
}

fn decode_content_block_start() -> decode.Decoder(ContentBlockStartPayload) {
  use index <- decode.field("index", decode.int)
  use block_type <- decode.subfield(["content_block", "type"], decode.string)
  // Only a known block type gives `id`, `name`, `signature` and `data` a
  // meaning; an unknown type may use those names for other values.
  use #(id, name, signature, data) <- decode.subfield(
    ["content_block"],
    block_fields(block_type),
  )
  decode.success(ContentBlockStartPayload(
    index,
    block_type,
    id,
    name,
    signature,
    data,
  ))
}

fn block_fields(
  block_type: String,
) -> decode.Decoder(
  #(Option(String), Option(String), Option(String), Option(String)),
) {
  case block_type {
    "tool_use" -> {
      use id <- optional_string("id")
      use name <- optional_string("name")
      decode.success(#(id, name, None, None))
    }
    "thinking" -> {
      use signature <- optional_string("signature")
      decode.success(#(None, None, signature, None))
    }
    "redacted_thinking" -> {
      use data <- optional_string("data")
      decode.success(#(None, None, None, data))
    }
    _ -> decode.success(#(None, None, None, None))
  }
}

fn optional_string(
  key: String,
  next: fn(Option(String)) -> decode.Decoder(a),
) -> decode.Decoder(a) {
  decode.optional_field(key, None, decode.optional(decode.string), next)
}

fn handle_content_block_start(
  reducer: Reducer,
  data: String,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  case json.parse(data, decode_content_block_start()) {
    Error(_) -> Error(error.Protocol("Malformed content_block_start payload"))
    Ok(payload) -> {
      case reducer.active_blocks_count >= reducer.limits.active_blocks_limit {
        True ->
          Error(error.LimitExceeded(
            limit.ActiveBlocks,
            reducer.limits.active_blocks_limit,
            reducer.active_blocks_count + 1,
          ))
        False -> {
          case dict.has_key(reducer.blocks, payload.index) {
            True ->
              Error(error.Protocol(
                "Duplicate content block index: "
                <> string.inspect(payload.index),
              ))
            False -> {
              let updated_order =
                list.append(reducer.block_order, [payload.index])
              case payload.block_type {
                "text" -> {
                  let updated_blocks =
                    dict.insert(
                      reducer.blocks,
                      payload.index,
                      TextBlock("", False),
                    )
                  Ok(
                    #(
                      Reducer(
                        ..reducer,
                        blocks: updated_blocks,
                        block_order: updated_order,
                        active_blocks_count: reducer.active_blocks_count + 1,
                      ),
                      [],
                    ),
                  )
                }
                "tool_use" -> {
                  case payload.id, payload.name {
                    Some(id_str), Some(name_str) -> {
                      case list.contains(reducer.seen_call_ids, id_str) {
                        True ->
                          Error(error.Protocol(
                            "Duplicate tool call id: " <> id_str,
                          ))
                        False -> {
                          case
                            ids.call_id(id_str),
                            ids.provider_tool_name(name_str)
                          {
                            Ok(call_id), Ok(tool_name) -> {
                              let updated_blocks =
                                dict.insert(
                                  reducer.blocks,
                                  payload.index,
                                  ToolUseBlock(call_id, tool_name, "", False),
                                )
                              let updated_seen_calls = [
                                id_str,
                                ..reducer.seen_call_ids
                              ]
                              Ok(
                                #(
                                  Reducer(
                                    ..reducer,
                                    blocks: updated_blocks,
                                    block_order: updated_order,
                                    seen_call_ids: updated_seen_calls,
                                    active_blocks_count: reducer.active_blocks_count
                                      + 1,
                                  ),
                                  [],
                                ),
                              )
                            }
                            Error(error), _ | _, Error(error) -> Error(error)
                          }
                        }
                      }
                    }
                    _, _ ->
                      Error(error.Protocol(
                        "tool_use content block missing id or name",
                      ))
                  }
                }
                "thinking" | "redacted_thinking" -> {
                  let block = case payload.block_type {
                    "thinking" ->
                      ThinkingBlock(
                        "",
                        option.unwrap(payload.signature, ""),
                        0,
                        False,
                      )
                    _ ->
                      RedactedThinkingBlock(
                        option.unwrap(payload.data, ""),
                        False,
                      )
                  }
                  let updated_blocks =
                    dict.insert(reducer.blocks, payload.index, block)
                  Ok(
                    #(
                      Reducer(
                        ..reducer,
                        blocks: updated_blocks,
                        block_order: updated_order,
                        active_blocks_count: reducer.active_blocks_count + 1,
                      ),
                      [],
                    ),
                  )
                }
                "server_tool_use" -> {
                  let updated_blocks =
                    dict.insert(
                      reducer.blocks,
                      payload.index,
                      ServerToolBlock(False),
                    )
                  Ok(
                    #(
                      Reducer(
                        ..reducer,
                        blocks: updated_blocks,
                        block_order: updated_order,
                        active_blocks_count: reducer.active_blocks_count + 1,
                        server_tool_observed: True,
                      ),
                      [],
                    ),
                  )
                }
                unknown -> {
                  use raw <- result.try(
                    raw_content_block(data)
                    |> result.replace_error(error.Protocol(
                      "Malformed content_block_start payload",
                    )),
                  )
                  use progress <- result.try(extension(
                    reducer,
                    "content_block_start:" <> unknown,
                  ))
                  Ok(#(
                    Reducer(
                      ..reducer,
                      blocks: dict.insert(
                        reducer.blocks,
                        payload.index,
                        UnknownBlock(raw, False),
                      ),
                      block_order: updated_order,
                      active_blocks_count: reducer.active_blocks_count + 1,
                    ),
                    progress,
                  ))
                }
              }
            }
          }
        }
      }
    }
  }
}

/// Report a block or delta type this reducer does not know as a bounded
/// provider extension, as an unknown named event is reported.
fn extension(
  reducer: Reducer,
  name: String,
) -> Result(List(message.Progress), error.Error) {
  let bytes = bit_array.byte_size(bit_array.from_string(name))
  case bytes > reducer.limits.extension_bytes_limit {
    True ->
      Error(error.LimitExceeded(
        limit.ExtensionBytes,
        reducer.limits.extension_bytes_limit,
        bytes,
      ))
    False -> Ok([message.UnrecognizedEvent(provider: "anthropic", name: name)])
  }
}

/// A delta whose type does not belong to its block. A type this reducer
/// knows from another kind of block contradicts the block and fails. Any
/// other type is new to this reducer and is skipped.
fn foreign_delta(
  reducer: Reducer,
  block: String,
  delta_type: String,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  case delta_type {
    "text_delta" | "input_json_delta" | "thinking_delta" | "signature_delta" ->
      Error(error.Protocol(
        "Delta type mismatch for " <> block <> " block: " <> delta_type,
      ))
    unknown -> {
      use progress <- result.try(extension(
        reducer,
        "content_block_delta:" <> unknown,
      ))
      Ok(#(reducer, progress))
    }
  }
}

type ContentBlockDeltaPayload {
  ContentBlockDeltaPayload(
    index: Int,
    delta_type: String,
    text: Option(String),
    thinking: Option(String),
    partial_json: Option(String),
    signature: Option(String),
  )
}

fn decode_content_block_delta() -> decode.Decoder(ContentBlockDeltaPayload) {
  use index <- decode.field("index", decode.int)
  use delta_type <- decode.subfield(["delta", "type"], decode.string)
  use text <- decode.optional_field(
    "delta",
    None,
    decode.optional_field("text", None, decode.optional(decode.string), fn(t) {
      decode.success(t)
    }),
  )
  use thinking <- decode.optional_field(
    "delta",
    None,
    decode.optional_field(
      "thinking",
      None,
      decode.optional(decode.string),
      fn(th) { decode.success(th) },
    ),
  )
  use partial_json <- decode.optional_field(
    "delta",
    None,
    decode.optional_field(
      "partial_json",
      None,
      decode.optional(decode.string),
      fn(pj) { decode.success(pj) },
    ),
  )
  use signature <- decode.optional_field(
    "delta",
    None,
    decode.optional_field(
      "signature",
      None,
      decode.optional(decode.string),
      decode.success,
    ),
  )
  decode.success(ContentBlockDeltaPayload(
    index,
    delta_type,
    text,
    thinking,
    partial_json,
    signature,
  ))
}

fn handle_content_block_delta(
  reducer: Reducer,
  data: String,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  case json.parse(data, decode_content_block_delta()) {
    Error(_) -> Error(error.Protocol("Malformed content_block_delta payload"))
    Ok(payload) -> {
      case dict.get(reducer.blocks, payload.index) {
        Error(Nil) ->
          Error(error.Protocol(
            "Unknown content block index: " <> string.inspect(payload.index),
          ))
        Ok(block) -> {
          case block {
            TextBlock(existing, is_closed) -> {
              case is_closed {
                True ->
                  Error(error.Protocol(
                    "Delta received after content_block_stop",
                  ))
                False -> {
                  case payload.delta_type {
                    "text_delta" -> {
                      let fragment = option.unwrap(payload.text, "")
                      let frag_bytes =
                        bit_array.byte_size(bit_array.from_string(fragment))
                      let block_bytes =
                        bit_array.byte_size(bit_array.from_string(existing))
                        + frag_bytes
                      let total_bytes = reducer.total_text_bytes + frag_bytes

                      case
                        block_bytes > reducer.limits.text_bytes_per_block_limit
                      {
                        True ->
                          Error(error.LimitExceeded(
                            limit.TextBytesPerBlock,
                            reducer.limits.text_bytes_per_block_limit,
                            block_bytes,
                          ))
                        False ->
                          case
                            total_bytes > reducer.limits.total_text_bytes_limit
                          {
                            True ->
                              Error(error.LimitExceeded(
                                limit.TotalTextBytes,
                                reducer.limits.total_text_bytes_limit,
                                total_bytes,
                              ))
                            False -> {
                              let updated_block =
                                TextBlock(existing <> fragment, False)
                              let updated_blocks =
                                dict.insert(
                                  reducer.blocks,
                                  payload.index,
                                  updated_block,
                                )
                              let progress = [
                                message.TextDelta(
                                  block_id: string.inspect(payload.index),
                                  text: fragment,
                                ),
                              ]
                              Ok(#(
                                Reducer(
                                  ..reducer,
                                  blocks: updated_blocks,
                                  total_text_bytes: total_bytes,
                                  semantic_progress_observed: True,
                                ),
                                progress,
                              ))
                            }
                          }
                      }
                    }
                    other -> foreign_delta(reducer, "text", other)
                  }
                }
              }
            }
            ThinkingBlock(thinking, signature, bytes, is_closed) ->
              thinking_delta(
                reducer,
                payload,
                thinking,
                signature,
                bytes,
                is_closed,
              )
            // Redacted thinking arrives whole: every known delta type is a
            // mismatch, and a type this reducer does not know is skipped.
            RedactedThinkingBlock(_, is_closed) ->
              case is_closed {
                True ->
                  Error(error.Protocol(
                    "Delta received after content_block_stop",
                  ))
                False ->
                  foreign_delta(
                    reducer,
                    "redacted_thinking",
                    payload.delta_type,
                  )
              }
            ToolUseBlock(call_id, name, existing_args, is_closed) -> {
              case is_closed {
                True ->
                  Error(error.Protocol(
                    "Delta received after content_block_stop",
                  ))
                False -> {
                  case payload.delta_type {
                    "input_json_delta" -> {
                      let fragment = case payload.partial_json {
                        Some(pj) -> pj
                        None -> ""
                      }
                      let frag_bytes =
                        bit_array.byte_size(bit_array.from_string(fragment))
                      let tool_bytes =
                        bit_array.byte_size(bit_array.from_string(existing_args))
                        + frag_bytes
                      let total_bytes =
                        reducer.total_argument_bytes + frag_bytes

                      case
                        tool_bytes
                        > reducer.limits.argument_bytes_per_call_limit
                      {
                        True ->
                          Error(error.LimitExceeded(
                            limit.ArgumentBytesPerCall,
                            reducer.limits.argument_bytes_per_call_limit,
                            tool_bytes,
                          ))
                        False ->
                          case
                            total_bytes
                            > reducer.limits.total_argument_bytes_limit
                          {
                            True ->
                              Error(error.LimitExceeded(
                                limit.TotalArgumentBytes,
                                reducer.limits.total_argument_bytes_limit,
                                total_bytes,
                              ))
                            False -> {
                              let updated_block =
                                ToolUseBlock(
                                  call_id,
                                  name,
                                  existing_args <> fragment,
                                  False,
                                )
                              let updated_blocks =
                                dict.insert(
                                  reducer.blocks,
                                  payload.index,
                                  updated_block,
                                )
                              Ok(
                                #(
                                  Reducer(
                                    ..reducer,
                                    blocks: updated_blocks,
                                    total_argument_bytes: total_bytes,
                                    semantic_progress_observed: True,
                                  ),
                                  case fragment {
                                    "" -> []
                                    _ -> [
                                      message.ToolArgumentsDelta(
                                        call_id,
                                        fragment,
                                      ),
                                    ]
                                  },
                                ),
                              )
                            }
                          }
                      }
                    }
                    other -> foreign_delta(reducer, "tool_use", other)
                  }
                }
              }
            }
            ServerToolBlock(is_closed) | UnknownBlock(_, is_closed) -> {
              case is_closed {
                True ->
                  Error(error.Protocol(
                    "Delta received after content_block_stop",
                  ))
                False -> Ok(#(reducer, []))
              }
            }
          }
        }
      }
    }
  }
}

/// A thinking delta is reasoning progress under the text limits; a signature
/// delta extends the block's signature. Both are kept for replay; the turn's
/// replay data is bounded by `ProviderMetadataBytes` at the terminal.
fn thinking_delta(
  reducer: Reducer,
  payload: ContentBlockDeltaPayload,
  thinking: String,
  signature: String,
  bytes: Int,
  is_closed: Bool,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  case is_closed, payload.delta_type {
    True, _ -> Error(error.Protocol("Delta received after content_block_stop"))
    False, "signature_delta" ->
      Ok(
        #(
          Reducer(
            ..reducer,
            blocks: dict.insert(
              reducer.blocks,
              payload.index,
              ThinkingBlock(
                thinking,
                signature <> option.unwrap(payload.signature, ""),
                bytes,
                False,
              ),
            ),
          ),
          [],
        ),
      )
    False, "thinking_delta" -> {
      let fragment = option.unwrap(payload.thinking, "")
      let fragment_bytes = bit_array.byte_size(bit_array.from_string(fragment))
      let block_bytes = bytes + fragment_bytes
      let total_bytes = reducer.total_text_bytes + fragment_bytes
      case
        block_bytes > reducer.limits.text_bytes_per_block_limit,
        total_bytes > reducer.limits.total_text_bytes_limit
      {
        True, _ ->
          Error(error.LimitExceeded(
            limit.TextBytesPerBlock,
            reducer.limits.text_bytes_per_block_limit,
            block_bytes,
          ))
        _, True ->
          Error(error.LimitExceeded(
            limit.TotalTextBytes,
            reducer.limits.total_text_bytes_limit,
            total_bytes,
          ))
        False, False ->
          Ok(
            #(
              Reducer(
                ..reducer,
                blocks: dict.insert(
                  reducer.blocks,
                  payload.index,
                  ThinkingBlock(
                    thinking <> fragment,
                    signature,
                    block_bytes,
                    False,
                  ),
                ),
                total_text_bytes: total_bytes,
                semantic_progress_observed: True,
              ),
              [
                message.ReasoningDelta(
                  block_id: string.inspect(payload.index),
                  text: fragment,
                ),
              ],
            ),
          )
      }
    }
    False, other -> foreign_delta(reducer, "thinking", other)
  }
}

type ContentBlockStopPayload {
  ContentBlockStopPayload(index: Int)
}

fn decode_content_block_stop() -> decode.Decoder(ContentBlockStopPayload) {
  use index <- decode.field("index", decode.int)
  decode.success(ContentBlockStopPayload(index))
}

fn handle_content_block_stop(
  reducer: Reducer,
  data: String,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  case json.parse(data, decode_content_block_stop()) {
    Error(_) -> Error(error.Protocol("Malformed content_block_stop payload"))
    Ok(payload) -> {
      case dict.get(reducer.blocks, payload.index) {
        Error(Nil) ->
          Error(error.Protocol(
            "Unknown content block index: " <> string.inspect(payload.index),
          ))
        Ok(block) -> {
          case block {
            TextBlock(text, is_closed) -> {
              case is_closed {
                True -> Error(error.Protocol("Duplicate content_block_stop"))
                False -> {
                  let updated_blocks =
                    dict.insert(
                      reducer.blocks,
                      payload.index,
                      TextBlock(text, True),
                    )
                  Ok(#(Reducer(..reducer, blocks: updated_blocks), []))
                }
              }
            }
            ToolUseBlock(call_id, name, args, is_closed) -> {
              case is_closed {
                True -> Error(error.Protocol("Duplicate content_block_stop"))
                False -> {
                  // Catalog and schema admission belong to the runtime's
                  // terminal check, which may report rather than reject.
                  let updated_blocks =
                    dict.insert(
                      reducer.blocks,
                      payload.index,
                      ToolUseBlock(call_id, name, args, True),
                    )
                  Ok(
                    #(
                      Reducer(
                        ..reducer,
                        blocks: updated_blocks,
                        semantic_progress_observed: True,
                      ),
                      [],
                    ),
                  )
                }
              }
            }
            ServerToolBlock(is_closed) -> {
              case is_closed {
                True -> Error(error.Protocol("Duplicate content_block_stop"))
                False -> {
                  let updated_blocks =
                    dict.insert(
                      reducer.blocks,
                      payload.index,
                      ServerToolBlock(True),
                    )
                  Ok(#(Reducer(..reducer, blocks: updated_blocks), []))
                }
              }
            }
            UnknownBlock(raw, is_closed) -> {
              case is_closed {
                True -> Error(error.Protocol("Duplicate content_block_stop"))
                False ->
                  Ok(
                    #(
                      Reducer(
                        ..reducer,
                        blocks: dict.insert(
                          reducer.blocks,
                          payload.index,
                          UnknownBlock(raw, True),
                        ),
                      ),
                      [],
                    ),
                  )
              }
            }
            ThinkingBlock(thinking, signature, bytes, is_closed) -> {
              case is_closed {
                True -> Error(error.Protocol("Duplicate content_block_stop"))
                False -> {
                  let updated_blocks =
                    dict.insert(
                      reducer.blocks,
                      payload.index,
                      ThinkingBlock(thinking, signature, bytes, True),
                    )
                  Ok(#(Reducer(..reducer, blocks: updated_blocks), []))
                }
              }
            }
            RedactedThinkingBlock(data, is_closed) -> {
              case is_closed {
                True -> Error(error.Protocol("Duplicate content_block_stop"))
                False -> {
                  let updated_blocks =
                    dict.insert(
                      reducer.blocks,
                      payload.index,
                      RedactedThinkingBlock(data, True),
                    )
                  Ok(#(Reducer(..reducer, blocks: updated_blocks), []))
                }
              }
            }
          }
        }
      }
    }
  }
}

type MessageDeltaPayload {
  MessageDeltaPayload(
    stop_reason: Option(String),
    output_tokens: Option(Int),
    thinking_tokens: Option(Int),
    input_tokens: Option(Int),
    cache: CacheTokens,
  )
}

fn decode_message_delta() -> decode.Decoder(MessageDeltaPayload) {
  use stop_reason <- decode.optional_field(
    "delta",
    None,
    decode.optional_field(
      "stop_reason",
      None,
      decode.optional(decode.string),
      fn(sr) { decode.success(sr) },
    ),
  )
  use output_tokens <- decode.optional_field(
    "usage",
    None,
    decode.optional_field(
      "output_tokens",
      None,
      decode.optional(decode.int),
      fn(ot) { decode.success(ot) },
    ),
  )
  use thinking_tokens <- decode.optional_field(
    "usage",
    None,
    // The details member may be absent or null.
    decode.optional_field(
      "output_tokens_details",
      None,
      decode.optional(decode.optional_field(
        "thinking_tokens",
        None,
        decode.optional(decode.int),
        decode.success,
      )),
      fn(details) { decode.success(option.flatten(details)) },
    ),
  )
  use input_tokens <- decode.optional_field(
    "usage",
    None,
    decode.optional_field(
      "input_tokens",
      None,
      decode.optional(decode.int),
      decode.success,
    ),
  )
  use cache <- decode.optional_field(
    "usage",
    CacheTokens(None, None),
    decode_cache_tokens(),
  )
  decode.success(MessageDeltaPayload(
    stop_reason,
    output_tokens,
    thinking_tokens,
    input_tokens,
    cache,
  ))
}

fn handle_message_delta(
  reducer: Reducer,
  data: String,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  case json.parse(data, decode_message_delta()) {
    Error(_) -> Error(error.Protocol("Malformed message_delta payload"))
    Ok(payload) -> {
      let updated_stop_reason = case payload.stop_reason {
        Some(sr) -> Some(sr)
        None -> reducer.stop_reason
      }
      // Each usage report replaces the previous one; Anthropic reports the
      // thinking part of `output_tokens` on the final delta (ADR 0020).
      // A delta may also restate the input and its cache parts; a reported
      // count replaces the one from message_start. A report with a negative
      // count is ignored whole (ADR 0028). Without a valid message_start
      // report, a delta is usage only when it restates the input: an output
      // count alone would report an input of 0 that nobody measured.
      let usage_valid =
        counts_are_valid(payload.cache, [
          option.unwrap(payload.input_tokens, 0),
          option.unwrap(payload.output_tokens, 0),
          option.unwrap(payload.thinking_tokens, 0),
        ])
        && { reducer.has_usage || option.is_some(payload.input_tokens) }
      let reducer = case usage_valid {
        True ->
          Reducer(
            ..reducer,
            has_usage: True,
            input_tokens: option.unwrap(
              payload.input_tokens,
              reducer.input_tokens,
            ),
            cache_read_tokens: option.or(
              payload.cache.read,
              reducer.cache_read_tokens,
            ),
            cache_write_tokens: option.or(
              payload.cache.write,
              reducer.cache_write_tokens,
            ),
          )
        False -> reducer
      }
      let #(updated_out_tokens, updated_thought, progress) = case
        payload.output_tokens
      {
        Some(ot) if usage_valid -> {
          let usage = usage_of(reducer, ot, payload.thinking_tokens)
          #(ot, payload.thinking_tokens, [message.UsageUpdate(usage)])
        }
        _ -> #(reducer.output_tokens, reducer.thought_tokens, [])
      }

      Ok(#(
        Reducer(
          ..reducer,
          stop_reason: updated_stop_reason,
          output_tokens: updated_out_tokens,
          thought_tokens: updated_thought,
          semantic_progress_observed: True,
        ),
        progress,
      ))
    }
  }
}

fn handle_message_stop(
  reducer: Reducer,
  _data: String,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  // Check that all blocks are closed
  case check_all_blocks_closed(reducer.blocks) {
    Error(err) -> Error(err)
    Ok(Nil) -> {
      let all_text =
        list.filter_map(reducer.block_order, fn(idx) {
          case dict.get(reducer.blocks, idx) {
            Ok(TextBlock(t, _)) -> Ok(t)
            _ -> Error(Nil)
          }
        })
        |> string.join("")

      let all_calls =
        list.filter_map(reducer.block_order, fn(idx) {
          case dict.get(reducer.blocks, idx) {
            Ok(ToolUseBlock(cid, name, args, _)) ->
              Ok(message.ToolCall(
                id: cid,
                name: name,
                arguments_json: args,
                provider_id: Some(cid),
                provider_state: None,
              ))
            _ -> Error(Nil)
          }
        })

      let final_usage = case reducer.has_usage {
        True ->
          Some(usage_of(reducer, reducer.output_tokens, reducer.thought_tokens))
        False -> None
      }

      let retry_evidence =
        retry_evidence(reducer, stream_types.RequestMayHaveReachedProvider)
      let terminal = case reducer.stop_reason {
        // `model_context_window_exceeded`: the answer filled the model's
        // context window before `max_tokens`; the output was cut all the same.
        Some("max_tokens") | Some("model_context_window_exceeded") ->
          stream_types.StreamFinished(
            stream_types.OutputLimited(all_text, all_calls),
            final_usage,
          )
        Some("tool_use") ->
          stream_types.StreamFinished(
            case replay_data(reducer) {
              None ->
                stream_types.CompletedToolCalls(
                  all_text,
                  all_calls,
                  reducer.response_id,
                  [],
                )
              Some(data) ->
                stream_types.CompletedToolCallsWithData(
                  all_text,
                  all_calls,
                  reducer.response_id,
                  data,
                  [],
                )
            },
            final_usage,
          )
        // Anthropic's streaming classifiers stopped the output.
        Some("refusal") ->
          stream_types.StreamFailed(
            error.ContentFiltered(error.InOutput, "refusal"),
            retry_evidence,
          )
        // `stop_sequence` is the model writing one of the caller's stop
        // sequences: a normal end, with the text before the sequence as the
        // answer.
        Some("end_turn" as reason) | Some("stop_sequence" as reason) ->
          case all_calls {
            [] ->
              stream_types.StreamFinished(
                stream_types.CompletedText(all_text),
                final_usage,
              )
            _ ->
              stream_types.StreamFailed(
                error.Provider(
                  code: Some(reason),
                  message: "Tool calls ended without the provider tool_use stop reason",
                ),
                retry_evidence,
              )
          }
        Some("pause_turn") ->
          stream_types.StreamFailed(
            error.Provider(
              code: Some("pause_turn"),
              message: "Provider paused for a hosted effect outside the application tool contract",
            ),
            retry_evidence,
          )
        // A stop reason added after this version: the caller decides what
        // it means for the text and calls that arrived.
        Some(other) ->
          stream_types.StreamFinished(
            stream_types.UnrecognizedStop(other, all_text, all_calls),
            final_usage,
          )
        None ->
          stream_types.StreamFailed(
            error.Provider(
              code: None,
              message: "Anthropic message_stop arrived without a stop reason",
            ),
            retry_evidence,
          )
      }

      Ok(
        #(
          Reducer(
            ..reducer,
            terminal_outcome: Some(terminal),
            semantic_progress_observed: True,
          ),
          [],
        ),
      )
    }
  }
}

/// The turn's content blocks in order, as replay data, when it has a block
/// that must come back unchanged. Anthropic requires a tool-requesting
/// turn's thinking and redacted thinking blocks to come back unchanged and
/// in place, and a block of a type this version does not know is sent back
/// exactly as received, so the data keeps every block the next request
/// sends: thinking with its signature, redacted thinking with its data, an
/// unknown block's raw JSON, non-empty text, and each tool call by id and
/// name, whose input the encoder writes from the turn's call. A turn with
/// none of the first three needs no data and has none.
fn replay_data(reducer: Reducer) -> Option(String) {
  let blocks =
    list.filter_map(reducer.block_order, fn(index) {
      case dict.get(reducer.blocks, index) {
        Ok(ThinkingBlock(thinking, signature, _, _)) ->
          Ok(#(
            True,
            json.object([
              #("type", json.string("thinking")),
              #("thinking", json.string(thinking)),
              #("signature", json.string(signature)),
            ])
              |> json.to_string,
          ))
        Ok(RedactedThinkingBlock(data, _)) ->
          Ok(#(
            True,
            json.object([
              #("type", json.string("redacted_thinking")),
              #("data", json.string(data)),
            ])
              |> json.to_string,
          ))
        Ok(UnknownBlock(raw, _)) -> Ok(#(True, raw))
        Ok(TextBlock("", _)) -> Error(Nil)
        Ok(TextBlock(text, _)) ->
          Ok(#(
            False,
            json.object([
              #("type", json.string("text")),
              #("text", json.string(text)),
            ])
              |> json.to_string,
          ))
        Ok(ToolUseBlock(call_id, name, _, _)) ->
          Ok(#(
            False,
            json.object([
              #("type", json.string("tool_use")),
              #("id", json.string(call_id)),
              #("name", json.string(name)),
            ])
              |> json.to_string,
          ))
        Ok(ServerToolBlock(_)) | Error(Nil) -> Error(Nil)
      }
    })
  case list.any(blocks, fn(block) { block.0 }) {
    False -> None
    True ->
      Some(
        json.array(blocks, fn(block) { json.string(block.1) }) |> json.to_string,
      )
  }
}

/// The text of the `content_block` member of a content_block_start event,
/// byte for byte as the provider sent it. The event has already parsed as
/// JSON with an object there, so only its span is found: the member at the
/// top level whose key is `content_block`, up to its closing brace.
fn raw_content_block(event: String) -> Result(String, Nil) {
  let bytes = <<event:utf8>>
  use start <- result.try(find_content_block(bytes, 0, 0))
  use rest <- result.try(bit_array.slice(
    bytes,
    start,
    bit_array.byte_size(bytes) - start,
  ))
  use length <- result.try(object_length(rest, 0, 0))
  bit_array.slice(bytes, start, length) |> result.try(bit_array.to_string)
}

/// The offset of the value of the top-level `content_block` member.
fn find_content_block(rest: BitArray, at: Int, depth: Int) -> Result(Int, Nil) {
  case rest {
    <<"\"":utf8, tail:bytes>> -> {
      use #(length, after) <- result.try(string_length(tail, 0))
      let key = bit_array.slice(tail, 0, length - 1)
      case depth == 1 && key == Ok(<<"content_block":utf8>>) {
        True ->
          case value_start(after, at + 1 + length) {
            Ok(start) -> Ok(start)
            Error(Nil) -> find_content_block(after, at + 1 + length, depth)
          }
        False -> find_content_block(after, at + 1 + length, depth)
      }
    }
    <<"{":utf8, tail:bytes>> | <<"[":utf8, tail:bytes>> ->
      find_content_block(tail, at + 1, depth + 1)
    <<"}":utf8, tail:bytes>> | <<"]":utf8, tail:bytes>> ->
      find_content_block(tail, at + 1, depth - 1)
    <<_, tail:bytes>> -> find_content_block(tail, at + 1, depth)
    _ -> Error(Nil)
  }
}

/// The offset after a member key's colon and the whitespace around it.
fn value_start(rest: BitArray, at: Int) -> Result(Int, Nil) {
  case skip_space(rest, at) {
    #(<<":":utf8, tail:bytes>>, at) -> Ok(skip_space(tail, at + 1).1)
    _ -> Error(Nil)
  }
}

fn skip_space(rest: BitArray, at: Int) -> #(BitArray, Int) {
  case rest {
    <<" ":utf8, tail:bytes>>
    | <<"\t":utf8, tail:bytes>>
    | <<"\n":utf8, tail:bytes>>
    | <<"\r":utf8, tail:bytes>> -> skip_space(tail, at + 1)
    _ -> #(rest, at)
  }
}

/// The byte length of a string's remaining text, closing quote included,
/// and what follows it.
fn string_length(rest: BitArray, length: Int) -> Result(#(Int, BitArray), Nil) {
  case rest {
    <<"\\":utf8, _, tail:bytes>> -> string_length(tail, length + 2)
    <<"\"":utf8, tail:bytes>> -> Ok(#(length + 1, tail))
    <<_, tail:bytes>> -> string_length(tail, length + 1)
    _ -> Error(Nil)
  }
}

/// The byte length of the object or array that starts `rest`.
fn object_length(rest: BitArray, length: Int, depth: Int) -> Result(Int, Nil) {
  case rest {
    <<"\"":utf8, tail:bytes>> -> {
      use #(string, after) <- result.try(string_length(tail, 0))
      object_length(after, length + 1 + string, depth)
    }
    <<"{":utf8, tail:bytes>> | <<"[":utf8, tail:bytes>> ->
      object_length(tail, length + 1, depth + 1)
    <<"}":utf8, tail:bytes>> | <<"]":utf8, tail:bytes>> ->
      case depth {
        1 -> Ok(length + 1)
        _ -> object_length(tail, length + 1, depth - 1)
      }
    <<_, tail:bytes>> -> object_length(tail, length + 1, depth)
    _ -> Error(Nil)
  }
}

type ErrorPayload {
  ErrorPayload(error_type: String, message: String)
}

fn decode_error_payload() -> decode.Decoder(ErrorPayload) {
  use error_type <- decode.subfield(["error", "type"], decode.string)
  use message <- decode.subfield(["error", "message"], decode.string)
  decode.success(ErrorPayload(error_type, message))
}

fn handle_error_event(
  reducer: Reducer,
  data: String,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  case json.parse(data, decode_error_payload()) {
    Error(_) -> Error(error.Protocol("Malformed error event payload"))
    Ok(err) -> {
      let classification = case reducer.server_tool_observed {
        True -> stream_types.EffectUnknown
        False -> stream_types.RequestMayHaveReachedProvider
      }
      let retry_evidence =
        stream_types.RetryEvidence(
          classification: classification,
          response_bytes_observed: reducer.response_bytes_observed,
          semantic_progress_observed: reducer.semantic_progress_observed,
        )
      let terminal =
        stream_types.StreamFailed(
          error: error.Provider(
            code: Some(err.error_type),
            message: err.message,
          ),
          retry: retry_evidence,
        )
      Ok(#(Reducer(..reducer, terminal_outcome: Some(terminal)), []))
    }
  }
}

fn check_all_blocks_closed(
  blocks: Dict(Int, BlockState),
) -> Result(Nil, error.Error) {
  dict.fold(blocks, Ok(Nil), fn(acc, idx, block) {
    case acc {
      Error(e) -> Error(e)
      Ok(Nil) -> {
        let is_closed = case block {
          TextBlock(_, closed) -> closed
          ToolUseBlock(_, _, _, closed) -> closed
          ServerToolBlock(closed) -> closed
          ThinkingBlock(_, _, _, closed) -> closed
          RedactedThinkingBlock(_, closed) -> closed
          UnknownBlock(_, closed) -> closed
        }
        case is_closed {
          True -> Ok(Nil)
          False ->
            Error(error.Protocol(
              "Content block incomplete at message_stop: index "
              <> string.inspect(idx),
            ))
        }
      }
    }
  })
}
