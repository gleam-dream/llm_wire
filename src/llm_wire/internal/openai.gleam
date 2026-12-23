import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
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
    text_buffers: Dict(String, String),
    text_order: List(String),
    text_done: Dict(String, Bool),
    refusal_buffers: Dict(String, String),
    refusal_order: List(String),
    reasoning_buffers: Dict(String, String),
    reasoning_order: List(String),
    reasoning_done: Dict(String, Bool),
    tool_buffers: Dict(String, ToolBuffer),
    tool_order: List(String),
    index_to_item_id: Dict(Int, String),
    /// Items of a type this reducer does not know, by id. OpenAI adds item
    /// types over time, so such an item and its completion are accepted and
    /// its content is not kept.
    ignored_items: Set(String),
    /// Whether an item of a provider-hosted tool started. OpenAI runs such a
    /// tool itself, so a failure after it leaves the tool's effect unknown.
    hosted_tool_observed: Bool,
    seen_call_ids: List(String),
    active_blocks_count: Int,
    total_text_bytes: Int,
    total_argument_bytes: Int,
    terminal_outcome: Option(adapter.Terminal),
  )
}

type ToolBuffer {
  ToolBuffer(call_id: String, name: String, arguments: String, is_done: Bool)
}

pub fn new(limits: limits.Limits) -> Reducer {
  Reducer(
    limits: limits,
    text_buffers: dict.new(),
    text_order: [],
    text_done: dict.new(),
    refusal_buffers: dict.new(),
    refusal_order: [],
    reasoning_buffers: dict.new(),
    reasoning_order: [],
    reasoning_done: dict.new(),
    tool_buffers: dict.new(),
    tool_order: [],
    index_to_item_id: dict.new(),
    ignored_items: set.new(),
    hosted_tool_observed: False,
    seen_call_ids: [],
    active_blocks_count: 0,
    total_text_bytes: 0,
    total_argument_bytes: 0,
    terminal_outcome: None,
  )
}

pub fn terminal(reducer: Reducer) -> Option(adapter.Terminal) {
  reducer.terminal_outcome
}

/// A failure after a provider-hosted tool started leaves the tool's effect
/// unknown. Application function calls never do: the application runs them,
/// and only after the call succeeds.
fn failed(
  reducer: Reducer,
  problem: error.Error,
  usage: Option(message.Usage),
) -> adapter.Terminal {
  adapter.Failed(problem, usage, reducer.hosted_tool_observed)
}

/// The Responses output item types of the tools OpenAI hosts and runs
/// itself. Their content is not kept; their start is.
fn is_hosted_tool_item(item_type: String) -> Bool {
  case item_type {
    "web_search_call"
    | "file_search_call"
    | "code_interpreter_call"
    | "image_generation_call"
    | "mcp_call" -> True
    _ -> False
  }
}

/// Only the event that ends a response carries usage.
pub fn step(
  reducer: Reducer,
  event: sse.ServerSentEvent,
) -> adapter.Step(Reducer) {
  let usage = case reducer.terminal_outcome, event.event {
    None, Some("response.completed")
    | None, Some("response.incomplete")
    | None, Some("response.failed")
    -> response_usage(event.data)
    _, _ -> None
  }
  adapter.Step(usage:, next: reduce(reducer, event, usage))
}

