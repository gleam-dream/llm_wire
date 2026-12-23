import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import llm_wire/error
import llm_wire/internal/adapter
import llm_wire/internal/ids
import llm_wire/internal/limits
import llm_wire/internal/sse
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
    blocks: Dict(Int, Block),
    block_order: List(Int),
    total_text_bytes: Int,
    total_argument_bytes: Int,
    server_tool_observed: Bool,
    terminal_outcome: Option(adapter.Terminal),
    seen_call_ids: List(String),
  )
}

/// A block and whether its stop arrived. A block follows one set of rules
/// whatever its kind: one start per index, no delta after its stop, closed
/// before the message ends.
type Block {
  Block(kind: BlockKind, is_closed: Bool)
}

type BlockKind {
  TextBlock(text: String)
  ToolUseBlock(call_id: String, name: String, arguments: String)
  ServerToolBlock
  /// A block of a type this reducer does not know. Anthropic adds block
  /// types over time, so its start, deltas and stop are accepted. It is not
  /// interpreted: `raw` is its `content_block` exactly as its start event
  /// sent it, which replay sends back unchanged and in place; its deltas
  /// are skipped.
  UnknownBlock(raw: String)
  /// A thinking block: its text is reasoning progress, never answer text.
  /// Its text and signature are kept, because a tool round must send the
  /// block back unchanged (ADR 0024).
  ThinkingBlock(thinking: String, signature: String, bytes: Int)
  /// A redacted thinking block. Its encrypted data arrives whole in its
  /// start and is kept for the same reason.
  RedactedThinkingBlock(data: String)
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
    total_text_bytes: 0,
    total_argument_bytes: 0,
    server_tool_observed: False,
    terminal_outcome: None,
    seen_call_ids: [],
  )
}

/// A failure after a server tool started leaves the tool's effect unknown.
/// Its usage is what Anthropic reported so far, which before the final
/// `message_delta` counts only part of the output.
fn failed(reducer: Reducer, problem: error.Error) -> adapter.Terminal {
  adapter.Failed(problem, reported_usage(reducer), reducer.server_tool_observed)
}

pub fn terminal(reducer: Reducer) -> Option(adapter.Terminal) {
  reducer.terminal_outcome
}