fn reduce(
  reducer: Reducer,
  event: sse.ServerSentEvent,
  usage: Option(message.Usage),
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  // If already terminal, reject further events
  case reducer.terminal_outcome {
    Some(_) -> Error(error.Protocol("Event received after stream terminal"))
    None -> {
      case event.event {
        Some("response.created") -> Ok(#(reducer, []))

        Some("response.output_item.added") ->
          handle_output_item_added(reducer, event.data)

        Some("response.output_text.delta") | Some("response.text.delta") ->
          handle_output_text_delta(reducer, event.data)

        Some("response.refusal.delta") ->
          handle_refusal_delta(reducer, event.data)

        Some("response.reasoning_summary_text.delta") ->
          handle_reasoning_delta(reducer, event.data)

        Some("response.function_call_arguments.delta") ->
          handle_function_arguments_delta(reducer, event.data)

        Some("response.function_call_arguments.done") ->
          handle_function_arguments_done(reducer, event.data)

        Some("response.output_item.done") ->
          handle_output_item_done(reducer, event.data)

        // `response.incomplete` carries the same response object with
        // status "incomplete"; `incomplete_details.reason` says whether the
        // output limit or the content filter ended it.
        Some("response.completed") | Some("response.incomplete") ->
          handle_response_completed(reducer, event.data, usage)

        Some("response.failed") ->
          handle_response_failed(reducer, event.data, usage)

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
                    provider: "openai",
                    name: other_event,
                  ),
                ]),
              )
          }
        }

        None -> {
          // Check for data: [DONE]
          case string.trim(event.data) {
            "[DONE]" -> Ok(#(reducer, []))
            _ ->
              Ok(
                #(reducer, [
                  message.UnrecognizedEvent(
                    provider: "openai",
                    name: "data_only",
                  ),
                ]),
              )
          }
        }
      }
    }
  }
}

type OutputItemAdded {
  OutputItemAdded(
    output_index: Int,
    item_id: String,
    item_type: String,
    call_id: Option(String),
    name: Option(String),
  )
}

fn decode_output_item_added() -> decode.Decoder(OutputItemAdded) {
  use output_index <- decode.field("output_index", decode.int)
  use item_id <- decode.subfield(["item", "id"], decode.string)
  use item_type <- decode.subfield(["item", "type"], decode.string)
  use call_id <- decode.optional_field(
    "item",
    None,
    decode.optional_field(
      "call_id",
      None,
      decode.optional(decode.string),
      fn(c) { decode.success(c) },
    ),
  )
  use name <- decode.optional_field(
    "item",
    None,
    decode.optional_field("name", None, decode.optional(decode.string), fn(n) {
      decode.success(n)
    }),
  )
  decode.success(OutputItemAdded(
    output_index,
    item_id,
    item_type,
    call_id,
    name,
  ))
}

fn handle_output_item_added(
  reducer: Reducer,
  data: String,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  case json.parse(data, decode_output_item_added()) {
    Error(_) ->
      Error(error.Protocol("Malformed response.output_item.added payload"))
    Ok(added) -> {
      case reducer.active_blocks_count >= reducer.limits.active_blocks_limit {
        True ->
          Error(error.LimitExceeded(
            limit.ActiveBlocks,
            reducer.limits.active_blocks_limit,
            reducer.active_blocks_count + 1,
          ))
        False -> {
          case dict.has_key(reducer.index_to_item_id, added.output_index) {
            True ->
              Error(error.Protocol(
                "Duplicate output_index in output_item.added: "
                <> int.to_string(added.output_index),
              ))
            False -> {
              case
                dict.has_key(reducer.text_buffers, added.item_id)
                || dict.has_key(reducer.reasoning_buffers, added.item_id)
                || dict.has_key(reducer.tool_buffers, added.item_id)
                || set.contains(reducer.ignored_items, added.item_id)
              {
                True ->
                  Error(error.Protocol(
                    "Duplicate output item id: " <> added.item_id,
                  ))
                False -> {
                  let updated_indices =
                    dict.insert(
                      reducer.index_to_item_id,
                      added.output_index,
                      added.item_id,
                    )
                  case added.item_type {
                    "message" -> {
                      let updated_text =
                        dict.insert(reducer.text_buffers, added.item_id, "")
                      let updated_order =
                        list.append(reducer.text_order, [added.item_id])
                      let updated_done =
                        dict.insert(reducer.text_done, added.item_id, False)
                      Ok(
                        #(
                          Reducer(
                            ..reducer,
                            text_buffers: updated_text,
                            text_order: updated_order,
                            text_done: updated_done,
                            index_to_item_id: updated_indices,
                            active_blocks_count: reducer.active_blocks_count + 1,
                          ),
                          [],
                        ),
                      )
                    }
                    "reasoning" -> {
                      let updated_reasoning =
                        dict.insert(
                          reducer.reasoning_buffers,
                          added.item_id,
                          "",
                        )
                      let updated_order =
                        list.append(reducer.reasoning_order, [added.item_id])
                      let updated_done =
                        dict.insert(
                          reducer.reasoning_done,
                          added.item_id,
                          False,
                        )
                      Ok(
                        #(
                          Reducer(
                            ..reducer,
                            reasoning_buffers: updated_reasoning,
                            reasoning_order: updated_order,
                            reasoning_done: updated_done,
                            index_to_item_id: updated_indices,
                            active_blocks_count: reducer.active_blocks_count + 1,
                          ),
                          [],
                        ),
                      )
                    }
                    "function_call" -> {
                      case added.call_id, added.name {
                        Some(cid), Some(nm) -> {
                          case list.contains(reducer.seen_call_ids, cid) {
                            True ->
                              Error(error.Protocol(
                                "Duplicate tool call id: " <> cid,
                              ))
                            False -> {
                              case
                                ids.call_id(cid),
                                ids.provider_tool_name(nm)
                              {
                                Ok(call_id), Ok(tool_name) -> {
                                  let buffer =
                                    ToolBuffer(
                                      call_id: call_id,
                                      name: tool_name,
                                      arguments: "",
                                      is_done: False,
                                    )
                                  let updated_tools =
                                    dict.insert(
                                      reducer.tool_buffers,
                                      added.item_id,
                                      buffer,
                                    )
                                  let updated_order =
                                    list.append(reducer.tool_order, [
                                      added.item_id,
                                    ])
                                  let updated_seen_calls = [
                                    cid,
                                    ..reducer.seen_call_ids
                                  ]
                                  Ok(
                                    #(
                                      Reducer(
                                        ..reducer,
                                        tool_buffers: updated_tools,
                                        tool_order: updated_order,
                                        index_to_item_id: updated_indices,
                                        seen_call_ids: updated_seen_calls,
                                        active_blocks_count: reducer.active_blocks_count
                                          + 1,
                                      ),
                                      [],
                                    ),
                                  )
                                }
                                Error(error), _ | _, Error(error) ->
                                  Error(error)
                              }
                            }
                          }
                        }
                        _, _ ->
                          Error(error.Protocol(
                            "function_call missing call_id or name",
                          ))
                      }
                    }
                    unknown -> {
                      let name = "response.output_item.added:" <> unknown
                      let bytes =
                        bit_array.byte_size(bit_array.from_string(name))
                      case bytes > reducer.limits.extension_bytes_limit {
                        True ->
                          Error(error.LimitExceeded(
                            limit.ExtensionBytes,
                            reducer.limits.extension_bytes_limit,
                            bytes,
                          ))
                        False ->
                          Ok(
                            #(
                              Reducer(
                                ..reducer,
                                index_to_item_id: updated_indices,
                                ignored_items: set.insert(
                                  reducer.ignored_items,
                                  added.item_id,
                                ),
                                hosted_tool_observed: reducer.hosted_tool_observed
                                  || is_hosted_tool_item(unknown),
                                active_blocks_count: reducer.active_blocks_count
                                  + 1,
                              ),
                              [
                                message.UnrecognizedEvent(
                                  provider: "openai",
                                  name: name,
                                ),
                              ],
                            ),
                          )
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}

type DeltaPayload {
  DeltaPayload(
    output_index: Option(Int),
    item_id: Option(String),
    delta: String,
  )
}

fn decode_delta() -> decode.Decoder(DeltaPayload) {
  use output_index <- decode.optional_field(
    "output_index",
    None,
    decode.optional(decode.int),
  )
  use item_id <- decode.optional_field(
    "item_id",
    None,
    decode.optional(decode.string),
  )
  use delta <- decode.field("delta", decode.string)
  decode.success(DeltaPayload(output_index, item_id, delta))
}

fn handle_output_text_delta(
  reducer: Reducer,
  data: String,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  use #(item_id, delta) <- result.try(item_delta(
    reducer,
    data,
    "response.output_text.delta",
  ))
  case
    dict.get(reducer.text_done, item_id),
    dict.get(reducer.text_buffers, item_id)
  {
    Ok(True), _ ->
      Error(error.Protocol("Text delta received after message completion"))
    _, Error(Nil) -> Error(error.Protocol("Unknown text block id: " <> item_id))
    _, Ok(existing) -> {
      use reducer <- result.try(add_text_bytes(
        reducer,
        string_bytes(existing),
        delta,
      ))
      let text_buffers =
        dict.insert(reducer.text_buffers, item_id, existing <> delta)
      Ok(
        #(Reducer(..reducer, text_buffers:), [
          message.TextDelta(block_id: item_id, text: delta),
        ]),
      )
    }
  }
}

/// The item a text, refusal or reasoning delta belongs to, and its text.
fn item_delta(
  reducer: Reducer,
  data: String,
  event: String,
) -> Result(#(String, String), error.Error) {
  use payload <- result.try(
    json.parse(data, decode_delta())
    |> result.replace_error(error.Protocol("Malformed " <> event <> " payload")),
  )
  use item_id <- result.map(resolve_item_id(
    reducer,
    payload.item_id,
    payload.output_index,
  ))
  #(item_id, payload.delta)
}

fn string_bytes(text: String) -> Int {
  bit_array.byte_size(bit_array.from_string(text))
}

/// Count a delta against the block and response text limits. Text, refusal
/// and reasoning share both.
fn add_text_bytes(
  reducer: Reducer,
  block_bytes: Int,
  delta: String,
) -> Result(Reducer, error.Error) {
  let block_bytes = block_bytes + string_bytes(delta)
  let total_bytes = reducer.total_text_bytes + string_bytes(delta)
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
    False, True ->
      Error(error.LimitExceeded(
        limit.TotalTextBytes,
        reducer.limits.total_text_bytes_limit,
        total_bytes,
      ))
    False, False -> Ok(Reducer(..reducer, total_text_bytes: total_bytes))
  }
}

fn handle_refusal_delta(
  reducer: Reducer,
  data: String,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  use #(item_id, delta) <- result.try(item_delta(
    reducer,
    data,
    "response.refusal.delta",
  ))
  case
    dict.get(reducer.text_buffers, item_id),
    dict.get(reducer.text_done, item_id)
  {
    Error(Nil), _ ->
      Error(error.Protocol("Unknown refusal block id: " <> item_id))
    Ok(_), Ok(True) ->
      Error(error.Protocol("Refusal delta received after message completion"))
    Ok(text), _ -> {
      let started = dict.get(reducer.refusal_buffers, item_id)
      let existing = result.unwrap(started, "")
      // An item's text and refusal share its block limit.
      use reducer <- result.try(add_text_bytes(
        reducer,
        string_bytes(text) + string_bytes(existing),
        delta,
      ))
      let refusal_buffers =
        dict.insert(reducer.refusal_buffers, item_id, existing <> delta)
      let refusal_order = case started {
        Ok(_) -> reducer.refusal_order
        Error(Nil) -> list.append(reducer.refusal_order, [item_id])
      }
      Ok(
        #(Reducer(..reducer, refusal_buffers:, refusal_order:), [
          message.RefusalDelta(block_id: item_id, text: delta),
        ]),
      )
    }
  }
}