/// Reports the counts Anthropic gave so far, from `message_start` on.
pub fn step(
  reducer: Reducer,
  event: sse.ServerSentEvent,
) -> adapter.Step(Reducer) {
  let next = reduce(reducer, event)
  let usage = case next {
    Ok(#(reducer, _)) -> reported_usage(reducer)
    Error(_) -> None
  }
  adapter.Step(usage:, next:)
}

fn reduce(
  reducer: Reducer,
  event: sse.ServerSentEvent,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  case reducer.terminal_outcome {
    Some(_) -> Error(error.Protocol("Event received after stream terminal"))
    None -> {
      case event.event {
        Some("message_start") -> handle_message_start(reducer, event.data)

        Some("content_block_start") ->
          handle_content_block_start(reducer, event.data)

        Some("content_block_delta") ->
          handle_content_block_delta(reducer, event.data)

        Some("content_block_stop") ->
          handle_content_block_stop(reducer, event.data)

        Some("message_delta") -> handle_message_delta(reducer, event.data)

        Some("message_stop") -> handle_message_stop(reducer, event.data)

        Some("ping") -> Ok(#(reducer, []))

        Some("error") -> handle_error_event(reducer, event.data)

        Some(other_event) -> {
          let event_bytes =
            bit_array.byte_size(bit_array.from_string(other_event))
          case event_bytes > reducer.limits.extension_bytes_limit {
            True ->
              Error(error.LimitExceeded(
                limit.ExtensionBytes,
                reducer.limits.extension_bytes_limit,
                event_bytes,
              ))
            False ->
              Ok(
                #(reducer, [
                  message.UnrecognizedEvent(
                    provider: "anthropic",
                    name: other_event,
                  ),
                ]),
              )
          }
        }

        None -> Ok(#(reducer, []))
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

fn reported_usage(reducer: Reducer) -> Option(message.Usage) {
  case reducer.has_usage {
    True ->
      Some(usage_of(reducer, reducer.output_tokens, reducer.thought_tokens))
    False -> None
  }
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
  use payload <- result.try(
    json.parse(data, decode_content_block_start())
    |> result.replace_error(error.Protocol(
      "Malformed content_block_start payload",
    )),
  )
  // The limit counts every block of the response, closed ones included.
  let started = dict.size(reducer.blocks)
  use <- bool.guard(
    started >= reducer.limits.active_blocks_limit,
    Error(error.LimitExceeded(
      limit.ActiveBlocks,
      reducer.limits.active_blocks_limit,
      started + 1,
    )),
  )
  use <- bool.guard(
    dict.has_key(reducer.blocks, payload.index),
    Error(error.Protocol(
      "Duplicate content block index: " <> string.inspect(payload.index),
    )),
  )
  let open = fn(reducer, kind) {
    Reducer(
      ..put_block(reducer, payload.index, Block(kind, False)),
      block_order: list.append(reducer.block_order, [payload.index]),
    )
  }
  case payload.block_type {
    "text" -> Ok(#(open(reducer, TextBlock("")), []))
    "tool_use" -> {
      case payload.id, payload.name {
        Some(id), Some(name) -> {
          use <- bool.guard(
            list.contains(reducer.seen_call_ids, id),
            Error(error.Protocol("Duplicate tool call id: " <> id)),
          )
          use call_id <- result.try(ids.call_id(id))
          use tool_name <- result.try(ids.provider_tool_name(name))
          let reducer =
            Reducer(..reducer, seen_call_ids: [id, ..reducer.seen_call_ids])
          Ok(#(open(reducer, ToolUseBlock(call_id, tool_name, "")), []))
        }
        _, _ ->
          Error(error.Protocol("tool_use content block missing id or name"))
      }
    }
    "thinking" -> {
      let signature = option.unwrap(payload.signature, "")
      Ok(#(open(reducer, ThinkingBlock("", signature, 0)), []))
    }
    "redacted_thinking" -> {
      let data = option.unwrap(payload.data, "")
      Ok(#(open(reducer, RedactedThinkingBlock(data)), []))
    }
    "server_tool_use" -> {
      let reducer = Reducer(..reducer, server_tool_observed: True)
      Ok(#(open(reducer, ServerToolBlock), []))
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
      Ok(#(open(reducer, UnknownBlock(raw)), progress))
    }
  }
}

fn put_block(reducer: Reducer, index: Int, block: Block) -> Reducer {
  Reducer(..reducer, blocks: dict.insert(reducer.blocks, index, block))
}

/// The block a delta or stop names, while it is open.
fn open_block(
  reducer: Reducer,
  index: Int,
  closed closed: String,
) -> Result(BlockKind, error.Error) {
  case dict.get(reducer.blocks, index) {
    Error(Nil) ->
      Error(error.Protocol(
        "Unknown content block index: " <> string.inspect(index),
      ))
    Ok(Block(is_closed: True, ..)) -> Error(error.Protocol(closed))
    Ok(Block(kind:, is_closed: False)) -> Ok(kind)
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
  use payload <- result.try(
    json.parse(data, decode_content_block_delta())
    |> result.replace_error(error.Protocol(
      "Malformed content_block_delta payload",
    )),
  )
  use block <- result.try(open_block(
    reducer,
    payload.index,
    closed: "Delta received after content_block_stop",
  ))
  let block_id = string.inspect(payload.index)
  let update = fn(reducer, kind) {
    put_block(reducer, payload.index, Block(kind, False))
  }
  case block, payload.delta_type {
    TextBlock(existing), "text_delta" -> {
      let fragment = option.unwrap(payload.text, "")
      use #(reducer, _) <- result.try(add_text_bytes(
        reducer,
        string_bytes(existing),
        fragment,
      ))
      Ok(
        #(update(reducer, TextBlock(existing <> fragment)), [
          message.TextDelta(block_id:, text: fragment),
        ]),
      )
    }
    TextBlock(_), other -> foreign_delta(reducer, "text", other)
    // Thinking is reasoning progress under the text limits; a signature
    // delta extends the block's signature. Both are kept for replay; the
    // turn's replay data is bounded by `ProviderMetadataBytes` at the
    // terminal.
    ThinkingBlock(thinking, signature, bytes), "thinking_delta" -> {
      let fragment = option.unwrap(payload.thinking, "")
      use #(reducer, bytes) <- result.try(add_text_bytes(
        reducer,
        bytes,
        fragment,
      ))
      Ok(
        #(
          update(reducer, ThinkingBlock(thinking <> fragment, signature, bytes)),
          [message.ReasoningDelta(block_id:, text: fragment)],
        ),
      )
    }
    ThinkingBlock(thinking, signature, bytes), "signature_delta" -> {
      let signature = signature <> option.unwrap(payload.signature, "")
      Ok(#(update(reducer, ThinkingBlock(thinking, signature, bytes)), []))
    }
    ThinkingBlock(..), other -> foreign_delta(reducer, "thinking", other)
    // Redacted thinking arrives whole: every known delta type is a
    // mismatch, and a type this reducer does not know is skipped.
    RedactedThinkingBlock(_), other ->
      foreign_delta(reducer, "redacted_thinking", other)
    ToolUseBlock(call_id, name, existing), "input_json_delta" -> {
      let fragment = option.unwrap(payload.partial_json, "")
      let call_bytes = string_bytes(existing) + string_bytes(fragment)
      let total_bytes = reducer.total_argument_bytes + string_bytes(fragment)
      use <- bool.guard(
        call_bytes > reducer.limits.argument_bytes_per_call_limit,
        Error(error.LimitExceeded(
          limit.ArgumentBytesPerCall,
          reducer.limits.argument_bytes_per_call_limit,
          call_bytes,
        )),
      )
      use <- bool.guard(
        total_bytes > reducer.limits.total_argument_bytes_limit,
        Error(error.LimitExceeded(
          limit.TotalArgumentBytes,
          reducer.limits.total_argument_bytes_limit,
          total_bytes,
        )),
      )
      let reducer = Reducer(..reducer, total_argument_bytes: total_bytes)
      Ok(
        #(
          update(reducer, ToolUseBlock(call_id, name, existing <> fragment)),
          case fragment {
            "" -> []
            _ -> [message.ToolArgumentsDelta(call_id, fragment)]
          },
        ),
      )
    }
    ToolUseBlock(..), other -> foreign_delta(reducer, "tool_use", other)
    ServerToolBlock, _ | UnknownBlock(_), _ -> Ok(#(reducer, []))
  }
}

fn string_bytes(text: String) -> Int {
  bit_array.byte_size(bit_array.from_string(text))
}

/// Count a text or thinking fragment against the block and response text
/// limits, and return the block's new size.
fn add_text_bytes(
  reducer: Reducer,
  block_bytes: Int,
  fragment: String,
) -> Result(#(Reducer, Int), error.Error) {
  let block_bytes = block_bytes + string_bytes(fragment)
  let total_bytes = reducer.total_text_bytes + string_bytes(fragment)
  use <- bool.guard(
    block_bytes > reducer.limits.text_bytes_per_block_limit,
    Error(error.LimitExceeded(
      limit.TextBytesPerBlock,
      reducer.limits.text_bytes_per_block_limit,
      block_bytes,
    )),
  )
  use <- bool.guard(
    total_bytes > reducer.limits.total_text_bytes_limit,
    Error(error.LimitExceeded(
      limit.TotalTextBytes,
      reducer.limits.total_text_bytes_limit,
      total_bytes,
    )),
  )
  Ok(#(Reducer(..reducer, total_text_bytes: total_bytes), block_bytes))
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
  use payload <- result.try(
    json.parse(data, decode_content_block_stop())
    |> result.replace_error(error.Protocol(
      "Malformed content_block_stop payload",
    )),
  )
  // Catalog and schema admission of a tool call belong to the runtime's
  // terminal check, which may report rather than reject.
  use kind <- result.try(open_block(
    reducer,
    payload.index,
    closed: "Duplicate content_block_stop",
  ))
  Ok(#(put_block(reducer, payload.index, Block(kind, True)), []))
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
            Ok(Block(kind: TextBlock(t), ..)) -> Ok(t)
            _ -> Error(Nil)
          }
        })
        |> string.join("")

      let all_calls =
        list.filter_map(reducer.block_order, fn(idx) {
          case dict.get(reducer.blocks, idx) {
            Ok(Block(kind: ToolUseBlock(cid, name, args), ..)) ->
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

      let final_usage = reported_usage(reducer)

      let terminal = case reducer.stop_reason {
        // `model_context_window_exceeded`: the answer filled the model's
        // context window before `max_tokens`; the output was cut all the same.
        Some("max_tokens") | Some("model_context_window_exceeded") ->
          adapter.OutputLimited(all_text, all_calls, final_usage)
        Some("tool_use") ->
          adapter.ToolCalls(
            all_text,
            all_calls,
            reducer.response_id,
            replay_data(reducer),
            final_usage,
          )
        // Anthropic's streaming classifiers stopped the output.
        Some("refusal") ->
          failed(reducer, error.ContentFiltered(error.InOutput, "refusal"))
        // `stop_sequence` is the model writing one of the caller's stop
        // sequences: a normal end, with the text before the sequence as the
        // answer.
        Some("end_turn" as reason) | Some("stop_sequence" as reason) ->
          case all_calls {
            [] -> adapter.Text(all_text, final_usage)
            _ ->
              failed(
                reducer,
                error.Provider(
                  code: Some(reason),
                  message: "Tool calls ended without the provider tool_use stop reason",
                ),
              )
          }
        Some("pause_turn") ->
          failed(
            reducer,
            error.Provider(
              code: Some("pause_turn"),
              message: "Provider paused for a hosted effect outside the application tool contract",
            ),
          )
        // A stop reason added after this version: the caller decides what
        // it means for the text and calls that arrived.
        Some(other) ->
          adapter.UnrecognizedStop(other, all_text, all_calls, final_usage)
        None ->
          failed(
            reducer,
            error.Provider(
              code: None,
              message: "Anthropic message_stop arrived without a stop reason",
            ),
          )
      }

      Ok(#(Reducer(..reducer, terminal_outcome: Some(terminal)), []))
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
      case dict.get(reducer.blocks, index) |> result.map(fn(b) { b.kind }) {
        Ok(ThinkingBlock(thinking, signature, _)) ->
          Ok(#(
            True,
            json.object([
              #("type", json.string("thinking")),
              #("thinking", json.string(thinking)),
              #("signature", json.string(signature)),
            ])
              |> json.to_string,
          ))
        Ok(RedactedThinkingBlock(data)) ->
          Ok(#(
            True,
            json.object([
              #("type", json.string("redacted_thinking")),
              #("data", json.string(data)),
            ])
              |> json.to_string,
          ))
        Ok(UnknownBlock(raw)) -> Ok(#(True, raw))
        Ok(TextBlock("")) -> Error(Nil)
        Ok(TextBlock(text)) ->
          Ok(#(
            False,
            json.object([
              #("type", json.string("text")),
              #("text", json.string(text)),
            ])
              |> json.to_string,
          ))
        Ok(ToolUseBlock(call_id, name, _)) ->
          Ok(#(
            False,
            json.object([
              #("type", json.string("tool_use")),
              #("id", json.string(call_id)),
              #("name", json.string(name)),
            ])
              |> json.to_string,
          ))
        Ok(ServerToolBlock) | Error(Nil) -> Error(Nil)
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
      let terminal =
        failed(
          reducer,
          error.Provider(code: Some(err.error_type), message: err.message),
        )
      Ok(#(Reducer(..reducer, terminal_outcome: Some(terminal)), []))
    }
  }
}

fn check_all_blocks_closed(
  blocks: Dict(Int, Block),
) -> Result(Nil, error.Error) {
  dict.fold(blocks, Ok(Nil), fn(acc, index, block) {
    case acc, block.is_closed {
      Error(_), _ | _, True -> acc
      Ok(Nil), False ->
        Error(error.Protocol(
          "Content block incomplete at message_stop: index "
          <> string.inspect(index),
        ))
    }
  })
}