fn handle_reasoning_delta(
  reducer: Reducer,
  data: String,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  use #(item_id, delta) <- result.try(item_delta(
    reducer,
    data,
    "response.reasoning_summary_text.delta",
  ))
  case
    dict.get(reducer.reasoning_buffers, item_id),
    dict.get(reducer.reasoning_done, item_id)
  {
    Error(Nil), _ ->
      Error(error.Protocol("Unknown reasoning block id: " <> item_id))
    Ok(_), Ok(True) ->
      Error(error.Protocol("Reasoning delta received after block completion"))
    Ok(existing), _ -> {
      use reducer <- result.try(add_text_bytes(
        reducer,
        string_bytes(existing),
        delta,
      ))
      let reasoning_buffers =
        dict.insert(reducer.reasoning_buffers, item_id, existing <> delta)
      Ok(
        #(Reducer(..reducer, reasoning_buffers:), [
          message.ReasoningDelta(block_id: item_id, text: delta),
        ]),
      )
    }
  }
}

fn handle_function_arguments_delta(
  reducer: Reducer,
  data: String,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  case json.parse(data, decode_delta()) {
    Error(_) ->
      Error(error.Protocol("Malformed function_call_arguments.delta payload"))
    Ok(payload) -> {
      case resolve_item_id(reducer, payload.item_id, payload.output_index) {
        Error(err) -> Error(err)
        Ok(item_id) -> {
          case dict.get(reducer.tool_buffers, item_id) {
            Error(Nil) ->
              Error(error.Protocol("Unknown tool call block id: " <> item_id))
            Ok(tool) -> {
              case tool.is_done {
                True ->
                  Error(error.Protocol(
                    "Delta received after tool call block completion",
                  ))
                False -> add_arguments(reducer, item_id, tool, payload.delta)
              }
            }
          }
        }
      }
    }
  }
}

/// Appends argument text to a call within the per-call and total argument
/// bounds, reporting it as progress.
fn add_arguments(
  reducer: Reducer,
  item_id: String,
  tool: ToolBuffer,
  delta: String,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  let delta_bytes = bit_array.byte_size(bit_array.from_string(delta))
  let tool_bytes =
    bit_array.byte_size(bit_array.from_string(tool.arguments)) + delta_bytes
  let total_bytes = reducer.total_argument_bytes + delta_bytes
  case tool_bytes > reducer.limits.argument_bytes_per_call_limit {
    True ->
      Error(error.LimitExceeded(
        limit.ArgumentBytesPerCall,
        reducer.limits.argument_bytes_per_call_limit,
        tool_bytes,
      ))
    False ->
      case total_bytes > reducer.limits.total_argument_bytes_limit {
        True ->
          Error(error.LimitExceeded(
            limit.TotalArgumentBytes,
            reducer.limits.total_argument_bytes_limit,
            total_bytes,
          ))
        False -> {
          let updated_tool =
            ToolBuffer(..tool, arguments: tool.arguments <> delta)
          Ok(
            #(
              Reducer(
                ..reducer,
                tool_buffers: dict.insert(
                  reducer.tool_buffers,
                  item_id,
                  updated_tool,
                ),
                total_argument_bytes: total_bytes,
              ),
              case delta {
                "" -> []
                text -> [message.ToolArgumentsDelta(tool.call_id, text)]
              },
            ),
          )
        }
      }
  }
}

type ArgumentsDone {
  ArgumentsDone(
    output_index: Option(Int),
    item_id: Option(String),
    arguments: String,
  )
}

fn decode_arguments_done() -> decode.Decoder(ArgumentsDone) {
  use output_index <- decode.optional_field(
    "output_index",
    None,
    decode.optional(decode.int),
  )
  use item_id <- decode.optional_field(
    "item_id",
    None,
    decode.optional(decode.string),
  )
  use arguments <- decode.field("arguments", decode.string)
  decode.success(ArgumentsDone(output_index, item_id, arguments))
}

/// `response.function_call_arguments.done` carries a call's whole
/// arguments before `response.output_item.done` closes the item. It does
/// not close the call itself. Its arguments must equal the streamed ones;
/// when no delta came, they are the call's arguments.
fn handle_function_arguments_done(
  reducer: Reducer,
  data: String,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  case json.parse(data, decode_arguments_done()) {
    Error(_) ->
      Error(error.Protocol("Malformed function_call_arguments.done payload"))
    Ok(payload) -> {
      use item_id <- result.try(resolve_item_id(
        reducer,
        payload.item_id,
        payload.output_index,
      ))
      case dict.get(reducer.tool_buffers, item_id) {
        Error(Nil) ->
          Error(error.Protocol("Unknown tool call block id: " <> item_id))
        Ok(ToolBuffer(is_done: True, ..)) ->
          Error(error.Protocol(
            "Arguments completed after tool call block completion",
          ))
        Ok(tool) ->
          case tool.arguments == payload.arguments, tool.arguments {
            True, _ -> Ok(#(reducer, []))
            False, "" ->
              add_arguments(reducer, item_id, tool, payload.arguments)
            False, _ ->
              Error(error.Protocol(
                "Completed arguments disagree with the streamed arguments of "
                <> tool.call_id,
              ))
          }
      }
    }
  }
}

type OutputItemDone {
  OutputItemDone(output_index: Option(Int), item_id: Option(String))
}

fn decode_output_item_done() -> decode.Decoder(OutputItemDone) {
  use output_index <- decode.optional_field(
    "output_index",
    None,
    decode.optional(decode.int),
  )
  use item_id <- decode.optional_field(
    "item",
    None,
    decode.optional_field("id", None, decode.optional(decode.string), fn(id) {
      decode.success(id)
    }),
  )
  decode.success(OutputItemDone(output_index, item_id))
}

fn handle_output_item_done(
  reducer: Reducer,
  data: String,
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  case json.parse(data, decode_output_item_done()) {
    Error(_) -> Error(error.Protocol("Malformed output_item.done payload"))
    Ok(payload) -> {
      case resolve_item_id(reducer, payload.item_id, payload.output_index) {
        Error(err) -> Error(err)
        Ok(item_id) -> {
          case dict.get(reducer.tool_buffers, item_id) {
            Ok(tool) -> {
              case tool.is_done {
                True -> Error(error.Protocol("Duplicate tool block completion"))
                False -> {
                  // Catalog and schema admission belong to the runtime's
                  // terminal check, which may report rather than reject.
                  let updated_tool = ToolBuffer(..tool, is_done: True)
                  let updated_buffers =
                    dict.insert(reducer.tool_buffers, item_id, updated_tool)
                  Ok(#(Reducer(..reducer, tool_buffers: updated_buffers), []))
                }
              }
            }
            Error(Nil) -> {
              case dict.get(reducer.text_buffers, item_id) {
                Ok(_) -> {
                  let updated_done =
                    dict.insert(reducer.text_done, item_id, True)
                  Ok(#(Reducer(..reducer, text_done: updated_done), []))
                }
                Error(Nil) ->
                  case dict.get(reducer.reasoning_buffers, item_id) {
                    Ok(_) -> {
                      let updated_done =
                        dict.insert(reducer.reasoning_done, item_id, True)
                      Ok(
                        #(Reducer(..reducer, reasoning_done: updated_done), []),
                      )
                    }
                    Error(Nil) ->
                      case set.contains(reducer.ignored_items, item_id) {
                        True -> Ok(#(reducer, []))
                        False ->
                          Error(error.Protocol(
                            "Unknown output item completed: " <> item_id,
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
}

type ResponseCompleted {
  ResponseCompleted(id: String, status: String)
}

fn decode_usage() -> decode.Decoder(message.Usage) {
  use in_tok <- decode.field("input_tokens", decode.int)
  use out_tok <- decode.field("output_tokens", decode.int)
  use tot_tok <- decode.field("total_tokens", decode.int)
  // Reasoning tokens are part of `output_tokens` (ADR 0020).
  // The details member may be absent or null.
  use reasoning <- decode.optional_field(
    "output_tokens_details",
    None,
    decode.optional(decode.optional_field(
      "reasoning_tokens",
      None,
      decode.optional(decode.int),
      decode.success,
    )),
  )
  // Cached tokens are part of `input_tokens`; OpenAI reports no
  // cache writes (ADR 0028).
  use cached <- decode.optional_field(
    "input_tokens_details",
    None,
    decode.optional(decode.optional_field(
      "cached_tokens",
      None,
      decode.optional(decode.int),
      decode.success,
    )),
  )
  decode.success(message.Usage(
    input_tokens: in_tok,
    output_tokens: out_tok,
    total_tokens: tot_tok,
    thought_tokens: option.flatten(reasoning),
    cache_read_tokens: option.flatten(cached),
    cache_write_tokens: None,
  ))
}

/// A negative count makes the report unusable, as on every built-in provider
/// (ADR 0028).
fn valid_usage(usage: message.Usage) -> Option(message.Usage) {
  let counts = [
    usage.input_tokens,
    usage.output_tokens,
    usage.total_tokens,
    option.unwrap(usage.thought_tokens, 0),
    option.unwrap(usage.cache_read_tokens, 0),
  ]
  case list.all(counts, fn(count) { count >= 0 }) {
    True -> Some(usage)
    False -> None
  }
}

/// The usage a response object reports. Absent or malformed usage is none, so
/// it never hides the provider's own error.
fn response_usage(data: String) -> Option(message.Usage) {
  json.parse(data, decode.at(["response", "usage"], decode_usage()))
  |> option.from_result
  |> option.then(valid_usage)
}

fn decode_response_completed() -> decode.Decoder(ResponseCompleted) {
  use id <- decode.subfield(["response", "id"], decode.string)
  use status <- decode.subfield(["response", "status"], decode.string)
  // Malformed usage makes the payload malformed.
  use _ <- decode.optional_field(
    "response",
    None,
    decode.optional_field(
      "usage",
      None,
      decode.optional(decode_usage()),
      decode.success,
    ),
  )
  decode.success(ResponseCompleted(id, status))
}

/// `response.incomplete_details.reason` of an incomplete response, such as
/// `"max_output_tokens"` or `"content_filter"`; absent when the object is
/// null.
fn incomplete_reason(data: String) -> Option(String) {
  let decoder =
    decode.one_of(
      decode.at(
        ["response", "incomplete_details", "reason"],
        decode.map(decode.string, Some),
      ),
      [decode.success(None)],
    )
  json.parse(data, decoder) |> result.unwrap(None)
}

/// The `response.error` object of a failed response: `code` and `message`
/// (openai-python `ResponseError`), each absent when the object is null.
fn response_error(data: String) -> #(Option(String), String) {
  let code =
    decode.one_of(
      decode.at(["response", "error", "code"], decode.map(decode.string, Some)),
      [decode.success(None)],
    )
  let reason =
    decode.one_of(decode.at(["response", "error", "message"], decode.string), [
      decode.success("Response completed with status failed"),
    ])
  let decoder = {
    use code <- decode.then(code)
    use reason <- decode.then(reason)
    decode.success(#(code, reason))
  }
  case json.parse(data, decoder) {
    Ok(found) -> found
    Error(_) -> #(None, "Response completed with status failed")
  }
}

fn handle_response_failed(
  reducer: Reducer,
  data: String,
  usage: Option(message.Usage),
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  let #(code, reason) = response_error(data)
  let terminal = failed(reducer, error.Provider(code:, message: reason), usage)
  Ok(#(Reducer(..reducer, terminal_outcome: Some(terminal)), []))
}

fn handle_response_completed(
  reducer: Reducer,
  data: String,
  usage: Option(message.Usage),
) -> Result(#(Reducer, List(message.Progress)), error.Error) {
  case json.parse(data, decode_response_completed()) {
    Error(_) -> Error(error.Protocol("Malformed response.completed payload"))
    Ok(completed) -> {
      // Check that all started text blocks are finished
      use Nil <- result.try(check_all_completed(
        reducer.text_done,
        reducer.text_order,
        "Text",
      ))
      use Nil <- result.try(check_all_completed(
        reducer.reasoning_done,
        reducer.reasoning_order,
        "Reasoning",
      ))
      // Check that all started tool calls are finished
      case check_all_tools_completed(reducer.tool_buffers) {
        Error(err) -> Error(err)
        Ok(Nil) -> {
          let all_text =
            list.filter_map(reducer.text_order, fn(id) {
              dict.get(reducer.text_buffers, id)
            })
            |> string.join("")

          let refusal_text =
            list.filter_map(reducer.refusal_order, fn(id) {
              dict.get(reducer.refusal_buffers, id)
            })
            |> string.join("")

          let all_calls =
            list.filter_map(reducer.tool_order, fn(id) {
              case dict.get(reducer.tool_buffers, id) {
                Ok(tb) ->
                  Ok(message.ToolCall(
                    id: tb.call_id,
                    name: tb.name,
                    arguments_json: tb.arguments,
                    provider_id: Some(tb.call_id),
                    provider_state: None,
                  ))
                Error(Nil) -> Error(Nil)
              }
            })

          let terminal = case completed.status {
            "completed" ->
              case refusal_text, all_calls {
                refusal, _ if refusal != "" -> adapter.Refusal(refusal, usage)
                _, [] -> adapter.Text(all_text, usage)
                _, _ ->
                  adapter.ToolCalls(
                    all_text,
                    all_calls,
                    Some(completed.id),
                    None,
                    usage,
                  )
              }
            "incomplete" ->
              case incomplete_reason(data) {
                None | Some("max_output_tokens") ->
                  adapter.OutputLimited(all_text, all_calls, usage)
                Some("content_filter") ->
                  failed(
                    reducer,
                    error.ContentFiltered(error.InOutput, "content_filter"),
                    usage,
                  )
                // `max_messages`, `steered`, and any reason added after
                // this version: the caller decides what it means.
                Some(other) ->
                  adapter.UnrecognizedStop(other, all_text, all_calls, usage)
              }
            "failed" -> {
              let #(code, reason) = response_error(data)
              failed(reducer, error.Provider(code:, message: reason), usage)
            }
            "cancelled" ->
              failed(
                reducer,
                error.Provider(
                  code: Some("cancelled"),
                  message: "Provider cancelled the response",
                ),
                usage,
              )
            other -> {
              failed(
                reducer,
                error.Provider(
                  code: None,
                  message: "Unknown response status: " <> other,
                ),
                usage,
              )
            }
          }

          let progress = case usage {
            Some(u) -> [message.UsageUpdate(u)]
            None -> []
          }

          Ok(#(Reducer(..reducer, terminal_outcome: Some(terminal)), progress))
        }
      }
    }
  }
}

type ErrorPayload {
  ErrorPayload(code: Option(String), message: String)
}

fn decode_error_payload() -> decode.Decoder(ErrorPayload) {
  use code <- decode.optional_field(
    "error",
    None,
    decode.optional_field("code", None, decode.optional(decode.string), fn(c) {
      decode.success(c)
    }),
  )
  use message <- decode.subfield(["error", "message"], decode.string)
  decode.success(ErrorPayload(code, message))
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
          error.Provider(code: err.code, message: err.message),
          None,
        )
      Ok(#(Reducer(..reducer, terminal_outcome: Some(terminal)), []))
    }
  }
}

fn resolve_item_id(
  reducer: Reducer,
  maybe_item_id: Option(String),
  maybe_output_index: Option(Int),
) -> Result(String, error.Error) {
  case maybe_item_id, maybe_output_index {
    Some(id), Some(idx) ->
      case dict.get(reducer.index_to_item_id, idx) {
        Ok(mapped_id) if mapped_id == id -> Ok(id)
        Ok(_) ->
          Error(error.Protocol(
            "Contradictory item_id and output_index: item_id="
            <> id
            <> ", index="
            <> int.to_string(idx),
          ))
        Error(Nil) ->
          Error(error.Protocol(
            "Unmapped output_index in delta: " <> int.to_string(idx),
          ))
      }
    Some(id), None -> Ok(id)
    None, Some(idx) ->
      case dict.get(reducer.index_to_item_id, idx) {
        Ok(id) -> Ok(id)
        Error(Nil) ->
          Error(error.Protocol(
            "Unmapped output_index in delta: " <> int.to_string(idx),
          ))
      }
    None, None ->
      Error(error.Protocol("Event missing item_id and output_index"))
  }
}

fn check_all_completed(
  done: Dict(String, Bool),
  order: List(String),
  kind: String,
) -> Result(Nil, error.Error) {
  list.try_each(order, fn(id) {
    case dict.get(done, id) {
      Ok(True) -> Ok(Nil)
      _ ->
        Error(error.Protocol(
          kind <> " block still incomplete at completion: " <> id,
        ))
    }
  })
}

fn check_all_tools_completed(
  tools: Dict(String, ToolBuffer),
) -> Result(Nil, error.Error) {
  dict.fold(tools, Ok(Nil), fn(acc, id, tool) {
    case acc {
      Error(e) -> Error(e)
      Ok(Nil) ->
        case tool.is_done {
          True -> Ok(Nil)
          False ->
            Error(error.Protocol(
              "Tool call still incomplete at completion: " <> id,
            ))
        }
    }
  })
}
